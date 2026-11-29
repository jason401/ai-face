#!/usr/bin/env python3
"""Size and kind of the JPEGs in each folder (streaming v3 stage 2, docs/STREAMING_V3.md):
SOF type (baseline = SOF0, which esp_new_jpeg needs), chroma subsampling with the sampling
factors (ffmpeg's 4:4:4 is Y1x2 C1x2, which esp_new_jpeg refuses), restart markers.

    python3 tools/stream_bench/jpeg_info.py /tmp/aiface-stream-jpegs/*-*/

Python standard library only.
"""
import statistics
import struct
import sys
from pathlib import Path

SOF_NAMES = {0xC0: 'baseline', 0xC1: 'extended', 0xC2: 'progressive', 0xC3: 'lossless'}


def info(data):
    """(SOF name, 'WxH', subsampling such as '4:2:0', has DRI) of one JPEG."""
    if data[:2] != b'\xff\xd8':
        raise ValueError('not a JPEG')
    i, sof, size, sampling, dri = 2, None, None, None, False
    while i + 4 <= len(data):
        if data[i] != 0xFF:
            raise ValueError(f'bad marker at {i}')
        marker = data[i + 1]
        if marker == 0xD8 or 0xD0 <= marker <= 0xD7:
            i += 2
            continue
        length = struct.unpack('>H', data[i + 2:i + 4])[0]
        if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
            sof = SOF_NAMES.get(marker, f'SOF{marker - 0xC0}')
            h, w, ncomp = struct.unpack('>HHB', data[i + 5:i + 10])
            size = f'{w}x{h}'
            comps = [data[i + 10 + 3 * k + 1] for k in range(ncomp)]
            hy, vy = comps[0] >> 4, comps[0] & 15
            if ncomp == 1:
                sampling = 'gray'
            else:
                hc, vc = comps[1] >> 4, comps[1] & 15
                sampling = {(1, 1): '4:4:4', (2, 1): '4:2:2', (2, 2): '4:2:0'}.get(
                    (hy // hc, vy // vc), '?') + f' Y{hy}x{vy} C{hc}x{vc}'
        elif marker == 0xDD:
            dri = True
        elif marker == 0xDA:
            break
        i += 2 + length
    return sof, size, sampling, dri


def main(folders):
    for folder in folders:
        files = sorted(Path(folder).glob('*.jpg'))
        if not files:
            continue
        sizes = [f.stat().st_size for f in files]
        kinds = {info(f.read_bytes()) for f in files}
        kind = '; '.join(f'{s} {wh} {sub}{" DRI" if d else ""}' for s, wh, sub, d in sorted(kinds))
        print(f'{Path(folder).name:24} n={len(files):3} KB min/median/max '
              f'{min(sizes) / 1024:5.1f} / {statistics.median(sizes) / 1024:5.1f} / {max(sizes) / 1024:5.1f}  {kind}')


if __name__ == '__main__':
    main(sys.argv[1:])
