import io
import os
import pty
import random
import select
import sys
import tempfile
import threading
import time
import tty
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import isolate  # noqa: E402,F401  (temporary HOME for the whole test run)
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'core'))
from aiface import moods as face_modes  # noqa: E402
from aiface import server, stream  # noqa: E402
from aiface.board import Device  # noqa: E402

N = stream.SIZE


def picture(fill=0x0000, dots=()):
    """A 240x240 frame of one color with a few colored squares (x, y, size, color)."""
    px = bytearray(fill.to_bytes(2, 'little') * N * N)
    for x, y, s, c in dots:
        for j in range(y, min(N, y + s)):
            for i in range(x, min(N, x + s)):
                px[(j * N + i) * 2:(j * N + i) * 2 + 2] = c.to_bytes(2, 'little')
    return bytes(px)


def seen(frame):
    """What the round screen shows of a frame: tiles wholly outside the circle are never sent."""
    out = bytearray(frame)
    for ty in range(0, N, stream.TILE):
        for tx in range(0, N, stream.TILE):
            if (tx, ty) not in stream.VISIBLE:
                for j in range(ty, ty + stream.TILE):
                    out[(j * N + tx) * 2:(j * N + tx + stream.TILE) * 2] = bytes(stream.TILE * 2)
    return bytes(out)


def jpeg(w=N, h=N, sof=0xC0, sampling=(0x22, 0x11, 0x11), restart=False, scan=b'\x12\x34\x56\x78'):
    """A small JPEG file made by hand: headers like an encoder writes, then a few scan bytes.
    The board would not draw it; jpeg_info only reads the headers and skips the scan."""
    def seg(marker, body):
        return bytes((0xFF, marker)) + (len(body) + 2).to_bytes(2, 'big') + body
    comps = b''.join(bytes((k + 1, s, min(k, 1))) for k, s in enumerate(sampling))
    out = b'\xff\xd8' + seg(0xE0, b'JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00')
    out += seg(0xDB, b'\x00' + bytes(range(1, 65)))
    out += seg(sof, b'\x08' + h.to_bytes(2, 'big') + w.to_bytes(2, 'big') + bytes((len(sampling),)) + comps)
    out += seg(0xC4, b'\x00' + bytes(16))
    if restart:
        out += seg(0xDD, b'\x00\x0f')
    out += seg(0xDA, bytes((len(sampling),)) + b''.join(bytes((k + 1, 0)) for k in range(len(sampling))) + b'\x00\x3f\x00')
    return out + scan + b'\xff\xd9'


def apply(screen, pieces):
    for x, y, w, h, enc, data in pieces:
        px = stream.unpack(enc, data, w * h)
        for j in range(h):
            screen[((y + j) * N + x) * 2:((y + j) * N + x + w) * 2] = px[j * w * 2:(j + 1) * w * 2]


