#!/usr/bin/env python3
"""Stream to the AI Face board from another app: a small client for docs/STREAMING_API.md.
Python standard library only; copy the AIFaceStream class into your own app.

  python3 tools/stream_example.py                      # a ball bouncing around the round screen
  python3 tools/stream_example.py --hold 30            # one picture, kept for 30 s by the lease
  ffmpeg -re -i movie.mp4 -vf "scale=240:240:force_original_aspect_ratio=increase,crop=240:240" \\
         -pix_fmt rgb565le -f rawvideo - | python3 tools/stream_example.py --raw
  ffmpeg -re -i movie.mp4 -vf "fps=30,scale=240:240:force_original_aspect_ratio=increase,crop=240:240" \\
         -pix_fmt yuvj420p -c:v mjpeg -q:v 5 -f image2pipe - | python3 tools/stream_example.py --mjpeg

--mjpeg (board firmware with JPEG, API version 2) is much faster for video: ~10 KB per picture
instead of 115200 bytes. A YouTube video, with yt-dlp (its use is a gray area under YouTube's
terms of service: only for videos you may watch this way):
  ffmpeg -re -i "$(yt-dlp -g -f 'best[height<=480]' 'https://www.youtube.com/watch?v=…')" \\
         -vf "fps=30,scale=240:240:force_original_aspect_ratio=increase,crop=240:240" \\
         -pix_fmt yuvj420p -c:v mjpeg -q:v 5 -f image2pipe - | python3 tools/stream_example.py --mjpeg
"""
import argparse
import json
import math
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

DISCOVERY = Path.home() / 'Library' / 'Application Support' / 'AI Face' / 'controller.json'
SIZE, FRAME_BYTES = 240, 240 * 240 * 2
JPEG_MAX = 32768   # largest JPEG the board takes (jpeg_max_bytes in /stream/info)
SOI, EOI = b'\xff\xd8', b'\xff\xd9'


class Busy(Exception):
    """Another app is streaming (its name is in .app)."""

    def __init__(self, app):
        super().__init__(f'{app} is streaming to the board')
        self.app = app


class Refused(RuntimeError):
    """HTTP 400: the request was refused. .reply has "streaming" (is the stream still mine?)
    and, for a JPEG picture, "reason": "bad_jpeg" (only this picture) or "jpeg_off" (the
    board takes no JPEG now: send raw pictures)."""

    def __init__(self, reply):
        super().__init__(reply.get('message') or 'HTTP 400')
        self.reply = reply


