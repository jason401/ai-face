#!/bin/zsh
# One-time setup of facefit on this Mac (needs uv and Xcode's command line tools): a Python 3.12
# venv with MediaPipe, the MediaPipe models (checked by SHA-256) and the render tool, all in
# ~/Library/Caches/AI Face/facefit (FACEFIT_HOME). After it, photos never leave the Mac.
set -e
HERE="${0:A:h}"
W="${FACEFIT_HOME:-$HOME/Library/Caches/AI Face/facefit}"
mkdir -p "$W/models" "$W/bin"
[[ -x "$W/.venv/bin/python" ]] || uv venv -q -p 3.12 "$W/.venv"
uv pip install -q -p "$W/.venv/bin/python" mediapipe==1.3.0 numpy scipy pillow
get() {   # url file sha256
  local f="$W/models/$2"
  if [[ ! -f "$f" ]] || [[ "$(shasum -a 256 "$f" | cut -d' ' -f1)" != "$3" ]]; then
    curl -sSLf -o "$f.part" "$1"
    [[ "$(shasum -a 256 "$f.part" | cut -d' ' -f1)" == "$3" ]] || { echo "$2: not the expected file" >&2; rm -f "$f.part"; exit 1; }
    mv "$f.part" "$f"
  fi
}
get https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/latest/face_landmarker.task \
  face_landmarker.task 64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff
get https://storage.googleapis.com/mediapipe-models/image_segmenter/selfie_multiclass_256x256/float32/latest/selfie_multiclass_256x256.tflite \
  selfie_multiclass.tflite c6748b1253a99067ef71f7e26ca71096cd449baefa8f101900ea23016507e0e0
get https://raw.githubusercontent.com/google-ai-edge/mediapipe/master/mediapipe/modules/face_geometry/data/canonical_face_model.obj \
  canonical_face_model.obj 8bac80443397e113f41a8b565ea72c59390bc031d9defab289dba7bc0c54e618
"$HERE/build_render.sh" "$W/bin" >/dev/null
echo "facefit ready in $W"
