#!/usr/bin/env python3
"""Measure end-to-end FPS and board timings through the running AI Face controller.

  python3 tools/stream_bench/stream_fps.py --jpeg --quality 8 14 22
  python3 tools/stream_bench/stream_fps.py --jpeg --scene mandelbrot --pace 60
  python3 tools/stream_bench/stream_fps.py --raw --scene dot
  python3 tools/stream_bench/stream_fps.py --raw --scene sweep --pace max

Files are generated in TMPDIR and removed after the run. Requires ffmpeg for video
generation and paced playback. At 30 or 60 fps, keep the newest input if the board falls
behind. At maximum speed, send every eligible input in order.
"""
import argparse
import math
import random
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from stream_example import AIFaceStream, Busy, DISCOVERY, FRAME_BYTES, SIZE, jpegs  # noqa: E402


FPS = 30
VIDEO_SOURCES = {
    'mandelbrot': f'mandelbrot=s={SIZE}x{SIZE}:rate={FPS}',
    'noise': f'nullsrc=s={SIZE}x{SIZE}:rate={FPS},geq=random(1)*255:128:128',
}
SWEEP = ('dot', 'noise-16', 'noise-48', 'noise-96', 'noise-160', 'noise-240')


def dot_frame(i):
    """The v2 sweep's small rotating dot for the drawing-mode comparison."""
    frame = bytearray(FRAME_BYTES)
    a = i * 2 * math.pi / 120
    cx, cy = int(120 + 104 * math.sin(a)), int(120 - 104 * math.cos(a))
    for y in range(cy - 4, cy + 4):
        start = (y * SIZE + cx - 4) * 2
        frame[start:start + 16] = b'\xff\x07' * 8
    return frame


def make_video(path, scene, count, quality):
    if scene not in VIDEO_SOURCES:
        noise = random.Random(0)
        with path.open('wb') as out:
            for i in range(count):
                if scene == 'dot':
                    out.write(dot_frame(i))
                else:
                    rows = int(scene.split('-')[1])
                    n = rows * SIZE * 2
                    out.write(noise.randbytes(n) + bytes(FRAME_BYTES - n))
        return
    command = ['ffmpeg', '-nostdin', '-loglevel', 'error', '-f', 'lavfi', '-i', VIDEO_SOURCES[scene]]
    if scene == 'mandelbrot':
        command += ['-ss', '3']  # skip the flat beginning, as in the decode bench
    command += ['-frames:v', str(count)]
    if quality is not None:
        command += ['-pix_fmt', 'yuvj420p', '-c:v', 'mjpeg', '-q:v', str(quality), '-f', 'image2pipe']
    else:
        command += ['-pix_fmt', 'rgb565le', '-f', 'rawvideo']
    subprocess.run(command + [str(path)], check=True)


def pictures(pipe, jpeg):
    if jpeg:
        yield from jpegs(pipe)
    else:
        while True:
            frame = pipe.read(FRAME_BYTES)
            if not frame:
                return
            if len(frame) != FRAME_BYTES:
                raise ValueError('Incomplete raw picture')
            yield frame


def measure(face, path, pace, jpeg, count):
    started = face.start()
    try:
        if jpeg and 'jpeg' not in started.get('formats', []):
            raise RuntimeError('The board did not advertise JPEG on /stream/start')
        limit = started.get('jpeg_max_bytes', 0) if jpeg else FRAME_BYTES
        start = time.monotonic()
        if pace == 'max':
            with path.open('rb') as pipe:
                result = send_pictures(face, enumerate(pictures(pipe, jpeg), 1), jpeg, limit)
        else:
            with Playback(path, jpeg, int(pace)) as pipe:
                result = send_pictures(face, pipe, jpeg, limit)
        if result['source'] != count:
            raise RuntimeError(f"Expected {count} source pictures, got {result['source']}")
        try:
            stats = face.stats()  # also waits for the final JPEG to finish drawing
        except RuntimeError:
            if jpeg or 'jpeg' in started.get('formats', []):
                raise
            stats = None  # the raw path also works with controllers/boards that lack diagnostics
        return result, time.monotonic() - start, stats
    finally:
        face.stop()


def send_pictures(face, source, jpeg, limit):
    result = dict(source=0, oversize=0, attempted=0, lost=0, bytes=0, pieces=0, times=[])
    content_type = 'image/jpeg' if jpeg else 'application/octet-stream'
    last_request = time.monotonic()
    for index, frame in source:
        result['source'] = index
        if len(frame) > limit:
            result['oversize'] += 1
            if time.monotonic() - last_request >= 1:
                if not face.keepalive():
                    raise RuntimeError(f'The board left the stream at source picture {index}')
                last_request = time.monotonic()
            continue
        reply = face.send_frame(frame, content_type)
        last_request = time.monotonic()
        if not reply.get('streaming'):
            raise RuntimeError(f'The board left the stream at source picture {index}')
        result['attempted'] += 1
        result['bytes'] += reply['bytes']
        result['pieces'] += reply.get('pieces', 0)
        if reply.get('lost'):
            result['lost'] += 1
        elif reply['bytes']:
            result['times'].append(last_request)
    return result


