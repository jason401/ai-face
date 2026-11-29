#!/bin/zsh
# Test JPEGs for streaming v3 stage 2 (docs/STREAMING_V3.md): 30 frames of a 240×240
# mandelbrot zoom and of noise, encoded by ffmpeg (mjpeg baseline, 4:2:0 q 4/6/8, 4:4:4 q 6)
# and by ImageIO (quality 0.4–0.7, the app's encoder). ffmpeg's "4:4:4" samples every
# component 1×2 (8×16 MCU), which esp_new_jpeg refuses, so a true 1×1 4:4:4 set (and 4:2:0
# at the same quality for comparison) comes from Pillow if it is installed. The pictures are not committed:
# they go to $1 (default /tmp/aiface-stream-jpegs). Prints size and JPEG kind per set.
#   zsh tools/stream_bench/make_jpegs.sh [out dir]
set -euo pipefail
HERE=${0:A:h}
OUT=${1:-/tmp/aiface-stream-jpegs}
N=30
# Only a new or empty folder, or one this script made (marked by .aiface-stream-jpegs), is
# used, and then only its own sets are replaced: a wrong argument deletes nothing else.
MARK=.aiface-stream-jpegs
if [[ -e $OUT && ! -f $OUT/$MARK ]] && [[ ! -d $OUT || -n "$(ls -A "$OUT")" ]]; then
  echo "$OUT exists and was not made by this script: give a new or empty folder" >&2
  exit 1
fi
mkdir -p "$OUT"
touch "$OUT/$MARK"
for old in "$OUT"/src "$OUT"/mandelbrot-*(N/) "$OUT"/noise-*(N/); do
  [[ -d $old ]] && rm -r -- "$old"
done
mkdir -p "$OUT/src"

typeset -A SOURCES
SOURCES[mandelbrot]="mandelbrot=s=240x240:rate=30"
SOURCES[noise]="nullsrc=s=240x240:rate=30,geq=random(1)*255:128:128"

for name in mandelbrot noise; do
  mkdir -p "$OUT/src/$name"
  # mandelbrot starts on a flat black screen: skip the first 3 s so frames have detail
  ffmpeg -v error -f lavfi -i "$SOURCES[$name]" -ss 3 -frames:v $N "$OUT/src/$name/%03d.png"
  for q in 4 6 8; do
    mkdir -p "$OUT/$name-420-q$q"
    ffmpeg -v error -i "$OUT/src/$name/%03d.png" -c:v mjpeg -q:v $q -pix_fmt yuvj420p \
      "$OUT/$name-420-q$q/%03d.jpg"
  done
  mkdir -p "$OUT/$name-444-q6"
  ffmpeg -v error -i "$OUT/src/$name/%03d.png" -c:v mjpeg -q:v 6 -pix_fmt yuvj444p \
    "$OUT/$name-444-q6/%03d.jpg"
  for q in 0.4 0.5 0.6 0.7; do
    swift "$HERE/imageio_jpeg.swift" $q "$OUT/$name-imageio-$q" "$OUT/src/$name"/*.png
  done
  if python3 -c 'import PIL' 2>/dev/null; then
    python3 - "$OUT/src/$name" "$OUT/$name" <<'PY'
import sys
from pathlib import Path
from PIL import Image
src, out = Path(sys.argv[1]), sys.argv[2]
for sub, label in ((0, '444'), (2, '420')):
    dest = Path(f'{out}-pil-{label}-q75')
    dest.mkdir(parents=True, exist_ok=True)
    for png in sorted(src.glob('*.png')):
        Image.open(png).convert('RGB').save(dest / (png.stem + '.jpg'), quality=75, subsampling=sub)
PY
  else
    echo "Pillow not installed: no 1x1 4:4:4 set" >&2
  fi
done
python3 "$HERE/jpeg_info.py" "$OUT"/*-*/
