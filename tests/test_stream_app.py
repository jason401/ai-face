"""Streaming v3 stage 5 (docs/STREAMING_V3.md): the app's JPEG/raw encoder (Swift, checked
without a board: every JPEG it would send passes the server's jpeg_info) and the --mjpeg path
of tools/stream_example.py (pictures cut from a pipe, newest one sent)."""
import io
import os
import pty
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import tty
import unittest
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import isolate  # noqa: E402,F401  (temporary HOME for the whole test run)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'core'))
sys.path.insert(0, str(ROOT / 'tools'))
from aiface import moods as face_modes  # noqa: E402
from aiface import server, stream  # noqa: E402
from aiface.board import Device  # noqa: E402
import stream_example  # noqa: E402
import test_stream  # noqa: E402
from test_stream import FakeBoard, jpeg, picture  # noqa: E402

ARCH = os.uname().machine


@unittest.skipUnless(shutil.which('xcrun'), 'needs Xcode command line tools')
class EncoderChecks(unittest.TestCase):
    def test_swift_encoder(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary, out = Path(tmp) / 'check', Path(tmp) / 'jpegs'
            out.mkdir()
            built = subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-Onone', '-target', f'{ARCH}-apple-macos13.0',
                                    '-o', str(binary), str(ROOT / 'app/macos/StreamEncoder.swift'),
                                    str(ROOT / 'tools/tests/stream_encoder_check/main.swift')],
                                   capture_output=True, text=True, timeout=600)
            self.assertEqual(built.returncode, 0, built.stderr[-2000:])
            run = subprocess.run([str(binary), str(out)], capture_output=True, text=True, timeout=120)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn('stream encoder: OK', run.stdout)
            files = sorted(out.glob('*.jpg'))
            self.assertGreater(len(files), 40)
            for f in files:
                data = f.read_bytes()
                with self.subTest(f.name):
                    self.assertLessEqual(len(data), stream.JPEG_MAX)
                    self.assertEqual(stream.jpeg_info(data)['sampling'], '4:2:0')   # baseline 240x240 too, or it raises