class AIFaceStream:
    def __init__(self, app, lease=5, discovery=DISCOVERY):
        self.app, self.lease, self.session = app, lease, None
        self.discovery = discovery
        self.base = self.token = None

    def _find(self):
        info = json.loads(self.discovery.read_text())   # rewritten each time AI Face starts
        self.base = f"http://127.0.0.1:{info['port']}"   # not "localhost": the Host must match
        self.token = info['token']

    def _call(self, method, path, body=None, content_type='application/octet-stream'):
        if self.base is None:
            self._find()
        headers = {'X-ESP-Token': self.token, 'Content-Type': content_type}
        if self.session:
            headers['X-Stream-Session'] = self.session
        req = urllib.request.Request(self.base + path, data=body, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                return json.loads(r.read())
        except urllib.error.HTTPError as e:
            reply = json.loads(e.read() or b'{}')
            if e.code == 409:
                raise Busy(reply.get('busy_by'))
            if e.code == 400:
                raise Refused(reply)
            if e.code == 403:
                self.base = None   # AI Face restarted: new port and token
            raise RuntimeError(reply.get('message') or f'HTTP {e.code}')
        except urllib.error.URLError:
            self.base = None       # AI Face not running (or restarting)
            raise

    def info(self):
        """Can I stream now? (board connected, who streams). Needs no session."""
        return self._call('GET', '/stream/info')

    def start(self):
        reply = self._call('POST', '/stream/start', json.dumps({'app': self.app, 'lease': self.lease}).encode())
        self.session = reply['session']
        return reply

    def frame(self, rgb565le):
        """Send one whole picture; returns False when the stream ended (swipe, timeout, ...)."""
        return bool(self.send_frame(rgb565le).get('streaming'))

    def jpeg(self, data):
        """Send one whole JPEG (baseline, 240x240, 4:2:0, at most JPEG_MAX bytes) when the
        board takes them ("jpeg" in formats); returns False when the stream ended."""
        return bool(self.send_frame(data, 'image/jpeg').get('streaming'))

    def send_frame(self, data, content_type='application/octet-stream'):
        """Send a picture and return the full reply, including USB bytes and transfer loss."""
        return self._call('POST', '/stream/frame', data, content_type)

    def stats(self):
        """Read the active stream's JPEG counters and board timings."""
        return self._call('POST', '/stream/stats', b'')

    def keepalive(self):
        return bool(self._call('POST', '/stream/keepalive', b'').get('streaming'))

    def stop(self):
        if self.session:
            try:
                self._call('POST', '/stream/stop', b'')
            finally:
                self.session = None


def rgb565(r, g, b):
    v = ((r & 0xF8) << 8) | ((g & 0xFC) << 3) | (b >> 3)
    return bytes((v & 255, v >> 8))


def ball_frame(t):
    """A dark screen with a ball moving on a circle (only the circle is visible on the board)."""
    bg, ball = rgb565(10, 14, 40), rgb565(255, 140, 40)
    px = bytearray(bg * SIZE * SIZE)
    cx, cy, r = 120 + 70 * math.cos(t), 120 + 70 * math.sin(1.3 * t), 22
    for y in range(max(0, int(cy - r)), min(SIZE, int(cy + r) + 1)):
        dx = math.sqrt(max(0.0, r * r - (y - cy) ** 2))
        x0, x1 = max(0, int(cx - dx)), min(SIZE, int(cx + dx) + 1)
        px[(y * SIZE + x0) * 2:(y * SIZE + x1) * 2] = ball * (x1 - x0)
    return bytes(px)


def latest_from_stdin(box, done):
    """Read raw frames from stdin, keeping only the newest (a slow board drops frames instead
    of slowing the video down)."""
    while True:
        data = sys.stdin.buffer.read(FRAME_BYTES)
        if len(data) < FRAME_BYTES:
            break
        box[0] = data
    done.set()


def jpegs(pipe, limit=None, too_big=None):
    """Whole JPEG pictures, SOI to EOI, from a byte stream of them one after the other (ffmpeg's
    `-c:v mjpeg -f image2pipe` output). Cuts at the first EOI after each SOI: right for ffmpeg's
    pictures, which carry no embedded thumbnail. Bytes outside a picture are skipped. With a
    limit, a picture longer than that (or one whose EOI never comes) is dropped as soon as it
    is too long, too_big() is called, and reading goes on at the next SOI."""
    buf = b''
    while True:
        chunk = pipe.read1(65536)   # what has arrived, without waiting for a full 64 KB
        if not chunk:
            return
        buf += chunk
        while True:
            start = buf.find(SOI)
            if start < 0:
                buf = buf[-1:]   # might be the first byte of the next SOI
                break
            end = buf.find(EOI, start + 2)
            if limit is not None and (end + 2 - start if end >= 0 else len(buf) - start) > limit:
                if too_big:
                    too_big()
                buf = buf[start + 2:]   # not this one: look for the next SOI
                continue
            if end < 0:
                buf = buf[start:]
                break
            yield buf[start:end + 2]
            buf = buf[end + 2:]


def latest_jpeg_from_stdin(box, done):
    """Like latest_from_stdin, for a stream of JPEG pictures. Pictures the board cannot take
    are skipped (said once), so they neither go nor count as sent: the lease is still renewed."""
    warned = []

    def too_big():
        if not warned:
            print(f'Skipping pictures over {JPEG_MAX} bytes: raise ffmpeg -q:v.', file=sys.stderr)
            warned.append(True)
    for picture in jpegs(sys.stdin.buffer, JPEG_MAX, too_big):
        box[0] = picture
    done.set()


def skip_bad_jpegs(face):
    """face.jpeg, except that a picture the server refuses by itself ("bad_jpeg": e.g. one
    broken picture in a long video) is skipped, said once, and the video goes on."""
    warned = []

    def send(data):
        try:
            return face.jpeg(data)
        except Refused as refused:
            if not (refused.reply.get('streaming') and refused.reply.get('reason') == 'bad_jpeg'):
                raise
            if not warned:
                print(f'Skipping pictures the board cannot draw: {refused}', file=sys.stderr)
                warned.append(True)
            return True
    return send


def play(face, box, done, send):
    """Send the newest picture in box[0] each time the last one was taken, until the input
    ends (done) or the stream does. Nothing new: renew the lease now and then."""
    sent, last = None, time.monotonic()
    while not done.is_set() or box[0] is not sent:
        frame = box[0]
        if frame is None or frame is sent:
            time.sleep(0.005)
            if time.monotonic() - last > 1:
                if not face.keepalive():
                    return
                last = time.monotonic()
            continue
        sent, last = frame, time.monotonic()
        if not send(frame):
            return


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--app', default='Stream example')
    parser.add_argument('--hold', type=float, help='show one picture for this many seconds')
    parser.add_argument('--raw', action='store_true', help='240x240 rgb565le frames from stdin')
    parser.add_argument('--mjpeg', '--jpeg', action='store_true',
                        help='240x240 baseline 4:2:0 JPEG pictures one after another from stdin (ffmpeg image2pipe)')
    parser.add_argument('--seconds', type=float, default=20, help='how long the demo runs')
    args = parser.parse_args()

    face = AIFaceStream(args.app, lease=args.hold or 5)
    info = face.info()
    if not info['board'] or info['supported'] is False:
        sys.exit('No board, or its firmware is too old for streaming.')
    try:
        started = face.start()
    except Busy as busy:
        sys.exit(f'{busy.app} is streaming now; try again later.')
    if args.mjpeg and 'jpeg' not in started.get('formats', []):
        face.stop()
        sys.exit('This board does not take JPEG pictures (firmware too old, or no memory for them): use --raw.')
    try:
        if args.hold:
            face.frame(ball_frame(0))
            return   # AI Face keeps it on screen until the lease runs out
        if args.raw:
            box, done = [None], threading.Event()
            threading.Thread(target=latest_from_stdin, args=(box, done), daemon=True).start()
            play(face, box, done, face.frame)
            face.stop()
            return
        if args.mjpeg:
            box, done = [None], threading.Event()
            threading.Thread(target=latest_jpeg_from_stdin, args=(box, done), daemon=True).start()
            play(face, box, done, skip_bad_jpegs(face))
            face.stop()
            return
        start = time.monotonic()
        while time.monotonic() - start < args.seconds:
            if not face.frame(ball_frame(time.monotonic() - start)):
                print('The board left the stream (swipe or another screen).')
                return
        face.stop()
    except BaseException:
        face.stop()
        raise


if __name__ == '__main__':
    main()
