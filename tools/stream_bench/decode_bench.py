#!/usr/bin/env python3
"""On-board JPEG decode and LCD write benchmark for streaming v3, stage 2 (docs/STREAMING_V3.md).

Talks to tools/stream_bench/DecodeBench (not the AI Face firmware). For each set of test
JPEGs (tools/stream_bench/make_jpegs.sh) it sends every frame over USB and has the board
decode it REPS times per variant (full picture / 16-row blocks, PSRAM / internal RAM,
BE / LE, decode + LCD write). The first frame of each set is also read back and compared
with ffmpeg's decode of the same file (PSNR), its LCD write is timed, and for a few sets the
board decodes while the Mac sends 2 MB without pause.

    zsh tools/stream_bench/make_jpegs.sh                 # test JPEGs in /tmp/aiface-stream-jpegs
    python3 tools/stream_bench/decode_bench.py --app     # release the app's port, upload the
                                                         # bench, measure, put AI Face back
    python3 tools/stream_bench/decode_bench.py           # bench already on the board

Results: a table on stdout and all samples in /tmp/aiface-decode-bench.json (--out). Exits
with 1 when a check fails (see failures()): then the numbers are not a measurement.
Python standard library (and ffmpeg for the PSNR check) only.
"""
import argparse
import json
import math
import os
import re
import subprocess
import sys
import time
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import usb_bench as ub   # noqa: E402  app control, arduino-cli, serial port, restore

SKETCH = HERE / 'DecodeBench'
BUILD = Path('/tmp/aiface-decode-bench-build')   # never the app's own build folder
JPEGS = Path('/tmp/aiface-stream-jpegs')
RESULTS = Path('/tmp/aiface-decode-bench.json')
RX_SETS = ('mandelbrot-420-q6', 'noise-420-q8', 'mandelbrot-imageio-0.5')
RX_BYTES = 2 << 20
MIN_PSNR = 35   # dB vs ffmpeg's decode, 4:2:0 sets (stage 2 measured 39.5–44.1)
say = ub.say


def upload_bench(port):
    base, fqbn = ub.cli_base()
    BUILD.mkdir(parents=True, exist_ok=True)
    say('compile DecodeBench…')
    subprocess.run(base + ['compile', '--fqbn', fqbn, '--build-path', str(BUILD), str(SKETCH)],
                   check=True, capture_output=True, text=True)
    say(f'upload DecodeBench to {port}…')
    done = subprocess.run(base + ['upload', '-p', port, '--fqbn', fqbn, '--input-dir', str(BUILD), str(SKETCH)],
                          capture_output=True, text=True)
    if done.returncode:
        raise SystemExit('upload failed:\n' + done.stdout[-2000:] + done.stderr[-2000:])


# --- talking to DecodeBench ---------------------------------------------------------

def read_block(fd, timeout=60):
    """Lines up to END: ({variant: [µs, …]}, {key: value} of the C/RESULT line)."""
    samples, checks = {}, {}
    while True:
        line = ub.readline(fd, timeout)
        if line == 'END':
            return samples, checks
        if line.startswith('ERR'):
            raise RuntimeError(line)
        parts = line.split()
        if parts[0] == 'S':
            samples[parts[1]] = [int(v) for v in parts[2:]]
        elif parts[0] in ('C', 'RESULT'):
            checks.update(p.split('=', 1) for p in parts[1:])


def send_jpeg(fd, data):
    """None when the board took it, else its ERR JPEG line (e.g. a format it cannot decode).
    Other lines (the decoder's ESP_LOG messages also come out on USB) are skipped."""
    ub.command(fd, f'JPEG {len(data)} {zlib.adler32(data):08x}', 'GO', timeout=10)
    ub.write_all(fd, data)
    while True:
        line = ub.readline(fd, 10)
        if line.startswith('OK JPEG'):
            return None
        if line.startswith('ERR JPEG'):
            return line
        if line.startswith('ERR'):
            raise RuntimeError(f'JPEG: {line}')
        say(f'  board log: {line}')


def read_exact(fd, n, timeout=20):
    import select
    buf, end = bytearray(), time.monotonic() + timeout
    while len(buf) < n:
        if time.monotonic() > end:
            raise TimeoutError(f'got {len(buf)}/{n} bytes')
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                buf += os.read(fd, n - len(buf))
            except BlockingIOError:
                pass
    return bytes(buf)


def dump(fd):
    ub.command(fd, 'DUMP', 'DATA', timeout=10)
    return read_exact(fd, 240 * 240 * 2)


# --- picture check ------------------------------------------------------------------

def rgb24(path):
    return subprocess.run(['ffmpeg', '-v', 'error', '-i', str(path), '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'],
                          check=True, capture_output=True).stdout


def psnr_rgb565be(board, ref):
    """PSNR in dB of the board's RGB565 big-endian picture against an RGB24 reference that is
    cut to RGB565 the same way (so RGB565 rounding alone does not count)."""
    se, n = 0, 0
    for i in range(240 * 240):
        p = (board[2 * i] << 8) | board[2 * i + 1]
        r, g, b = ref[3 * i] >> 3, ref[3 * i + 1] >> 2, ref[3 * i + 2] >> 3
        se += ((p >> 11) - r) ** 2 * 64 + (((p >> 5) & 63) - g) ** 2 * 16 + ((p & 31) - b) ** 2 * 64
        n += 3
    mse = se / n
    return math.inf if mse == 0 else 10 * math.log10(255 ** 2 / mse)