@unittest.skipUnless(shutil.which('xcrun'), 'needs Xcode command line tools')
class VideoPlayerChecks(unittest.TestCase):
    def test_swift_local_video_player(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            binary, out = tmp_path / 'video_check', tmp_path / 'out'
            out.mkdir()
            built = subprocess.run([
                'xcrun', 'swiftc', '-swift-version', '5', '-Onone', '-target', f'{ARCH}-apple-macos13.0',
                '-framework', 'AVFoundation', '-framework', 'CoreMedia', '-framework', 'CoreVideo',
                '-framework', 'CoreImage', '-framework', 'CoreGraphics',
                '-o', str(binary),
                str(ROOT / 'app/macos/StreamEncoder.swift'),
                str(ROOT / 'app/macos/VideoPlayer.swift'),
                str(ROOT / 'tools/tests/video_player_check/main.swift'),
            ], capture_output=True, text=True, timeout=600)
            self.assertEqual(built.returncode, 0, built.stderr[-2000:])
            cmd = [str(binary), str(out)]
            if shutil.which('ffmpeg'):
                bad_codec = tmp_path / 'unsupported_flv.mov'
                mux = subprocess.run([
                    'ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'color=c=red:s=160x120:r=24:d=0.5',
                    '-c:v', 'flv', str(bad_codec),
                ], capture_output=True, text=True, timeout=60)
                self.assertEqual(mux.returncode, 0, mux.stderr[-2000:])
                cmd.append(str(bad_codec))
            run = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn('video player: OK', run.stdout)
            files = sorted(out.glob('video_*.jpg'))
            self.assertGreater(len(files), 0)
            for f in files:
                data = f.read_bytes()
                with self.subTest(f.name):
                    self.assertLessEqual(len(data), stream.JPEG_MAX)
                    self.assertEqual(stream.jpeg_info(data)['sampling'], '4:2:0')


@unittest.skipUnless(shutil.which('xcrun'), 'needs Xcode command line tools')
class VideoStreamChecks(unittest.TestCase):
    def test_swift_video_stream_controller(self):
        """app/macos/VideoStream.swift against a fake server and player (tools/tests/video_stream_check)."""
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'video_stream_check'
            built = subprocess.run([
                'xcrun', 'swiftc', '-swift-version', '5', '-Onone', '-target', f'{ARCH}-apple-macos13.0',
                '-framework', 'AVFoundation', '-framework', 'CoreMedia', '-framework', 'CoreVideo',
                '-framework', 'CoreImage', '-framework', 'CoreGraphics', '-o', str(binary),
                *(str(ROOT / 'app/macos' / name) for name in ('API.swift', 'StreamEncoder.swift', 'VideoPlayer.swift',
                                                               'VideoStream.swift', 'YouTubeVideo.swift')),
                str(ROOT / 'tools/tests/video_stream_check/main.swift'),
            ], capture_output=True, text=True, timeout=600)
            self.assertEqual(built.returncode, 0, built.stderr[-2000:])
            if youtube := os.environ.get('AIFACE_YOUTUBE_SMOKE'):
                for url in youtube.split():
                    with self.subTest(url=url):
                        run = subprocess.run([str(binary), '--youtube-smoke', url, tmp],
                                             capture_output=True, text=True, timeout=125)
                        print(run.stdout, end='')
                        self.assertEqual(run.returncode, 0, run.stderr)
                        self.assertIn('Public YouTube video: OK', run.stdout)
                return
            ffmpeg = shutil.which('ffmpeg')
            openssl = shutil.which('openssl')
            if ffmpeg and openssl:
                run = self.run_with_https_playlist(binary, Path(tmp), ffmpeg, openssl)
                self.assertIn('YouTube HLS over HTTPS: OK', run.stdout, run.stdout + run.stderr)
                print('YouTube HLS over HTTPS: OK')
            else:
                run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=120)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn('video stream: OK', run.stdout)

    def run_with_https_playlist(self, binary, work, ffmpeg, openssl):
        """Feed real FFmpeg with a local HTTPS playlist while keeping the app's decoder options."""
        media_dir = work / 'playlist'
        media_dir.mkdir()
        made = subprocess.run([
            ffmpeg, '-v', 'error', '-f', 'lavfi', '-i', 'color=blue:s=160x120:r=30:d=9',
            '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=9',
            '-c:v', 'mpeg2video', '-g', '90', '-c:a', 'aac', '-f', 'hls', '-hls_time', '3',
            '-hls_flags', 'omit_endlist', str(media_dir / 'live.m3u8'),
        ], capture_output=True, text=True, timeout=30)
        self.assertEqual(made.returncode, 0, made.stderr)
        cert, key = work / 'certificate.pem', work / 'key.pem'
        made = subprocess.run([
            openssl, 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-sha256', '-days', '1',
            '-subj', '/CN=127.0.0.1', '-keyout', str(key), '-out', str(cert),
        ], capture_output=True, text=True, timeout=30)
        self.assertEqual(made.returncode, 0, made.stderr)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)

        class PlaylistHandler(SimpleHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'

            def log_message(self, *args):
                pass

        with ThreadingHTTPServer(('127.0.0.1', 0), partial(PlaylistHandler, directory=media_dir)) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            fixture_url = f'https://127.0.0.1:{server.server_port}/live.m3u8'
            decoder = work / 'local-hls-decoder'
            decoder.write_text(f"""#!/usr/bin/python3
import os
import sys
args = sys.argv[1:]
media = args.index('-i')
assert args[media + 1].startswith('https://manifest.googlevideo.com/')
assert args[args.index('-protocol_whitelist') + 1] == 'https,tls,tcp,crypto'
assert args[args.index('-f') + 1] == 'hls'
assert '-ss' not in args
args[media + 1] = {fixture_url!r}
executable = {ffmpeg!r}
environment = {{k: v for k, v in os.environ.items() if not k.lower().endswith('_proxy')}}
os.execve(executable, [executable, *args], environment)
""")
            decoder.chmod(0o700)
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                return subprocess.run([str(binary), str(decoder)], capture_output=True, text=True, timeout=120)
            finally:
                server.shutdown()
                thread.join()


class VideoSessionServerTests(unittest.TestCase):
    """The requests VideoStream.swift makes, against the real server and a fake board: its own
    session next to the Streaming test window's session-less requests."""
    setUp, tearDown = test_stream.StreamDeviceTests.setUp, test_stream.StreamDeviceTests.tearDown
    APP = 'AI Face Video'   # VideoStreamController.app

    def request(self, path, body=b'', session=None, kind=None):
        headers = {'Content-Length': str(len(body))}
        if session:
            headers['X-Stream-Session'] = session
        if kind:
            headers['Content-Type'] = kind
        return server.stream_request(self.device, path, headers, io.BytesIO(body).read)

    def start(self, app=APP):
        body = b'{}' if app is None else ('{"app": "%s", "lease": 5}' % app).encode()
        return self.request('/stream/start', body)

    def test_youngil_raw_only_board_returns_to_native_and_still_accepts_tiles(self):
        board = FakeBoard(self.master, jpeg=False)
        self.assertEqual(self.start(stream.AVATAR_APP)[0], 400)
        self.assertFalse(board.on)
        self.assertFalse(self.device.view()['avatar_allowed'])
        self.assertFalse(self.device.view()['avatar_supported'])
        self.assertEqual(self.start()[0], 200)
        self.assertTrue(board.on)

    def test_youngil_old_firmware_is_probed_once_per_connection(self):
        board = FakeBoard(self.master, old_firmware=True)
        self.assertEqual(self.start(stream.AVATAR_APP)[0], 400)
        self.assertFalse(self.device.view()['avatar_allowed'])
        board.lines.clear()
        self.assertEqual(self.start(stream.AVATAR_APP)[0], 409)
        self.assertFalse(board.lines)
        self.device.close()
        self.assertIsNone(self.device.stream_supported)
        self.assertIsNone(self.device.stream_jpeg)

    def test_youngil_dark_sleep_wake_and_reconnect(self):
        board = FakeBoard(self.master)
        d = self.device
        face_modes.save_settings(saver=dict(after=1, type='sleep', clock=False, slide=60),
                                 light=dict(face_modes.LIGHT_DEFAULT, off_sleeping=True))
        d.set_youngil_activity('0')
        status, first = self.start(stream.AVATAR_APP)
        self.assertEqual(status, 200)
        d.set_youngil_activity('locked')
        self.assertFalse(d.view()['avatar_allowed'])
        self.assertEqual(self.request('/stream/stop', session=first['session'])[0], 200)
        self.assertFalse(board.on)
        self.assertIn(f'PLAY:{face_modes.SLEEPING_SLOT}', board.lines)
        self.assertEqual(self.start(stream.AVATAR_APP)[0], 409)
        d.set_youngil_activity('0')
        self.assertEqual(self.start(stream.AVATAR_APP)[0], 200)
        self.assertTrue(board.on)
        d.close()
        self.assertFalse(d.view()['board'])
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        tty.setraw(slave)
        replacement = FakeBoard(master)
        d.fd = slave
        status, new = self.start(stream.AVATAR_APP)
        self.assertEqual(status, 200)
        self.assertNotEqual(new['session'], first['session'])
        self.assertTrue(replacement.on)

    def test_youngil_yields_to_video_and_receives_only_latest_mood(self):
        board = FakeBoard(self.master)
        status, first = self.start(stream.AVATAR_APP)
        self.assertEqual(status, 200)
        for mood in ('listening', 'processing'):
            self.device.show_emotion(next(m for m in face_modes.emotions() if m['id'] == mood),
                                     'gpt', record=False, app_color_key='codex')
        status, reply = self.request('/stream/frame', jpeg(), first['session'], 'image/jpeg')
        self.assertEqual(status, 200)
        self.assertEqual(reply['avatar'], dict(revision=2, emotion='processing', owner='gpt', app_color_key='codex'))
        status, video = self.start()
        self.assertEqual(status, 200)
        self.assertEqual(self.request('/stream/stop', session=first['session'])[0], 409)
        self.assertEqual(self.start(stream.AVATAR_APP)[0], 409)
        self.assertTrue(board.on)
        self.assertEqual(self.device.stream_session, video['session'])

    def test_old_session_requests_never_touch_a_newer_stream(self):
        board = FakeBoard(self.master)
        status, first = self.start()
        self.assertEqual((status, first['formats']), (200, ['rgb565le', 'jpeg']))
        s1 = first['session']
        self.assertEqual(self.request('/stream/frame', jpeg(), s1, 'image/jpeg')[0], 200)
        # A new file: stop(S1), then a new start, as the controller orders them.
        self.assertEqual(self.request('/stream/stop', session=s1)[0], 200)
        self.assertFalse(board.on)
        s2 = self.start()[1]['session']
        self.assertNotEqual(s1, s2)
        # S1's late frame, keepalive and stop: refused, and the board keeps S2's stream.
        for path, body, kind in (('/stream/frame', jpeg(), 'image/jpeg'), ('/stream/frame', picture(0x07E0), None),
                                 ('/stream/keepalive', b'', None), ('/stream/stop', b'', None)):
            status, r = self.request(path, body, s1, kind)
            self.assertEqual((status, r['busy_by']), (409, self.APP), path)
        self.assertTrue(self.device.streaming and board.on and self.device.stream_session == s2)
        self.assertEqual(self.request('/stream/keepalive', session=s2), (200, {'streaming': True, 'message': self.device.message}))

    def test_streaming_test_window_takes_over_and_video_comes_back(self):
        board = FakeBoard(self.master)
        s1 = self.start()[1]['session']
        self.assertEqual(self.start(None)[0], 200)                 # the window: no app, no session
        status, r = self.request('/stream/keepalive', session=s1)  # the paused video's next keepalive
        self.assertEqual((status, r['busy_by'], r['streaming']), (409, 'AI Face', False))
        status, r = self.request('/stream/stop', session=s1)       # a late stop cannot end the window
        self.assertEqual(status, 409)
        self.assertTrue(self.device.streaming and self.device.stream_app == 'AI Face' and board.on)
        status, r = self.start()                                   # the user presses Play meanwhile
        self.assertEqual((status, r['busy_by']), (409, 'AI Face'))
        self.assertEqual(self.request('/stream/stop')[0], 200)     # the window stops (no session)
        status, r = self.start()                                   # a new session when the user starts
        self.assertEqual(status, 200)
        self.assertNotEqual(r['session'], s1)
        self.assertEqual(self.request('/stream/stop')[0], 409)     # the window's stop leaves the video alone
        self.assertTrue(self.device.streaming)

    def test_swipe_ends_the_session_and_stop_lets_another_app_start(self):
        board = FakeBoard(self.master)
        s1 = self.start()[1]['session']
        self.device.stream_left()                                  # the board left the stream screen
        status, r = self.request('/stream/frame', jpeg(), s1, 'image/jpeg')
        self.assertEqual((status, r['streaming']), (200, False))
        s2 = self.start()[1]['session']
        self.assertEqual(self.request('/stream/stop', session=s2)[0], 200)
        status, r = self.start('Cats in Menubar')                  # Stop: another stream may start
        self.assertEqual((status, r['app']), (200, 'Cats in Menubar'))
        status, r = self.start()                                   # and the video now gets busy_by
        self.assertEqual((status, r['busy_by']), (409, 'Cats in Menubar'))
        self.assertTrue(board.on)

    def test_pause_longer_than_the_lease_is_held_by_keepalives(self):
        board = FakeBoard(self.master)
        s = self.start()[1]['session']
        self.assertEqual(self.request('/stream/frame', jpeg(), s, 'image/jpeg')[0], 200)
        now = time.monotonic()
        for k in range(1, 9):   # 12 s of pause, a keepalive each 1.5 s, lease 5 s
            with patch('aiface.board.time.monotonic', return_value=now + 1.5 * k):
                self.assertEqual(self.request('/stream/keepalive', session=s)[1]['streaming'], True)
                self.device.stream_tick()
        self.assertTrue(self.device.streaming and board.on)
        self.assertEqual(board.jpegs, [jpeg()])   # nothing new drawn: the board keeps the last frame
        with patch('aiface.board.time.monotonic', return_value=now + 1.5 * 8 + 5.1):
            self.device.stream_tick()             # without keepalives the lease ends it
        self.assertFalse(self.device.streaming)


class Trickle(io.RawIOBase):
    """A pipe that gives a few bytes at a time, as ffmpeg's output arrives."""

    def __init__(self, data, size):
        self.data, self.size = data, size

    def read1(self, n=-1):
        piece, self.data = self.data[:min(n, self.size)], self.data[min(n, self.size):]
        return piece


def fake_jpeg(k):
    return b'\xff\xd8' + bytes((0xFF, 0xE0, 0, 4, k, k)) + b'\x12\xff\x00\x34' * (k + 1) + b'\xff\xd9'


def ffmpeg_mjpeg(seconds=1):
    """The pipeline of the docs, with an RGB test picture as input (the case that needs yuvj420p)."""
    cmd = ['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=426x240:rate=30', '-t', str(seconds),
           '-vf', 'fps=30,scale=240:240:force_original_aspect_ratio=increase,crop=240:240',
           '-pix_fmt', 'yuvj420p', '-c:v', 'mjpeg', '-q:v', '5', '-f', 'image2pipe', '-']
    return subprocess.run(cmd, capture_output=True, timeout=120)


class MJPEGTests(unittest.TestCase):
    def test_pictures_are_cut_at_soi_and_eoi(self):
        pictures = [fake_jpeg(k) for k in range(6)]
        data = b'junk' + pictures[0] + pictures[1] + b'\x00\xff' + b''.join(pictures[2:])
        for size in (1, 2, 3, 7, 65536):   # SOI and EOI split across reads, too
            with self.subTest(size=size):
                self.assertEqual(list(stream_example.jpegs(Trickle(data, size))), pictures)
        self.assertEqual(list(stream_example.jpegs(Trickle(pictures[0][:-1], 5))), [])   # cut off: not sent

    def test_too_long_pictures_are_dropped_while_reading(self):
        pictures = [fake_jpeg(k) for k in range(3)]
        big = stream_example.SOI + b'\x00' * 200 + stream_example.EOI
        no_eoi = stream_example.SOI + b'\x00' * 500        # broken: its EOI never comes
        data = pictures[0] + big + pictures[1] + no_eoi + pictures[2]
        for size in (1, 7, 65536):
            with self.subTest(size=size):
                skipped = []
                got = list(stream_example.jpegs(Trickle(data, size), 100, lambda: skipped.append(1)))
                self.assertEqual(got, pictures)   # the broken one does not swallow the next picture
                self.assertTrue(skipped)

    def test_lease_is_renewed_while_nothing_new_goes(self):
        calls = []

        class Face:
            def jpeg(self, data):
                calls.append('jpeg')
                return True

            def keepalive(self):
                calls.append('keepalive')
                return len(calls) < 3

        box, done = [b'one'], threading.Event()
        stream_example.play(Face(), box, done, Face().jpeg)   # input never ends: keepalive goes on
        self.assertEqual(calls, ['jpeg', 'keepalive', 'keepalive'])

    def test_the_last_picture_goes_once_when_the_input_ends(self):
        sent = []

        class Face:
            def jpeg(self, data):
                sent.append(data)
                return True

            def keepalive(self):
                return True

        box, done = [b'newest'], threading.Event()
        done.set()   # input over: the newest picture still goes, once
        stream_example.play(Face(), box, done, Face().jpeg)
        self.assertEqual(sent, [b'newest'])

    @unittest.skipUnless(shutil.which('ffmpeg'), 'needs ffmpeg')
    def test_documented_ffmpeg_command_gives_pictures_the_board_draws(self):
        run = ffmpeg_mjpeg()
        self.assertEqual(run.returncode, 0, run.stderr[-2000:])
        pictures = list(stream_example.jpegs(io.BufferedReader(io.BytesIO(run.stdout))))
        self.assertEqual(len(pictures), 30)
        self.assertEqual(b''.join(pictures), run.stdout)
        for p in pictures:
            self.assertLessEqual(len(p), stream.JPEG_MAX)
            stream.jpeg_info(p)

    def test_docs_show_the_mjpeg_client(self):
        for path in ('docs/STREAMING_API.md', 'tools/stream_example.py'):
            text = (ROOT / path).read_text()
            with self.subTest(path):
                self.assertIn('--mjpeg', text)
                self.assertIn('yt-dlp -g', text)
                self.assertIn('-pix_fmt yuvj420p -c:v mjpeg', text)


class Stdin:
    def __init__(self, data):
        self.buffer = io.BufferedReader(io.BytesIO(data))


class MJPEGClientTests(unittest.TestCase):
    """tools/stream_example.py --mjpeg through the server's streaming code to a fake board."""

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

    def run_client(self, data):
        device = self.device

        def call(client, method, path, body=None, content_type='application/octet-stream'):
            headers = {'Content-Length': str(len(body or b'')), 'Content-Type': content_type}
            if client.session:
                headers['X-Stream-Session'] = client.session
            if path == '/stream/info':
                return device.stream_info()
            status, reply = server.stream_request(device, path, headers, io.BytesIO(body or b'').read)
            if status == 400:
                raise stream_example.Refused(reply)
            if status != 200:
                raise RuntimeError(reply.get('message'))
            return reply

        with patch.object(stream_example.AIFaceStream, '_call', call), \
                patch.object(sys, 'argv', ['stream_example.py', '--mjpeg']), patch.object(sys, 'stdin', Stdin(data)):
            stream_example.main()

    @unittest.skipUnless(shutil.which('ffmpeg'), 'needs ffmpeg')
    def test_video_reaches_the_board_newest_first(self):
        board = FakeBoard(self.master)
        run = ffmpeg_mjpeg()
        pictures = list(stream_example.jpegs(io.BufferedReader(io.BytesIO(run.stdout))))
        self.run_client(run.stdout)
        self.assertTrue(board.jpegs)
        self.assertEqual(board.jpegs[-1], pictures[-1])   # the last picture always goes
        order = [pictures.index(j) for j in board.jpegs]
        self.assertEqual(order, sorted(set(order)))       # newer ones only, never one twice
        self.assertFalse(self.device.streaming)           # stopped at the end of the input

    def test_board_without_jpeg_is_explained(self):
        FakeBoard(self.master, jpeg=False)
        with self.assertRaises(SystemExit) as ctx:
            self.run_client(stream_example.SOI + stream_example.EOI)
        self.assertIn('--raw', str(ctx.exception))
        self.assertFalse(self.device.streaming)

    def test_too_big_pictures_are_skipped(self):
        board = FakeBoard(self.master)
        big = stream_example.SOI + b'\x00' * (stream.JPEG_MAX + 10) + stream_example.EOI
        with patch('sys.stderr', io.StringIO()) as err:
            self.run_client(big)
        self.assertIn('-q:v', err.getvalue())
        self.assertEqual(board.jpegs, [])
        self.assertFalse(self.device.streaming)

    @unittest.skipUnless(shutil.which('ffmpeg'), 'needs ffmpeg')
    def test_a_picture_the_board_cannot_draw_is_skipped(self):
        board = FakeBoard(self.master)
        good = list(stream_example.jpegs(io.BufferedReader(io.BytesIO(ffmpeg_mjpeg().stdout))))[-1]
        bad = stream_example.SOI + b'\xff\xc2' + good[4:]   # read as progressive: the server refuses it
        with self.assertRaises(ValueError):
            stream.jpeg_info(bad)
        sent = []
        real = stream_example.AIFaceStream.jpeg

        def jpeg(client, data):
            sent.append(data)
            return real(client, data)

        with patch.object(stream_example.AIFaceStream, 'jpeg', jpeg), patch('sys.stderr', io.StringIO()) as err, \
                patch.object(stream_example, 'latest_jpeg_from_stdin', self.feed([bad, good], sent)):
            self.run_client(b'')
        self.assertEqual(sent, [bad, good])          # the bad one did not end the video
        self.assertEqual(board.jpegs, [good])
        self.assertIn('cannot draw', err.getvalue())
        self.assertFalse(self.device.streaming)

    @staticmethod
    def feed(pictures, sent):
        """A stdin reader that hands over the pictures one at a time, the next once the last
        one went."""
        def read(box, done):
            for k, picture in enumerate(pictures, 1):
                box[0] = picture
                while len(sent) < k:
                    time.sleep(0.002)
            done.set()
        return read

if __name__ == '__main__':
    unittest.main()
