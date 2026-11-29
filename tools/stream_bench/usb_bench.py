#!/usr/bin/env python3
"""Mac→board USB receive benchmark for streaming v3, stage 1 (docs/STREAMING_V3.md).

Talks to tools/stream_bench/UsbBench (not the AI Face firmware). For each receive path
(A: Arduino HWCDC, B: IDF usb_serial_jtag driver on core 0) and each load (idle, busy =
~12 ms dummy work repeated on core 1) it sends N pattern bytes without pause or ack and
reads back bytes, adler32 and receive time from the board.

    python3 tools/stream_bench/usb_bench.py --app      # release the app's port, upload the
                                                       # bench, measure, put AI Face back
    python3 tools/stream_bench/usb_bench.py            # bench already on the board

Python standard library only.
"""
import argparse
import fcntl
import glob
import json
import os
import select
import statistics
import subprocess
import sys
import termios
import time
import urllib.request
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SKETCH = Path(__file__).resolve().parent / 'UsbBench'
BUILD = Path('/tmp/aiface-usb-bench-build')   # never the app's own build folder
CONTROLLER = Path.home() / 'Library/Application Support/AI Face/controller.json'


def say(text):
    print(text, flush=True)


# --- the AI Face app (it holds the port) ---------------------------------------

def app_call(action, timeout=30):
    info = json.loads(CONTROLLER.read_text())
    port = info['port']
    req = urllib.request.Request(
        f'http://127.0.0.1:{port}/api', data=json.dumps({'action': action}).encode(), method='POST',
        headers={'Host': f'127.0.0.1:{port}', 'X-ESP-Token': info['token'],
                 'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or b'{}')


def app_status():
    info = json.loads(CONTROLLER.read_text())
    port = info['port']
    req = urllib.request.Request(f'http://127.0.0.1:{port}/status',
                                 headers={'Host': f'127.0.0.1:{port}', 'X-ESP-Token': info['token']})
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.loads(r.read())


# --- arduino-cli, same as core/aiface/flasher.py ---------------------------------

def cli_base():
    sys.path.insert(0, str(ROOT / 'core'))
    from aiface import flasher   # read only: find_cli(), FQBN, IDE_CONFIG
    base = [flasher.find_cli(), '--no-color']
    if flasher.IDE_CONFIG.is_file():
        base += ['--config-file', str(flasher.IDE_CONFIG)]
    return base, flasher.FQBN


def upload_bench(port):
    base, fqbn = cli_base()
    BUILD.mkdir(parents=True, exist_ok=True)
    say('compile UsbBench…')
    subprocess.run(base + ['compile', '--fqbn', fqbn, '--build-path', str(BUILD), str(SKETCH)],
                   check=True, capture_output=True, text=True)
    say(f'upload UsbBench to {port}…')
    done = subprocess.run(base + ['upload', '-p', port, '--fqbn', fqbn, '--input-dir', str(BUILD), str(SKETCH)],
                          capture_output=True, text=True)
    if done.returncode:
        raise SystemExit('upload failed:\n' + done.stdout[-2000:] + done.stderr[-2000:])


# --- serial port ------------------------------------------------------------------

def ports():
    return sorted(glob.glob('/dev/cu.usbmodem*'))


def open_port(path):
    fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    if hasattr(termios, 'TIOCEXCL'):
        fcntl.ioctl(fd, termios.TIOCEXCL)
    attrs = termios.tcgetattr(fd)
    attrs[0] = attrs[1] = attrs[3] = 0
    attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    attrs[4] = attrs[5] = termios.B115200
    attrs[6][termios.VMIN] = 0
    attrs[6][termios.VTIME] = 0
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    time.sleep(1.8)   # like board.py: opening may reset the board
    termios.tcflush(fd, termios.TCIOFLUSH)
    return fd


def readline(fd, timeout):
    end = time.monotonic() + timeout
    buf = b''
    while time.monotonic() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try:
                c = os.read(fd, 1)
            except BlockingIOError:
                continue
            if c == b'\n':
                line = buf.decode(errors='replace').strip()
                if line:
                    return line
                buf = b''
            elif c:
                buf += c
    raise TimeoutError(f'no reply within {timeout} s (got {buf!r})')


def command(fd, text, expect, timeout=5):
    os.write(fd, text.encode() + b'\n')
    while True:
        line = readline(fd, timeout)
        if line.startswith(expect):
            return line
        if line.startswith('ERR'):
            raise RuntimeError(f'{text}: {line}')


CHUNK = 65536   # bytes per os.write (--chunk)


def write_all(fd, data, timeout=30):
    view = memoryview(data)
    sent, end = 0, time.monotonic() + timeout
    while sent < len(view):
        if time.monotonic() > end:
            raise TimeoutError(f'write stuck at {sent}/{len(view)}')
        _, w, _ = select.select([], [fd], [], 0.5)
        if w:
            try:
                sent += os.write(fd, view[sent:sent + CHUNK])
            except BlockingIOError:
                pass
    return sent


# --- measurement ------------------------------------------------------------------

def pattern(n):
    block = bytes((i * 31 + (i >> 8)) & 0xFF for i in range(65536))
    return (block * (n // len(block) + 1))[:n]


def bench(fd, data, busy):
    command(fd, f'BENCH {len(data)} {busy}', 'GO', timeout=10)
    t0 = time.monotonic()
    write_all(fd, data)
    mac_s = time.monotonic() - t0
    line = readline(fd, 15)
    if not line.startswith('RESULT'):
        raise RuntimeError(line)
    r = {k: v for k, v in (p.split('=', 1) for p in line.split()[1:])}
    got = int(r['bytes'])
    r['ok'] = got == len(data) and int(r['adler'], 16) == zlib.adler32(data)
    r['mac_kbps'] = len(data) / 1024 / mac_s
    r['line'] = line
    return r


def measure(fd, mode, data, runs):
    rows = []
    for busy in (0, 1):
        results = []
        for i in range(runs):
            r = bench(fd, data, busy)
            say(f'  {mode} busy={busy} run {i + 1}: {r["line"]}  ok={r["ok"]}  mac_write={r["mac_kbps"]:.0f} KB/s')
            results.append(r)
        kbps = [int(r['kbps']) for r in results]
        row = {'mode': mode, 'busy': busy, 'ok': all(r['ok'] for r in results),
               'kbps_median': statistics.median(kbps), 'kbps_min': min(kbps),
               'bytes': [int(r['bytes']) for r in results]}
        if busy:
            slow = [int(r['busy_us']) / int(r['base_us']) - 1 for r in results if int(r['base_us'])]
            row.update(base_us=statistics.median(int(r['base_us']) for r in results),
                       busy_us=statistics.median(int(r['busy_us']) for r in results),
                       slowdown_pct=100 * statistics.median(slow) if slow else None)
        rows.append(row)
    return rows


def wait_port(port, gone_first, timeout=20):
    """Wait for this same device path. macOS names /dev/cu.usbmodem* after the USB location,
    so the board keeps its name when it re-enumerates on the same socket; another device
    that shows up meanwhile is never taken for it."""
    end = time.monotonic() + timeout
    if gone_first:   # mode B re-enumerates: the port goes away, then comes back
        while os.path.exists(port) and time.monotonic() < end:
            time.sleep(0.05)
    while not os.path.exists(port) and time.monotonic() < end:
        time.sleep(0.1)
    time.sleep(0.5)
    if not os.path.exists(port):
        raise TimeoutError(f'board did not come back on USB as {port} (now: {ports()})')
    return port


EXPECTED_HELLO = 'OK FACE8'   # what core/aiface/board.py expects from the AI Face firmware


def check_face(port):
    fd = open_port(port)
    try:
        return command(fd, 'HELLO', 'OK FACE', timeout=5)
    finally:
        os.close(fd)


def run(port, size, runs):
    data = pattern(size)
    fd = open_port(port)
    try:
        say(command(fd, 'PING', 'PONG'))
        rows = measure(fd, 'A', data, runs)
        say(command(fd, 'MODEB', 'OK MODEB'))
    finally:
        os.close(fd)
    port = wait_port(port, True)
    fd = open_port(port)
    try:
        pong = command(fd, 'PING', 'PONG', timeout=10)
        say(pong)
        if 'mode=B' not in pong:
            raise RuntimeError('board is not in mode B after switching (reset on open?)')
        rows += measure(fd, 'B', data, runs)
    finally:
        os.close(fd)
    return rows


def pick_port(wanted, app_port):
    """--port, else the port the app was using, else the only board on USB."""
    if wanted:
        if app_port and wanted != app_port:
            raise SystemExit(f'--port {wanted} is not the app\'s board ({app_port})')
        return wanted
    if app_port:
        return app_port
    found = ports()
    if len(found) == 1:
        return found[0]
    if not found:
        raise SystemExit('no board on USB (/dev/cu.usbmodem*): plug it in')
    raise SystemExit(f'several USB serial devices {found}: pick one with --port')


def restore(port, flashed):
    """Put AI Face back. Fails unless the board answers OK FACE8 and the app is connected."""
    problems = []
    try:
        if flashed:
            say('restore AI Face firmware (app compiles and uploads, takes a while)…')
            say(f'app firmware: {app_call("firmware", timeout=900)["message"]}')
            app_call('disconnect')   # check the handshake ourselves, then hand the port back
            time.sleep(1)
            hello = check_face(wait_port(port, False))
            say(f'HELLO -> {hello}')
            if hello != EXPECTED_HELLO:
                problems.append(f'board answered {hello!r}, not {EXPECTED_HELLO!r}')
    finally:
        say(f'app connect: {app_call("connect", timeout=60)["message"]}')
    status = app_status()
    say(f'app status: connected={status["connected"]} port={status["port"]}')
    if not status['connected']:
        problems.append('the app is not connected to the board')
    if port and status['port'] != port:
        problems.append(f'the app is on {status["port"]}, not {port}')
    if problems:
        raise SystemExit('AI Face not restored: ' + '; '.join(problems))


def main():
    global CHUNK
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--port', help="default: the app's port (--app), else the only /dev/cu.usbmodem*")
    ap.add_argument('--size', type=int, default=1 << 20)
    ap.add_argument('--runs', type=int, default=3)
    ap.add_argument('--chunk', type=int, default=CHUNK, help='bytes per write on the Mac')
    ap.add_argument('--app', action='store_true',
                    help='release the AI Face app port, upload the bench first and restore AI Face after')
    args = ap.parse_args()
    CHUNK = args.chunk
    if not args.app:
        rows = run(pick_port(args.port, None), args.size, args.runs)
        say(json.dumps(rows, indent=1))
        return
    status = app_status()   # before disconnect: the board the app is really using
    if not status.get('connected') and not args.port:
        raise SystemExit('the app is not connected to a board: plug it in, or give --port')
    port = pick_port(args.port, status.get('port') if status.get('connected') else None)
    rows, flashed = None, False
    try:
        say(f'app disconnect: {app_call("disconnect")}')
        time.sleep(1)
        if not os.path.exists(port):
            raise SystemExit(f'{port} is gone: plug the board in')
        flashed = True   # from here the board may not run AI Face any more
        upload_bench(port)
        port = wait_port(port, False)
        rows = run(port, args.size, args.runs)
    finally:
        restore(port, flashed)
    if rows:
        say(json.dumps(rows, indent=1))


if __name__ == '__main__':
    main()