# --- statistics ---------------------------------------------------------------------

def pct(values, p):
    s = sorted(values)
    return s[max(0, math.ceil(p / 100 * len(s)) - 1)]


def summary(values):
    return {'n': len(values), 'p50': pct(values, 50), 'p99': pct(values, 99), 'max': max(values)}


def ms(us):
    return f'{us / 1000:5.2f}'


# --- runs ---------------------------------------------------------------------------

def run_dec(fd, path, reps):
    """One frame: send it, DEC → ({variant: samples}, checks, None), or (None, None, the
    board's ERR JPEG line) if it refused the file."""
    refused = send_jpeg(fd, path.read_bytes())
    if refused:
        return None, None, refused
    os.write(fd, f'DEC {reps}\n'.encode())
    return read_block(fd) + (None,)


def run(port, sets, reps, frames, rx):
    results = {'sets': {}, 'lcd': {}, 'rx': {}}
    fd = ub.open_port(port)
    try:
        pong = ub.command(fd, 'PING', 'PONG', timeout=10)
        say(pong)
        results['pong'] = pong
        for folder in sets:
            files = sorted(folder.glob('*.jpg'))[:frames]
            agg, first_checks, bad = {}, None, []
            refused = None
            for i, f in enumerate(files):
                samples, checks, refused = run_dec(fd, f, reps)
                if refused:
                    break
                for k, v in samples.items():
                    agg.setdefault(k, []).extend(v)
                if checks.get('errors') != '0' or checks.get('block_same') != '1' or checks.get('ps_same') != '1':
                    bad.append((f.name, checks))
                if i == 0:
                    first_checks, first_samples = checks, samples
                    board = dump(fd)
                    psnr_mac = psnr_rgb565be(board, rgb24(f))
                    src = JPEGS / 'src' / folder.name.split('-')[0] / (f.stem + '.png')
                    psnr_src = psnr_rgb565be(board, rgb24(src)) if src.exists() else None
                    os.write(fd, f'LCD {reps}\n'.encode())
                    lcd, _ = read_block(fd)
                    for k, v in lcd.items():
                        results['lcd'].setdefault(k, []).extend(v)
                    if folder.name in rx:
                        os.write(fd, f'RXDEC {RX_BYTES}\n'.encode())
                        if ub.readline(fd, 10) != 'GO':
                            raise RuntimeError('RXDEC: no GO')
                        data = ub.pattern(RX_BYTES)
                        ub.write_all(fd, data)
                        rxs, rxc = read_block(fd)
                        rxc['ok'] = int(rxc['bytes']) == RX_BYTES and int(rxc['adler'], 16) == zlib.adler32(data)
                        results['rx'][folder.name] = {'samples': rxs, 'result': rxc}
            sizes = [f.stat().st_size for f in files]
            if refused:
                results['sets'][folder.name] = {'frames': len(files), 'kb_median': sorted(sizes)[len(sizes) // 2] / 1024,
                                                'refused': refused}
                say(f'{folder.name:24} refused by the board: {refused}')
                continue
            results['sets'][folder.name] = {
                'frames': len(files), 'kb_median': sorted(sizes)[len(sizes) // 2] / 1024,
                'samples': agg, 'samples_first_frame': first_samples, 'checks_first': first_checks, 'bad_frames': bad,
                'psnr_vs_ffmpeg_decode': psnr_mac, 'psnr_vs_source': psnr_src}
            row = {k: summary(v) for k, v in agg.items()}
            say(f'{folder.name:24} {results["sets"][folder.name]["kb_median"]:5.1f} KB  '
                + '  '.join(f'{k} {ms(s["p50"])}/{ms(s["p99"])}' for k, s in row.items())
                + f'  psnr(ffmpeg dec)={psnr_mac:.1f} dB  bad={len(bad)}')
    finally:
        os.close(fd)
    return results


def report(results):
    say('\nDecode, ms p50 / p99 (max) over all frames × reps:')
    for name, s in results['sets'].items():
        if s.get('refused'):
            say(f'  {name:24} {s["kb_median"]:5.1f} KB  refused: {s["refused"]}')
            continue
        say(f'  {name:24} {s["kb_median"]:5.1f} KB  psnr {s["psnr_vs_ffmpeg_decode"]:.1f} dB vs ffmpeg decode, '
            f'{s["psnr_vs_source"] or 0:.1f} dB vs source, bad frames {len(s["bad_frames"])}')
        for k, v in s['samples'].items():
            m = summary(v)
            say(f'      {k:4} {ms(m["p50"])} / {ms(m["p99"])} ({ms(m["max"])})  n={m["n"]}')
        say(f'      checks: {s["checks_first"]}')
    say('LCD write 240×240, ms p50 / p99 (max):')
    for k, v in results['lcd'].items():
        m = summary(v)
        say(f'  {k:4} {ms(m["p50"])} / {ms(m["p99"])} ({ms(m["max"])})  n={m["n"]}')
    say('Decode of the first frame while USB receives (only runs during which bytes came),'
        ' ms p50 / p99, vs the same frame idle:')
    for name, r in results['rx'].items():
        say(f'  {name}: {r["result"]}')
        for k, v in r['samples'].items():
            m, idle = summary(v), summary(results['sets'][name]['samples_first_frame'][k])
            say(f'      {k:4} {ms(m["p50"])} / {ms(m["p99"])}  idle {ms(idle["p50"])} / {ms(idle["p99"])}  n={m["n"]}')


def expect_refused(name):
    """ffmpeg's "4:4:4" (every component 1×2) is the one format the board must refuse."""
    return re.fullmatch(r'[a-z]+-444-q\d+', name) is not None


def failures(results, frames, reps):
    """Why this run is not a measurement (empty list = all checks passed): a set refused that
    should decode (or the other way round), fewer frames or samples than asked, a decode error
    or block/PSRAM output different from the whole-picture output, a 4:2:0 picture far from
    ffmpeg's decode, no LCD samples, or USB bytes lost or changed during RXDEC."""
    bad = []
    for name, s in results['sets'].items():
        if expect_refused(name):
            if not s.get('refused'):
                bad.append(f'{name}: decoded, expected the board to refuse it')
            continue
        if s.get('refused'):
            bad.append(f'{name}: refused: {s["refused"]}')
            continue
        if s['frames'] != frames:
            bad.append(f'{name}: {s["frames"]} frames, asked for {frames}')
        for k, v in s['samples'].items():
            if len(v) != s['frames'] * reps:
                bad.append(f'{name}: {k} has {len(v)} samples, expected {s["frames"] * reps}')
        if s['bad_frames']:
            bad.append(f'{name}: {len(s["bad_frames"])} frames failed the output checks, first {s["bad_frames"][0]}')
        if '-444-' not in name and s['psnr_vs_ffmpeg_decode'] < MIN_PSNR:
            bad.append(f'{name}: {s["psnr_vs_ffmpeg_decode"]:.1f} dB vs ffmpeg decode (< {MIN_PSNR} dB)')
    if not results['lcd'] or not all(results['lcd'].values()):
        bad.append('LCD write: no samples')
    for name in RX_SETS:
        s = results['sets'].get(name)
        if s is None or s.get('refused'):
            continue
        r = results['rx'].get(name)
        if r is None:
            bad.append(f'RXDEC {name}: not run')
        elif not r['result']['ok'] or r['result'].get('errors') != '0' or not all(r['samples'].values()):
            bad.append(f'RXDEC {name}: {r["result"]}')
    return bad


def main():
    global JPEGS, RESULTS
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--port', help="default: the app's port (--app), else the only /dev/cu.usbmodem*")
    ap.add_argument('--jpegs', type=Path, default=JPEGS, help='output folder of make_jpegs.sh')
    ap.add_argument('--sets', nargs='*', help='set names (default: all in --jpegs)')
    ap.add_argument('--reps', type=int, default=10, help='decodes per frame and variant')
    ap.add_argument('--frames', type=int, default=30)
    ap.add_argument('--out', type=Path, default=RESULTS, help='JSON file for all samples')
    ap.add_argument('--app', action='store_true',
                    help='release the AI Face app port, upload the bench first and restore AI Face after')
    args = ap.parse_args()
    JPEGS, RESULTS = args.jpegs, args.out
    sets = [JPEGS / s for s in args.sets] if args.sets else sorted(p for p in JPEGS.glob('*-*') if p.is_dir())
    if not sets or not all(any(s.glob('*.jpg')) for s in sets):
        raise SystemExit(f'no test JPEGs in {JPEGS}: run tools/stream_bench/make_jpegs.sh first')
    rx = set(RX_SETS)
    if not args.app:
        results = run(ub.pick_port(args.port, None), sets, args.reps, args.frames, rx)
    else:
        status = ub.app_status()   # before disconnect: the board the app is really using
        if not status.get('connected') and not args.port:
            raise SystemExit('the app is not connected to a board: plug it in, or give --port')
        port = ub.pick_port(args.port, status.get('port') if status.get('connected') else None)
        results, flashed = None, False
        try:
            say(f'app disconnect: {ub.app_call("disconnect")}')
            time.sleep(1)
            if not os.path.exists(port):
                raise SystemExit(f'{port} is gone: plug the board in')
            flashed = True   # from here the board may not run AI Face any more
            upload_bench(port)
            port = ub.wait_port(port, False)
            results = run(port, sets, args.reps, args.frames, rx)
            RESULTS.write_text(json.dumps(results))
        finally:
            ub.restore(port, flashed)
    results['failures'] = failures(results, args.frames, args.reps)
    RESULTS.write_text(json.dumps(results))
    report(results)
    say(f'\nall samples: {RESULTS}')
    if results['failures']:
        say('\nNOT a valid measurement:\n  ' + '\n  '.join(results['failures']))
        sys.exit(1)


if __name__ == '__main__':
    main()
