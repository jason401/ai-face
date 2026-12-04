"""Where facefit keeps what it downloads and builds: outside the repository, on this Mac only."""
import os
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
TEMPLATE = REPO / 'app/macos/Resources/Sol.vrm'
WORK = Path(os.environ.get('FACEFIT_HOME', Path.home() / 'Library/Caches/AI Face/facefit'))
MODELS = WORK / 'models'
LANDMARKER = MODELS / 'face_landmarker.task'
SEGMENTER = MODELS / 'selfie_multiclass.tflite'
CANONICAL = MODELS / 'canonical_face_model.obj'
RENDER = WORK / 'bin/FacefitRender.app/Contents/MacOS/facefit_render'
CALIBRATION = HERE / 'calibration.json'     # made by `facefit.py calibrate`, kept in the repository
CHARACTERS = Path(os.environ.get('AIFACE_CHARACTERS_DIR', Path.home() / 'Library/Application Support/AI Face/Characters'))