class Playback:
    """Pace the generated file with ffmpeg -re and keep one pending source picture."""

    def __init__(self, path, jpeg, fps):
        self.path, self.jpeg, self.fps = path, jpeg, fps
        self.changed = threading.Condition()
        self.index, self.frame, self.finished = 0, None, False
        self.error = None

    def __enter__(self):
        args = (['-f', 'mjpeg', '-framerate', str(self.fps)] if self.jpeg else
                ['-f', 'rawvideo', '-pixel_format', 'rgb565le', '-video_size', f'{SIZE}x{SIZE}',
                 '-framerate', str(self.fps)])
        self.ffmpeg = subprocess.Popen(
            # A small nonzero value disables ffmpeg's default initial burst for file input.
            ['ffmpeg', '-nostdin', '-loglevel', 'error', '-re', '-readrate_initial_burst', '0.001',
             *args, '-i', str(self.path),
             '-c:v', 'copy', '-f', 'image2pipe' if self.jpeg else 'rawvideo', '-flush_packets', '1', '-'],
            stdout=subprocess.PIPE)
        self.reader = threading.Thread(target=self.read)
        self.reader.start()
        return self

    def read(self):
        try:
            for frame in pictures(self.ffmpeg.stdout, self.jpeg):
                with self.changed:
                    self.index += 1
                    self.frame = frame
                    self.changed.notify()
            if self.ffmpeg.wait():
                raise RuntimeError('ffmpeg playback failed')
        except Exception as exc:
            self.error = exc
        finally:
            with self.changed:
                self.finished = True
                self.changed.notify()

    def __iter__(self):
        index = 0
        while True:
            with self.changed:
                self.changed.wait_for(lambda: self.index != index or self.finished)
                if self.index == index:
                    if self.error:
                        raise self.error
                    return
                index, frame = self.index, self.frame
            yield index, frame

    def __exit__(self, *_):
        if self.ffmpeg.poll() is None:
            self.ffmpeg.terminate()
        self.reader.join()
        self.ffmpeg.stdout.close()


def report(scene, quality, pace, result, elapsed, stats):
    times = result['times']
    drawn = stats['frames'] if quality is not None else len(times)
    attempts = result['attempted'] + result['oversize']
    print(f"{scene:11} {'raw' if quality is None else f'q{quality}':>3} {pace:>3}"
          f"  {drawn / elapsed:5.2f} fps  {result['bytes'] / max(result['attempted'], 1) / 1000:5.2f} KB/frame"
          f"  {result['bytes'] / elapsed / 1000:6.1f} KB/s"
          f"  drawn={drawn} source={result['source']} time={elapsed:.3f}s"
          f"  superseded={result['source'] - attempts} oversized={result['oversize']} lost={result['lost']}",
          flush=True)
    if stats is not None:
        print(f"  board: frames={stats['frames']} dropped={stats['dropped']} "
              f"rx={stats['rx_us']} dec={stats['dec_us']} lcd={stats['lcd_us']} µs", flush=True)
    else:
        print('  board: diagnostics unavailable', flush=True)
    if quality is None and result['attempted']:
        print(f"  raw: {result['pieces'] / result['attempted']:.2f} commands/frame", flush=True)
    gaps = [1000 * (b - a) for a, b in zip(times, times[1:])]
    if len(gaps) >= 2:
        p99 = statistics.quantiles(gaps, n=100, method='inclusive')[98]
        print(f'  frame ACK gap: p99={p99:.2f} ms max={max(gaps):.2f} ms', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--raw', action='store_true', help='send RGB565 using the API v1 tile path')
    mode.add_argument('--jpeg', action='store_true', help='send JPEG using the API v2 path')
    parser.add_argument('--scene', action='append', choices=(*VIDEO_SOURCES, 'dot', 'sweep'),
                        help='repeat to select multiple scenes (default: mandelbrot and noise)')
    parser.add_argument('--quality', type=int, choices=range(2, 32), nargs='+', default=[8, 14, 22],
                        metavar='Q', help='ffmpeg MJPEG quality levels (default: 8 14 22)')
    parser.add_argument('--pace', choices=('30', '60', 'max', 'both'), default='both',
                        help='play back at 30 or 60 fps, send at max speed, or measure 30 and max (both)')
    parser.add_argument('--frames', type=int, default=180)
    parser.add_argument('--controller', type=Path, default=DISCOVERY, help='path to controller.json')
    args = parser.parse_args()
    if args.frames < 2:
        parser.error('--frames must be at least 2')
    scenes = args.scene or VIDEO_SOURCES
    if args.jpeg and any(scene not in VIDEO_SOURCES for scene in scenes):
        parser.error('dot and sweep are raw-only')
    if 'sweep' in scenes:
        scenes = dict.fromkeys(scene for selected in scenes for scene in (SWEEP if selected == 'sweep' else (selected,)))
    face = AIFaceStream('Streaming FPS benchmark', lease=10, discovery=args.controller)
    try:
        if not face.info()['board']:
            raise RuntimeError('No board connected')
        with tempfile.TemporaryDirectory(prefix='aiface-fps-') as temp:
            for scene in scenes:
                for quality in args.quality if args.jpeg else [None]:
                    path = Path(temp) / f'{scene}-{quality}.{"mjpg" if args.jpeg else "raw"}'
                    make_video(path, scene, args.frames, quality)
                    for pace in ('30', 'max') if args.pace == 'both' else (args.pace,):
                        report(scene, quality, pace, *measure(face, path, pace, args.jpeg, args.frames))
                    path.unlink()
    except (Busy, OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))


if __name__ == '__main__':
    main()
