"""Opt-in LCD check. Render an isolated fixture, then use the installed app's leased API.
No serial access, app launches, writes to settings, MCP calls or firmware changes.
"""
import json
import base64
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]


def run(folder):
    info = json.loads((Path.home() / 'Library/Application Support/AI Face/controller.json').read_text())
    sys.path.insert(0, str(ROOT / 'tests'))
    from test_youngil import build_fixture  # isolates HOME after discovery
    command = build_fixture(folder)
    url = 'http://127.0.0.1:%d/' % info['port']
    session = None

    def request(path, data=None):
        headers = {'X-ESP-Token': info['token']}
        if session:
            headers['X-Stream-Session'] = session
        if data is not None:
            headers['Content-Type'] = 'image/jpeg' if path == 'stream/frame' else 'application/json'
        req = urllib.request.Request(url+path, data=data, headers=headers)
        with urllib.request.urlopen(req, timeout=5) as res:
            return json.load(res)

    status, view = request('stream/info'), request('view')
    if not status['board'] or status['streaming'] or view['kind'] != 'face' or view.get('timer'):
        sys.exit('LCD absent or busy. No session requested.')
    opened = request('stream/start', b'{"app":"Youngil LCD check","lease":3}')
    session = opened['session']
    try:
        if 'jpeg' not in opened['formats']:
            sys.exit('No JPEG support')
        with subprocess.Popen([*command, '--pipe'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as process:
            start = time.monotonic()
            sent = lost = total = 0
            acks, render, active, idle = [], [], [], []
            next_tick = start
            while next_tick-start < 12:
                time.sleep(max(0, next_tick-time.monotonic()))
                sample = time.monotonic()
                print(sample-start, file=process.stdin, flush=True)
                rate, payload = process.stdout.readline().rstrip('\n').split(' ', 1)
                # The fixture advances motion on every tick and skips drawing internally.
                next_tick = max(next_tick+1/30,sample)
                if not payload:
                    continue
                render.append((time.monotonic()-sample)*1000)
                reply = request('stream/frame', base64.b64decode(payload))
                if not reply['streaming']:
                    sys.exit('Board left the test screen')
                acks.append(time.monotonic()-start)
                (active if rate == '30' else idle).append(acks[-1])
                sent += 1
                total += reply['bytes']
                lost += bool(reply.get('lost'))
            process.stdin.close()
            if process.wait(timeout=3):
                sys.exit('Renderer failed')
        print('30 fps / slower samples', len(active), len(idle), 'render + encode + IPC p95 ms',
              round(sorted(render[2:])[int((len(render)-2)*.95)],2))
        time.sleep(0.15)
        stats = request('stream/stats', b'')
        gaps = sorted((b-a)*1000 for a, b in zip(acks, acks[1:]))
        print('sent', sent, 'lost', lost, 'bytes', total,
              'elapsed', round(acks[-1],3), 'p95 ACK gap ms', round(gaps[int(len(gaps)*.95)],2),
              {k:stats.get(k) for k in ('frames','dropped','rx_us','dec_us','lcd_us')})
        if not stats.get('frames'):
            sys.exit('Board reported no drawn frames')
    finally:
        request('stream/stop', b'')
        print('streaming after stop:', request('stream/info')['streaming'])


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as tmp:
        run(Path(tmp))
