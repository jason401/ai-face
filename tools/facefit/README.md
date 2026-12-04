# facefit: a 3D face character from a photo, on this Mac

```
tools/facefit/facefit photo.jpg            # → ~/Library/Application Support/AI Face/Characters/Mine.vrm
```

Then pick **Settings → 3D face → My character (from a photo)**. A file made again while it is
picked is loaded again within a second.

The photo is not rebuilt as a 3D mesh (that made the old photo faces look like masks). It is
**measured**, and the measurements move a fixed stylized template (Sol) the way a game's character
creator would: slider values, colors, and what the template cannot do is reported. Everything runs
locally: MediaPipe on the CPU, no network after the one-time setup.

## Steps

1. `setup.sh` (run by `facefit` the first time): a Python 3.12 venv with MediaPipe, the models
   (Face Landmarker, multiclass selfie segmenter, the canonical face; checked by SHA-256) and the
   render tool, in `~/Library/Caches/AI Face/facefit`.
2. **Measure** (`measure.py`): 478 landmarks, ARKit-named blendshape scores, the head turn. The
   landmarks are turned to the front by a rigid fit to the canonical face and read as 13 ratios
   (`FEATURES`: eye width, opening, spacing, height, tilt, brow height, nose width and height, mouth
   width and height, face width/height, jaw width, chin).
3. **Check** (`facefit.checks`): turned faces are refused (> 20°) or trusted less (> 10°); a smile
   drops the mouth and eye opening, an open mouth the mouth and chin, raised brows the brow height;
   EXIF focal length tells a near camera (< 60 cm: nose and face width trusted less).
4. **Compare with people** (`reference.py` → `reference.json`): the average and spread of each
   feature over 476 US Congress portraits (public domain), measured the same way. MediaPipe's
   canonical face is not that average (its nose width is 0.23, real photos give 0.32).
5. **Fit** (`facefit.solve`): each feature's difference from the average, in people's SDs, times
   `gain` (default 2.5, the caricature), becomes the same relative change on the template. Bounded
   least squares on the template's own vertices finds the sliders; then they are scaled down until
   the mesh does not fold anywhere (det J > 0.25).
6. **Colors** (`color.py`): skin, hair, iris, lips and brows from the segmenter's classes and the
   landmarks' regions, moved in CIE Lab onto Sol's textures (their detail kept); hair length, bangs
   and glasses are detected and reported.
7. **Write** the VRM, renders (512 px front and happy, the board's 240 px circle) and a JSON report;
   install it as `Characters/Mine.vrm` unless `--no-install`.

## The template: sliders and calibration

`identity.py` has 14 sliders (smooth spatial deformers on all of Sol's meshes; expression morphs,
normals, eye globes and eye joints follow). `calibrate.py` ties the template to MediaPipe once:
MediaPipe does not follow a stylized face (on Sol's renders the eye_size slider moved the measured
eye width by ~5% of what it does), so each landmark is snapped once to the template vertex under it
on a front render (the eyes' corners and lids come from the lids' rim instead, MediaPipe puts them
inside the iris), and after that the template is measured from those vertices. `calibration.json`
keeps them and J = d feature / d slider. After changing the template or the sliders:

```
tools/facefit/facefit calibrate     # check ~/Library/Caches/AI Face/facefit/calibration.png
```

## Options

- `--gain G`: how much the differences are exaggerated; `--gains 1.5,2.5,4` renders them side by side
  (the first is installed).
- `--color 0..1`: 0 keeps Sol's colors.
- `--white-balance`: correct the color cast from the eye whites (off: on studio portraits it pulled
  every skin toward grey).
- `--name N`, `--out DIR`, `--no-install`.

## What it does not do (yet)

- **Hair style**: there is one hair (a bun with bangs). Length and bangs are only reported.
- **Glasses, beards**: reported, not drawn.
- **Depth** (nose bridge, cheekbones): one front photo does not tell them; the cheek slider stays 0.
- **A smiling photo** gives no mouth width; a neutral, straight, well-lit photo from 1 m or more
  away works best.
- The template is Sol, unlit. Another template (the plan's MakeHuman-based one) needs its own
  sliders and `facefit calibrate`; the rest stays.

## Licenses

MediaPipe and its models are Apache 2.0 (downloaded, not in this repository). The Congress portraits
are public domain and stay in the cache; `reference.json` keeps only their averages.