class EncodeTests(unittest.TestCase):
    def test_first_picture_is_whole_and_small_when_flat(self):
        frame = picture(0x1234)
        out = stream.pieces(None, frame)
        screen = bytearray(stream.FRAME_BYTES)
        apply(screen, out)
        self.assertEqual(seen(screen), seen(frame))
        self.assertTrue(all(enc == stream.RUNS for *_, enc, _ in out))
        self.assertLess(sum(len(p[5]) for p in out), 3000)   # vs 115200 raw

    def test_only_changes_are_sent(self):
        old = picture(0, [(100, 100, 10, 0xFFFF)])
        new = picture(0, [(104, 100, 10, 0xFFFF)])
        self.assertEqual(stream.pieces(old, old), [])
        out = stream.pieces(old, new)
        self.assertEqual([(x, y, w, h) for x, y, w, h, *_ in out], [(96, 96, 32, 16)])
        screen = bytearray(old)
        apply(screen, out)
        self.assertEqual(bytes(screen), new)

    def test_noise_uses_raw_and_fits_the_board(self):
        rng = random.Random(4)
        old = bytes(stream.FRAME_BYTES)
        new = bytes(rng.randrange(256) for _ in range(stream.FRAME_BYTES))
        out = stream.pieces(old, new)
        for x, y, w, h, enc, data in out:
            self.assertLessEqual(w * h, stream.MAX_PIXELS)
            self.assertLessEqual(len(data), stream.MAX_BYTES)
            self.assertTrue(0 <= x and x + w <= N and 0 <= y and y + h <= N)
        self.assertTrue(any(enc == stream.RAW for *_, enc, _ in out))
        screen = bytearray(old)
        apply(screen, out)
        self.assertEqual(seen(screen), seen(new))

    def test_random_edits_rebuild_exactly(self):
        rng = random.Random(7)
        frame = picture(0x0841)
        screen = bytearray(frame)
        for _ in range(20):
            dots = [(rng.randrange(N), rng.randrange(N), rng.randrange(1, 40), rng.randrange(65536)) for _ in range(5)]
            new = picture(0x0841, dots)
            apply(screen, stream.pieces(frame, new))
            self.assertEqual(seen(screen), seen(new))
            frame = new

    def test_runs_split_at_256(self):
        data = stream.runs((0xABCD).to_bytes(2, 'little') * 600)
        self.assertEqual(data, bytes((255, 0xCD, 0xAB, 255, 0xCD, 0xAB, 87, 0xCD, 0xAB)))
        with self.assertRaises(ValueError):
            stream.pieces(None, b'short')

    def test_corners_off_the_circle_are_not_sent(self):
        self.assertEqual(N * N // stream.TILE ** 2 - len(stream.VISIBLE), 24)
        self.assertNotIn((0, 0), stream.VISIBLE)
        self.assertIn((112, 0), stream.VISIBLE)   # the top of the circle
        corner = picture(0, [(0, 0, 16, 0xFFFF), (224, 224, 16, 0xFFFF)])
        self.assertEqual(stream.pieces(picture(0), corner), [])
        for x, y, w, h, *_ in stream.pieces(None, picture(0x1234)):
            for ty in range(y, y + h, stream.TILE):
                for tx in range(x, x + w, stream.TILE):
                    self.assertIn((tx, ty), stream.VISIBLE)

    def test_names_and_leases(self):
        self.assertEqual(stream.app_name(None), stream.USER_APP)
        self.assertEqual(stream.app_name('  Cats  in Menubar '), 'Cats in Menubar')
        for bad in ('', '   ', 'x' * 61, 3):
            with self.assertRaises(ValueError):
                stream.app_name(bad)
        self.assertEqual(stream.lease_seconds(None), stream.LEASE)
        self.assertEqual(stream.lease_seconds(30), 30.0)
        for bad in (0, 601, True, '5'):
            with self.assertRaises(ValueError):
                stream.lease_seconds(bad)

    def test_jpeg_info_takes_baseline_240_420(self):
        self.assertEqual(stream.jpeg_info(jpeg()), dict(width=N, height=N, sampling='4:2:0', restart=False))
        self.assertTrue(stream.jpeg_info(jpeg(restart=True))['restart'])
        # 0xFF in the scan data: stuffed, restart markers and fill bytes are skipped.
        stream.jpeg_info(jpeg(scan=b'\x12\xff\x00\x34\xff\xd0\x56\xff\xff\xd1\x78'))
        self.assertLess(len(jpeg()), 300)

    def test_jpeg_info_refuses_what_the_board_cannot_draw(self):
        cases = {'progressive': jpeg(sof=0xC2), 'extended': jpeg(sof=0xC1),
                 'size': jpeg(w=320, h=240), 'size2': jpeg(w=240, h=239),
                 '4:4:4': jpeg(sampling=(0x11, 0x11, 0x11)), '4:2:2': jpeg(sampling=(0x21, 0x11, 0x11)),
                 'gray': jpeg(sampling=(0x22,)),
                 'cut': jpeg()[:-20], 'cut_headers': jpeg()[:40] + b'\xff\xd9', 'no_scan': jpeg(scan=b''),
                 'not_jpeg': picture(0)[:500], 'empty': b'', 'eoi_only': b'\xff\xd8\xff\xd9',
                 'two_pictures': jpeg() + jpeg(), 'eoi_in_scan': jpeg(scan=b'\x12\xff\xd9\x34'),
                 'empty_sos': jpeg().replace(b'\xff\xda\x00\x0c', b'\xff\xda\x00\x02', 1)}
        for name, data in cases.items():
            with self.subTest(name), self.assertRaises(ValueError) as ctx:
                stream.jpeg_info(data)
            if name == 'progressive':
                self.assertIn('progressive', str(ctx.exception))
            if name == 'size':
                self.assertIn('320', str(ctx.exception))


class FakeBoard:
    """The board side of streaming over a pseudo terminal, like the firmware."""

    def __init__(self, master, old_firmware=False, jpeg=True):
        self.master, self.old, self.jpeg = master, old_firmware, jpeg
        self.memory, self.corrupt, self.jpegs = True, False, []   # JPEG buffers fit; bytes arrive whole
        self.mute = 0   # replies lost on the way to the Mac (the picture is still drawn)
        self.stats = '2:1:100:200:300'
        self.screen = bytearray(stream.FRAME_BYTES)
        self.on = False
        self.lines, self.leave_after = [], None
        self.sent, self.rest = threading.Lock(), b''
        self.worker = threading.Thread(target=self.run, daemon=True)
        self.worker.start()

    def read(self, n, buf):
        while len(buf) < n:
            if not select.select([self.master], [], [], 2)[0]:
                break
            buf += os.read(self.master, 65536)
        return buf

    def run(self):
        buf = b''
        while True:
            try:
                while b'\n' not in buf:
                    # A lost reply can leave the host quiet through its reply timeout and
                    # resync delay. Leave room for both before taking the fake board offline.
                    if not select.select([self.master], [], [], 5)[0]:
                        return
                    chunk = os.read(self.master, 65536)
                    if not chunk:
                        return
                    buf += chunk
            except OSError:
                return
            line, buf = buf.split(b'\n', 1)
            text = line.decode()
            with self.sent:   # one writer at a time (swipe() writes from the test thread)
                self.handle(text, buf)
                buf = self.rest

    def swipe(self, screen):
        """A touch swipe on the board: it leaves the stream screen and says so."""
        with self.sent:
            self.on = False
            os.write(self.master, f'EVT SCREEN:{screen}\r\n'.encode())

    def handle(self, text, buf):
        self.lines.append(text)
        reply = 'ERR COMMAND'
        if self.old and text.startswith('STREAM'):
            reply = 'ERR COMMAND'
        elif text == 'STREAM:ON':
            self.on, reply = True, 'OK STREAM'
        elif text == 'STREAM:OFF':
            self.on, reply = False, 'OK STREAM'
        elif text == 'STREAM:PING':
            reply = 'OK STREAM' if self.on else 'ERR STREAM'
        elif text == 'STREAM:CAPS':
            reply = 'OK STREAM:CAPS:jpeg' if self.jpeg else 'ERR COMMAND'   # v2 firmware does not know it
        elif text == 'STREAM:STATS':
            reply = 'OK STREAM:STATS:' + self.stats if self.jpeg else 'ERR COMMAND'
        elif text.startswith('STREAM:J:') and self.jpeg:
            seq, n, s = map(int, text[9:].split(':'))
            buf = self.read(n, buf)
            data, buf = buf[:n], buf[n:]
            if stream.checksum(data) != s or self.corrupt:
                self.corrupt, reply = False, 'ERR DATA'
            elif not self.on:
                reply = 'ERR STREAM'
            elif not self.memory:
                reply = 'ERR MEMORY'
            else:
                self.jpegs.append(data)
                reply = f'OK J:{seq}'
        elif text.startswith('STREAM:'):
            x, y, w, h, enc, n, s = map(int, text[7:].split(':'))
            buf = self.read(n, buf)
            data, buf = buf[:n], buf[n:]
            if stream.checksum(data) != s:
                reply = 'ERR DATA'
            elif not self.on:
                reply = 'ERR STREAM'
            else:
                apply(self.screen, [(x, y, w, h, enc, data)])
                reply = 'OK STREAM'
                if self.leave_after is not None:
                    self.leave_after -= 1
                    if self.leave_after == 0:
                        self.on = False   # e.g. a swipe on the board
        elif text.startswith(('BEGIN:', 'FRAME:', 'COMMIT', 'PLAY:', 'OWNER:')):
            reply = {'BEGIN': 'OK BEGIN', 'FRAME': 'OK FRAME', 'COMMIT': 'OK COMMIT',
                     'PLAY': 'OK PLAY', 'OWNER': 'OK OWNER'}[text.split(':')[0]]
        if self.mute and reply.startswith('OK J'):
            self.mute -= 1
            return
        os.write(self.master, (reply + '\r\n').encode())
        self.rest = buf


class StreamDeviceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.patches = [patch.object(face_modes, 'SETTINGS', Path(self.tmp.name) / 's.json'),
                        patch('aiface.history.record')]
        for p in self.patches:
            p.start()
        self.master, slave = pty.openpty()
        tty.setraw(slave)
        self.device = Device()
        self.device.fd = slave

    def tearDown(self):
        self.device.close()
        os.close(self.master)
        for p in self.patches:
            p.stop()
        self.tmp.cleanup()

    def test_frames_reach_the_board_and_faces_wait(self):
        board = FakeBoard(self.master)
        d = self.device
        d.stream_start()
        self.assertTrue(d.streaming and d.status()['streaming'])
        first = picture(0x0010, [(20, 20, 30, 0xF800)])
        r = d.stream_frame(first)
        self.assertTrue(r['streaming'])
        self.assertEqual(seen(board.screen), seen(first))
        second = picture(0x0010, [(25, 20, 30, 0xF800)])
        r = d.stream_frame(second)
        self.assertEqual(seen(board.screen), seen(second))
        self.assertLess(r['bytes'], 2000)
        # Nothing changed: nothing sent (a ping only after a quiet second).
        board.lines.clear()
        self.assertEqual(d.stream_frame(second)['pieces'], 0)
        d.stream_sent -= 2
        d.stream_frame(second)
        self.assertEqual(board.lines, ['STREAM:PING'])
        # A face from an AI does not interrupt the stream; it shows when streaming ends.
        happy = next(m for m in face_modes.emotions() if m['id'] == 'happy')
        board.lines.clear()
        d.show_emotion(happy, 'claude')
        self.assertFalse(any(line.startswith('PLAY') for line in board.lines))
        self.assertEqual(d.view()['emotion'], 'happy')   # the menu bar shows it right away
        d.stream_stop()
        self.assertFalse(d.streaming or board.on)
        self.assertTrue(any(line.startswith('PLAY') for line in board.lines))

    def test_board_leaving_stops_the_stream(self):
        board = FakeBoard(self.master)
        board.leave_after = 1
        d = self.device
        d.stream_start()
        d.stream_frame(picture(0))
        r = d.stream_frame(picture(0, [(100, 100, 8, 0xFFFF)]))
        self.assertFalse(r['streaming'] or d.streaming)
        self.assertEqual(d.stream_frame(picture(0))['streaming'], False)
        # A swipe reported by the board ends it too.
        board.on, d.streaming = True, True
        d.event('EVT SCREEN:fire')
        self.assertFalse(d.streaming)
        self.assertEqual(d.screen, 'fire')

    def test_old_firmware_is_explained(self):
        FakeBoard(self.master, old_firmware=True)
        with self.assertRaises(ValueError) as ctx:
            self.device.stream_start()
        self.assertIn('펌웨어', str(ctx.exception))
        self.assertFalse(self.device.streaming)

    def test_needs_a_board(self):
        self.device.close()
        with self.assertRaises(ValueError):
            self.device.stream_start()
        self.assertEqual(self.device.stream_frame(picture(0))['streaming'], False)


    def test_one_app_at_a_time_and_ai_face_takes_over(self):
        board = FakeBoard(self.master)
        d = self.device
        cats = d.stream_start('Cats in Menubar')
        self.assertEqual((cats['app'], cats['streaming'], cats['busy_by']), ('Cats in Menubar', True, 'Cats in Menubar'))
        self.assertTrue(cats['session'])
        with self.assertRaises(stream.StreamBusy) as ctx:
            d.stream_start('Other app')
        self.assertEqual(ctx.exception.app, 'Cats in Menubar')
        with self.assertRaises(stream.StreamBusy):
            d.stream_frame(picture(0), 'not-the-session')
        with self.assertRaises(stream.StreamBusy):
            d.stream_frame(picture(0))   # no session: AI Face's own window, which did not start it
        self.assertTrue(d.stream_frame(picture(0, [(100, 100, 20, 0xF800)]), cats['session'])['streaming'])
        info = d.stream_info()
        self.assertEqual((info['busy_by'], info['size'], info['format']), ('Cats in Menubar', 240, 'rgb565le'))
        self.assertNotIn('session', info)   # never handed to others
        # AI Face's own window takes the board without a black flash (no second STREAM:ON).
        board.lines.clear()
        mine = d.stream_start()
        self.assertEqual(mine['app'], stream.USER_APP)
        self.assertEqual(board.lines, ['STREAM:PING'])
        with self.assertRaises(stream.StreamBusy):
            d.stream_frame(picture(0), cats['session'])
        with self.assertRaises(stream.StreamBusy):
            d.stream_start('Cats in Menubar')   # nobody takes it from the user
        self.assertTrue(d.stream_frame(picture(0x0010))['streaming'])
        # Only the owner stops it.
        with self.assertRaises(stream.StreamBusy):
            d.stream_stop(cats['session'])
        self.assertTrue(d.streaming and board.on)
        d.stream_stop()
        self.assertFalse(d.streaming or board.on)
        self.assertTrue(d.stream_start('Other app')['streaming'])
        # The same app starting again (e.g. after a crash) takes over its own stream.
        again = d.stream_start('Other app')
        self.assertTrue(again['streaming'])
        self.assertEqual(d.stream_frame(picture(0), again['session'])['streaming'], True)

    def test_lease_keeps_the_screen_then_ends_it(self):
        board = FakeBoard(self.master)
        d = self.device
        s = d.stream_start('Clock app', lease=3)['session']
        d.stream_frame(picture(0x0841, [(60, 60, 40, 0xFFFF)]), s)
        board.lines.clear()
        start = d.stream_sent
        d.stream_tick(start + 0.5)
        self.assertEqual(board.lines, [])
        d.stream_tick(start + 1.2)   # the server keeps the board's 3 s timer from firing
        self.assertEqual(board.lines, ['STREAM:PING'])
        d.stream_keepalive(s)   # renewed: lives 3 s from now
        self.assertGreater(d.stream_until, start + 2.9)
        d.stream_tick(d.stream_until + 0.1)
        self.assertFalse(d.streaming or board.on)
        self.assertEqual(board.lines[-1], 'STREAM:OFF')
        self.assertEqual(d.stream_keepalive(s), {'streaming': False})

    def test_a_quiet_app_does_not_keep_the_board(self):
        FakeBoard(self.master)
        d = self.device
        d.stream_start('Crashed app')
        with self.assertRaises(stream.StreamBusy):
            d.stream_start('Next app')
        d.stream_until = time.monotonic() - 0.1   # its lease ran out before the next tick
        self.assertEqual(d.stream_start('Next app')['app'], 'Next app')

    def test_bad_picture_leaves_the_stream_running(self):
        board = FakeBoard(self.master)
        d = self.device
        s = d.stream_start('Buggy app')['session']
        with self.assertRaises(ValueError):
            d.stream_frame(b'short', s)
        self.assertTrue(d.streaming and board.on)
        self.assertTrue(d.stream_frame(picture(0), s)['streaming'])

    def test_face_from_an_ai_follows_a_swipe_back_to_the_face(self):
        happy = next(m for m in face_modes.emotions() if m['id'] == 'happy')
        for screen, shown in (('face', True), ('fire', False)):
            with self.subTest(screen=screen):
                board = FakeBoard(self.master)
                d = self.device
                d.screen = 'face'
                d.stream_start()
                d.show_emotion(happy, 'claude')
                board.lines.clear()
                board.swipe(screen)
                deadline = time.monotonic() + 2
                while d.streaming and time.monotonic() < deadline:
                    d.poll_events()
                    time.sleep(0.01)
                self.assertFalse(d.streaming)
                d.catch_up()
                self.assertEqual(any(line.startswith('PLAY') for line in board.lines), shown)
                self.assertFalse(d.face_due)
                # The board thread exits when the line goes quiet; start the next one fresh.
                board.worker.join(3)


class JpegStreamTests(unittest.TestCase):
    """JPEG pictures (API version 2): the board, and the server's /stream requests."""
    setUp, tearDown = StreamDeviceTests.setUp, StreamDeviceTests.tearDown

    def request(self, path, body=b'', session=None, kind=None):
        headers = {'Content-Length': str(len(body))}
        if session:
            headers['X-Stream-Session'] = session
        if kind:
            headers['Content-Type'] = kind
        return server.stream_request(self.device, path, headers, io.BytesIO(body).read)

    def test_stats_require_the_active_owner(self):
        board = FakeBoard(self.master)
        path = '/stream/stats'
        self.assertEqual(self.request(path)[0], 400)
        session = self.device.stream_start('Video app')['session']
        for other in (None, 'wrong-session'):
            self.assertEqual(self.request(path, session=other)[0], 409)
        self.assertNotIn('STREAM:STATS', board.lines)
        expected = dict(frames=2, dropped=1, rx_us=100, dec_us=200, lcd_us=300)
        self.assertEqual(self.request(path, session=session), (200, expected))
        self.device.stream_start()
        self.assertEqual(self.request(path), (200, expected))
        self.assertEqual(self.request(path, session=session)[0], 409)
        board.stats = '2:1:100:200:-300'
        self.assertEqual(self.request(path)[0], 400)
        self.assertTrue(board.on and self.device.streaming)

    def test_board_with_jpeg(self):
        board = FakeBoard(self.master)
        d = self.device
        info = d.stream_start('Video app')
        self.assertTrue(d.stream_jpeg)
        self.assertEqual(board.lines, ['STREAM:ON', 'STREAM:CAPS'])
        self.assertEqual((info['api'], info['formats'], info['jpeg_max_bytes']), (2, ['rgb565le', 'jpeg'], 32768))
        self.assertEqual((info['format'], info['frame_bytes'], info['size']), ('rgb565le', stream.FRAME_BYTES, N))   # v1 keys
        status, r = self.request('/stream/frame', jpeg(), info['session'], 'image/jpeg')
        self.assertEqual((status, r['streaming'], r['bytes'], r['format']), (200, True, len(jpeg()), 'jpeg'))
        self.assertEqual(board.jpegs, [jpeg()])
        self.assertTrue(board.lines[-1].startswith(f'STREAM:J:{d.stream_seq}:{len(jpeg())}:'))
        d.stream_stop(info['session'])
        self.assertEqual(d.stream_info()['formats'], ['rgb565le', 'jpeg'])   # known until the board goes
        d.close()
        self.assertEqual(d.stream_info()['formats'], ['rgb565le'])

    def test_board_without_jpeg_streams_tiles_and_refuses_jpeg(self):
        board = FakeBoard(self.master, jpeg=False)
        d = self.device
        info = d.stream_start('Video app')
        self.assertIs(d.stream_jpeg, False)
        self.assertEqual((info['api'], info['formats']), (2, ['rgb565le']))
        status, r = self.request('/stream/frame', jpeg(), info['session'], 'image/jpeg; charset=binary')
        self.assertEqual((status, r['streaming'], r['reason']), (400, True, 'jpeg_off'))
        self.assertIn('raw', r['message'])
        status, r = self.request('/stream/stats', session=info['session'])
        self.assertEqual((status, r['streaming']), (400, True))
        self.assertTrue(d.streaming and board.on)
        self.assertFalse(any(line.startswith('STREAM:J') for line in board.lines))
        status, r = self.request('/stream/frame', picture(0x0010), info['session'], 'application/octet-stream')
        self.assertEqual((status, r['streaming']), (200, True))
        self.assertEqual(seen(board.screen), seen(picture(0x0010)))

    def test_raw_after_jpeg_goes_whole(self):
        board = FakeBoard(self.master)
        d = self.device
        s = d.stream_start('Video app')['session']
        still = picture(0x0841, [(60, 60, 40, 0xFFFF)])
        d.stream_frame(still, s)
        self.assertEqual(d.stream_frame(still, s)['pieces'], 0)
        d.stream_jpeg_frame(jpeg(), s)
        self.assertIsNone(d.stream_last)
        board.screen[:] = bytes(stream.FRAME_BYTES)   # the JPEG covered the whole screen
        r = d.stream_frame(still, s)
        self.assertEqual(r['pieces'], len(stream.pieces(None, still)))
        self.assertEqual(seen(board.screen), seen(still))

    def test_bad_jpeg_or_other_app_leaves_the_stream(self):
        board = FakeBoard(self.master)
        d = self.device
        s = d.stream_start('Video app')['session']
        for bad in (jpeg(sof=0xC2), jpeg(w=200), jpeg()[:-30], b'', b'\xff' * (stream.JPEG_MAX + 1)):
            status, r = self.request('/stream/frame', bad, s, 'image/jpeg')
            self.assertEqual((status, r['streaming'], r['reason']), (400, True, 'bad_jpeg'))   # this picture only
        self.assertTrue(d.streaming and board.on)
        self.assertEqual(board.jpegs, [])
        for other in (jpeg(), jpeg(sof=0xC2), b'\xff' * (stream.JPEG_MAX + 1)):   # 409 comes first
            status, r = self.request('/stream/frame', other, 'someone-else', 'image/jpeg')
            self.assertEqual((status, r['busy_by'], r['streaming']), (409, 'Video app', False))
        # A body shorter than its Content-Length (the app went away) is not sent on.
        headers = {'Content-Length': str(len(jpeg()) + 10), 'X-Stream-Session': s, 'Content-Type': 'image/jpeg'}
        status, r = server.stream_request(d, '/stream/frame', headers, io.BytesIO(jpeg()).read)
        self.assertEqual((status, r['streaming'], r['reason']), (400, True, 'bad_jpeg'))
        status, r = self.request('/stream/frame', b'\x00' * 10, s)   # raw pictures carry no reason
        self.assertEqual(status, 400)
        self.assertNotIn('reason', r)
        self.assertEqual(self.request('/stream/frame', jpeg(), s, 'image/jpeg')[0], 200)
        self.assertEqual(len(board.jpegs), 1)

    def test_no_memory_lost_bytes_and_leaving(self):
        board = FakeBoard(self.master)
        d = self.device
        s = d.stream_start('Video app')['session']
        board.corrupt = True
        r = d.stream_jpeg_frame(jpeg(), s)
        self.assertEqual((r['streaming'], r.get('lost')), (True, True))
        self.assertTrue(d.stream_jpeg_frame(jpeg(), s)['streaming'])
        # No room for the JPEG buffers: tiles until the next STREAM:ON, which tries again.
        board.memory = False
        status, r = self.request('/stream/frame', jpeg(), s, 'image/jpeg')
        self.assertEqual((status, r['streaming'], r['reason']), (400, True, 'jpeg_off'))
        status, r = self.request('/stream/frame', jpeg(), s, 'image/jpeg')   # known now: refused before USB
        self.assertEqual((status, r['reason']), (400, 'jpeg_off'))
        self.assertEqual(d.stream_info()['formats'], ['rgb565le'])
        self.assertTrue(d.stream_frame(picture(0x0010), s)['streaming'])
        d.stream_stop(s)
        board.memory = True
        s = d.stream_start('Video app')['session']
        self.assertEqual(d.stream_jpeg_frame(jpeg(), s)['bytes'], len(jpeg()))
        # A reply lost on the line: the server stops waiting well before the board's 3 s
        # without data, and the next picture goes as usual.
        board.mute = 1
        started = time.monotonic()
        r = d.stream_jpeg_frame(jpeg(), s)
        took = time.monotonic() - started
        self.assertEqual((r['streaming'], r.get('lost')), (True, True))
        self.assertLess(took, 2.5)
        self.assertEqual(d.stream_jpeg_frame(jpeg(), s)['bytes'], len(jpeg()))
        # The board left the stream screen.
        board.on = False
        self.assertFalse(d.stream_jpeg_frame(jpeg(), s)['streaming'] or d.streaming)


if __name__ == '__main__':
    unittest.main()
