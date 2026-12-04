"""A character from a photo, on this Mac: the photo is measured (MediaPipe), its differences from
the average face are moved onto the template's sliders (scaled by `gain`, the caricature), its
colors onto the template's textures, and the result written as a VRM, by default the app's
"My character" (Characters/Mine.vrm). Nothing leaves the Mac; no 3D face is rebuilt from the photo.

  facefit.py fit <photo> [--gain 2.5] [--name Mine] [--no-install] [--out DIR] [--gains 1,2,3]
  facefit.py calibrate          (after the template or the sliders change)
  facefit.py reference          (the average face from real portraits; see reference.py)
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageOps

import calibrate
import color
import identity
import measure
import paths
from glb import GLB

# How much each feature varies between people as a fraction of its value (eye_tilt: degrees),
# only for a feature reference.json has no numbers for. Rough guesses.
SPREAD = {'eye_w': 0.07, 'eye_open': 0.15, 'eye_gap': 0.07, 'eye_y': 0.04, 'eye_tilt': 3.0, 'brow_y': 0.15,
          'nose_w': 0.08, 'nose_y': 0.05, 'mouth_w': 0.07, 'mouth_y': 0.06, 'face_ratio': 0.05,
          'jaw_w': 0.05, 'chin_h': 0.12}
ABSOLUTE = {'eye_tilt'}


def load(path, longest=1600):
    im = ImageOps.exif_transpose(Image.open(path)).convert('RGB')
    exif = Image.open(path).getexif()
    f35 = exif.get_ifd(0x8769).get(0xA405) if exif else None   # FocalLengthIn35mmFilm
    s = longest / max(im.size)
    if s < 1:
        im = im.resize((round(im.width * s), round(im.height * s)), Image.LANCZOS)
    return np.array(im), f35


def find(img):
    """measure() on the photo, and on smaller copies of it if the face detector missed: its
    short-range model wants the face to fill a good part of the picture."""
    m = measure.measure(img)
    for longest in (960, 640):
        if m is not None:
            break
        s = longest / max(img.shape[:2])
        if s >= 1:
            continue
        small = np.array(Image.fromarray(img).resize((round(img.shape[1] * s), round(img.shape[0] * s)), Image.LANCZOS))
        m = measure.measure(small)
        if m is not None:   # back to the full picture's pixels
            m['pixels'] = m['pixels'] / s
    return m


def checks(m, img, f35):
    """What makes the photo a poor measure, and how much each feature can be trusted (0..1)."""
    warn, trust = [], {k: 1.0 for k in measure.FEATURES}
    yaw, pitch, roll = m['pose']
    if m['faces'] > 1:
        warn.append(f"{m['faces']} faces: the largest is used")
    if abs(yaw) > 20 or abs(pitch) > 25:
        raise SystemExit(f'the face is turned too far (yaw {yaw:.0f}°, pitch {pitch:.0f}°): a front photo is needed')
    if abs(yaw) > 10:
        warn.append(f'the face is turned {yaw:.0f}°: widths are less sure')
        for k in ('eye_w', 'eye_gap', 'nose_w', 'mouth_w', 'face_ratio', 'jaw_w'):
            trust[k] *= 0.5
    s = m['scores']
    smile = max(s.get('mouthSmileLeft', 0), s.get('mouthSmileRight', 0))
    if smile > 0.35:
        warn.append(f'smiling ({smile:.2f}): the mouth and eye openings are not read')
        for k in ('mouth_w', 'mouth_y', 'chin_h', 'eye_open'):
            trust[k] = 0.0
    if s.get('jawOpen', 0) > 0.25:
        warn.append('the mouth is open: the mouth and chin are not read')
        for k in ('mouth_y', 'chin_h', 'face_ratio'):
            trust[k] = 0.0
    blink = max(s.get('eyeBlinkLeft', 0), s.get('eyeBlinkRight', 0))
    if blink > 0.45:
        warn.append('the eyes are half shut: their opening is not read')
        trust['eye_open'] = 0.0
    if max(s.get('browInnerUp', 0), s.get('browOuterUpLeft', 0), s.get('browOuterUpRight', 0)) > 0.5:
        warn.append('the brows are raised: their height is not read')
        trust['brow_y'] = 0.0
    h, w = img.shape[:2]
    face_w = np.linalg.norm(m['pixels'][measure.FACE_R, :2] - m['pixels'][measure.FACE_L, :2])
    if face_w < 120:
        warn.append(f'the face is small in the picture ({face_w:.0f} px wide)')
    if f35:   # how far the camera was: a near camera makes the nose big and the face narrow
        dist = f35 * 140 / (face_w / np.hypot(w, h) * 43.27)   # 140 mm face, 43.27 mm full-frame diagonal
        if dist < 600:
            warn.append(f'taken from about {dist / 10:.0f} cm: near-camera distortion, the nose and face width are less sure')
            trust['nose_w'] *= 0.3
            trust['face_ratio'] *= 0.5
            trust['jaw_w'] *= 0.5
    return warn, trust


def population():
    """The average face and the spread per feature: reference.json, else the canonical face."""
    avg = measure.average_features()
    sd = {k: SPREAD[k] * (1 if k in ABSOLUTE else avg[k]) for k in avg}
    src = {k: 'canonical face, guessed spread' for k in avg}
    ref = paths.HERE / 'reference.json'
    if ref.exists():
        r = json.loads(ref.read_text())['all']
        for k in r['mean']:
            avg[k], sd[k], src[k] = r['mean'][k], r['std'][k], f"reference ({r['n'][k]} photos)"
    return avg, sd, src


def solve(photo, cal, gain, trust, template=None):
    """Slider values that move the template's features from its own by `gain` × the photo's
    difference from the average face, taken relative to the feature (so 1 SD of people is the
    same fraction of the template's), weighed in those SDs. J gives the start; the template's own
    vertices (calibrate.Template) the exact answer, since ratios of scaled parts are not linear."""
    from scipy.optimize import least_squares, lsq_linear
    names, feats = cal['sliders'], cal['features']
    J = np.array([[cal['J'][f][n] for n in names] for f in feats])
    base = cal['base']
    avg, sd, _ = population()
    want, wts = [], []
    for f in feats:
        z = (photo[f] - avg[f]) / sd[f]                                   # in people's SDs
        unit = sd[f] if f in ABSOLUTE else base[f] * sd[f] / avg[f]       # one SD on the template
        want.append(gain * z * unit)
        wts.append(trust[f] / unit)
    want, wts = np.array(want), np.array(wts)
    lim = np.array([identity.SLIDERS[n][0] for n in names])
    prior = 0.6 / lim   # a small pull to 0: sliders nothing measures stay at 0
    A = np.vstack([J * wts[:, None], np.diag(prior)])
    b = np.concatenate([want * wts, np.zeros(len(names))])
    x = lsq_linear(A, b, bounds=(-lim, lim)).x
    t = template or calibrate.Template(cal)
    b0 = np.array([base[f] for f in feats])

    def residual(v):
        got = t.features(dict(zip(names, v)))
        return np.concatenate([(np.array([got[f] for f in feats]) - b0 - want) * wts, prior * v])
    x = least_squares(residual, np.clip(x, -lim * 0.999, lim * 0.999), bounds=(-lim, lim), x_scale=lim).x
    return dict(zip(names, x)), dict(zip(feats, want))


def safe(params, glb, floor=0.25):
    """Scales the sliders down until the mesh does not fold anywhere."""
    p = dict(params)
    for _ in range(12):
        if identity.min_det(p, glb) > floor:
            return p
        p = {k: v * 0.85 for k, v in p.items()}
    return p


def preview(photo, m, renders, out, labels):
    """Photo crop | the character's renders (front at 512, and the board's 240 in a circle)."""
    p = m['pixels'][:, :2]
    c = p[:468].mean(0)
    r = 1.25 * max(np.ptp(p[:, 0]), np.ptp(p[:, 1]))
    box = (int(c[0] - r / 2), int(c[1] - r * 0.55), int(c[0] + r / 2), int(c[1] + r * 0.45))
    crop = Image.fromarray(photo).crop(box).resize((384, 384), Image.LANCZOS)
    tiles = [crop] + [Image.open(f).convert('RGB').resize((384, 384), Image.LANCZOS) for f in renders]
    sheet = Image.new('RGB', (384 * len(tiles), 384 + 28), (24, 24, 28))
    d = ImageDraw.Draw(sheet)
    for i, (t, lab_) in enumerate(zip(tiles, ['photo'] + labels)):
        sheet.paste(t, (384 * i, 28))
        d.text((384 * i + 8, 8), lab_, fill=(230, 230, 230))
    sheet.save(out)


def lcd(png, out):
    """The board's view: 240 px, round."""
    im = Image.open(png).convert('RGB').resize((240, 240), Image.LANCZOS)
    mask = Image.new('L', (240, 240), 0)
    ImageDraw.Draw(mask).ellipse([0, 0, 239, 239], fill=255)
    bg = Image.new('RGB', (240, 240), (0, 0, 0))
    bg.paste(im, (0, 0), mask)
    bg.save(out)


