"""Streaming v3 stage 5 (docs/STREAMING_V3.md): the app's JPEG/raw encoder (Swift, checked
without a board: every JPEG it would send passes the server's jpeg_info) and the --mjpeg path
of tools/stream_example.py (pictures cut from a pipe, newest one sent)."""
import io
import os
import pty
import shutil
import subprocess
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

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'core'))
sys.path.insert(0, str(ROOT / 'tools'))
from aiface import moods as face_modes  # noqa: E402
from aiface import server, stream  # noqa: E402
from aiface.board import Device  # noqa: E402
import stream_example  # noqa: E402
from test_stream import FakeBoard  # noqa: E402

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