def hair_text(h):
    return f"{h['length']} hair, {'bangs' if h['has_bangs'] else 'no bangs'}"


def fit(args):
    if not paths.CALIBRATION.exists():
        raise SystemExit('no calibration.json: run `facefit.py calibrate` first')
    cal = json.loads(paths.CALIBRATION.read_text())
    img, f35 = load(args.photo)
    m = find(img)
    if m is None:
        raise SystemExit('no face found in the photo')
    warn, trust = checks(m, img, f35)
    colors, _ = color.sample(img, m, white_balance=args.white_balance)
    template = GLB(paths.TEMPLATE)
    out = Path(args.out or tempfile.mkdtemp(prefix='facefit-'))
    out.mkdir(parents=True, exist_ok=True)
    gains = [float(g) for g in args.gains.split(',')] if args.gains else [args.gain]
    jobs, results = [], []
    tpl = calibrate.Template(cal, template)
    for g in gains:
        params, want = solve(m['features'], cal, g, trust, tpl)
        params = safe(params, template)
        glb = identity.make(paths.TEMPLATE, params)
        used = color.recolor(glb, color.stylize(colors), strength=args.color)
        vrm = out / f'{args.name}-gain{g:g}.vrm'
        glb.save(vrm)
        results.append((g, params, used, vrm))
        for tag, expr in (('front', {}), ('happy', {'happy': 1})):
            jobs.append({'vrm': str(vrm), 'out': str(out / f'{args.name}-gain{g:g}-{tag}.png'), 'size': 512, 'expr': expr})
    calibrate.render(jobs)
    for g, *_ in results:
        lcd(out / f'{args.name}-gain{g:g}-front.png', out / f'{args.name}-gain{g:g}-lcd.png')
    renders, labels = [], []
    for g, *_ in results:
        renders += [out / f'{args.name}-gain{g:g}-front.png', out / f'{args.name}-gain{g:g}-happy.png']
        labels += [f'gain {g:g}', f'gain {g:g} happy']
    if len(results) == 1:
        renders.append(out / f'{args.name}-gain{gains[0]:g}-lcd.png')
        labels.append('board 240 px')
    preview(img, m, renders, out / f'{args.name}-preview.png', labels)

    g, params, used, vrm = results[0]
    avg, sd, src = population()
    t = tpl
    report = {
        'photo': str(Path(args.photo).resolve()),
        'template': cal['template'],
        'gain': g,
        'pose': [round(v, 1) for v in m['pose']],
        'warnings': warn,
        'sliders': {k: round(float(v), 3) for k, v in params.items()},
        'features': {f: {'photo': round(m['features'][f], 4), 'average': round(avg[f], 4),
                         'z': round((m['features'][f] - avg[f]) / sd[f], 2), 'average_from': src[f],
                         'template': cal['base'][f], 'character': round(t.features(params)[f], 4),
                         'trust': trust[f]} for f in cal['features']},
        'colors_photo': {k: (None if v is None else np.round(v, 3).tolist()) for k, v in colors.items()
                         if k in ('skin', 'hair', 'iris', 'lips', 'brows')},
        'colors_character': used,
        'white_balance': colors['white_balance'],
        'hair_style': colors['hair_style'],
        'glasses': colors['glasses'],
        'not_matched': [x for x in (
            'hair style: the template has one (a bun with bangs); the photo: ' + hair_text(colors['hair_style']),
            'glasses: seen in the photo, the template has none' if colors['glasses'] else None,
            'depth (nose height, cheekbones): one front photo does not tell them') if x],
    }
    (out / f'{args.name}.json').write_text(json.dumps(report, indent=1, ensure_ascii=False) + '\n')
    if not args.no_install:
        paths.CHARACTERS.mkdir(parents=True, exist_ok=True)
        dest = paths.CHARACTERS / f'{args.name}.vrm'
        part = dest.with_suffix('.vrm.part')
        part.write_bytes(vrm.read_bytes())
        os.replace(part, dest)
        (paths.CHARACTERS / f'{args.name}.json').write_text(json.dumps(report, indent=1, ensure_ascii=False) + '\n')
        report['installed'] = str(dest)
    print(json.dumps({'out': str(out), 'preview': str(out / f'{args.name}-preview.png'),
                      'installed': report.get('installed'), 'warnings': warn, 'sliders': report['sliders'],
                      'hair_style': report['hair_style'], 'glasses': report['glasses']}, indent=1, ensure_ascii=False))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)
    f = sub.add_parser('fit')
    f.add_argument('photo')
    f.add_argument('--gain', type=float, default=2.5, help='how much the differences from the average face are exaggerated')
    f.add_argument('--gains', help='several gains side by side, e.g. 1,2,3 (the first is installed)')
    f.add_argument('--color', type=float, default=1.0, help='0 keeps the template colors, 1 takes the photo colors')
    f.add_argument('--white-balance', action='store_true', help="correct the photo's color cast from the eye whites")
    f.add_argument('--name', default='Mine')
    f.add_argument('--out')
    f.add_argument('--no-install', action='store_true')
    sub.add_parser('calibrate')
    sub.add_parser('reference')
    a = ap.parse_args()
    if a.cmd == 'reference':
        import reference
        r = reference.run()
        print(f"reference: {r['used']} of {r['photos']} photos ->", reference.OUT)
    elif a.cmd == 'calibrate':
        c = calibrate.run(paths.WORK)
        print('calibrated:', paths.CALIBRATION, '| check', paths.WORK / 'calibration.png')
    else:
        fit(a)


if __name__ == '__main__':
    os.environ.setdefault('GLOG_minloglevel', '2')
    os.environ.setdefault('TF_CPP_MIN_LOG_LEVEL', '2')
    main()
