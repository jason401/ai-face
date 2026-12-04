"""tools/facefit (a character from a photo): the template's sliders keep the mesh unfolded, the
saved calibration still matches the template, a photo of the average face moves no slider, and
a front render of Sol itself goes through the whole fit into a temporary Characters folder.
Runs with facefit's own Python (tools/facefit/setup.sh); skipped where it is not set up."""
import json
import os
import pwd
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import isolate  # noqa: E402,F401  (temporary HOME for the whole test run)

ROOT = Path(__file__).resolve().parents[1]
FACEFIT = ROOT / 'tools/facefit'
# The tests' HOME is a temporary one; facefit's venv and models live in the real user's caches.
WORK = Path(os.environ.get('FACEFIT_HOME', Path(pwd.getpwuid(os.getuid()).pw_dir) / 'Library/Caches/AI Face/facefit'))
PY = WORK / '.venv/bin/python'

CHECKS = r'''
import json, sys
import numpy as np
sys.path.insert(0, sys.argv[1])
import calibrate, color, facefit, identity, measure, paths
from glb import GLB

out = {}
g = GLB(paths.TEMPLATE)
tmp = sys.argv[2]
g.save(tmp + '/same.vrm')
out['roundtrip'] = open(tmp + '/same.vrm', 'rb').read() == open(paths.TEMPLATE, 'rb').read()
out['det'] = {k: min(identity.min_det({k: lim}, g), identity.min_det({k: -lim}, g)) for k, (lim, _) in identity.SLIDERS.items()}
cal = json.loads(paths.CALIBRATION.read_text())
t = calibrate.Template(cal, g)
out['calibration_drift'] = max(abs(v - cal['base'][k]) for k, v in t.features({}).items())
out['calibration_sliders'] = cal['sliders'] == list(identity.SLIDERS)
avg, sd, _ = facefit.population()
p, _ = facefit.solve(avg, cal, 2.5, {k: 1.0 for k in cal['features']})
out['average_sliders'] = max(abs(v) for v in p.values())
# A slider set's features predicted by J match the mesh's own (small steps).
x = {k: 0.2 * lim for k, (lim, _) in identity.SLIDERS.items()}
real = t.features(x)
pred = {f: cal['base'][f] + sum(cal['J'][f][k] * v for k, v in x.items()) for f in cal['features']}
gross = {f: sum(abs(cal['J'][f][k] * v) for k, v in x.items()) for f in cal['features']}
out['linear_error'] = max(abs(real[f] - pred[f]) / gross[f] for f in cal['features'] if gross[f] > 0)
# The exact fit reaches what the linear one only nears: a photo 1.5 SD off in eye spacing.
photo = dict(avg)
photo['eye_gap'] = avg['eye_gap'] + 1.5 * sd['eye_gap']
p, want = facefit.solve(photo, cal, 2.5, {k: 1.0 for k in cal['features']}, t)
got = t.features(p)
out['eye_gap_reached'] = (got['eye_gap'] - cal['base']['eye_gap']) / want['eye_gap']
# Recoloring with strength 0 leaves the skin texture's mean color where it was.
ref = color.lab(color._texture(g, color.SOL['skin'][0]).reshape(-1, 3)).mean(0)
h = GLB(paths.TEMPLATE)
color.recolor(h, {'skin': np.array([50.0, 30.0, 30.0])}, strength=0)
out['recolor0'] = float(np.abs(color.lab(color._texture(h, color.SOL['skin'][0]).reshape(-1, 3)).mean(0) - ref).max())
print(json.dumps(out))
'''


@unittest.skipUnless(PY.exists() and (WORK / 'models/face_landmarker.task').exists(), 'facefit is not set up (tools/facefit/setup.sh)')
class FacefitChecks(unittest.TestCase):
    def env(self, chars):
        e = dict(os.environ, FACEFIT_HOME=str(WORK), AIFACE_CHARACTERS_DIR=str(chars), GLOG_minloglevel='2')
        e.pop('PYTHONDONTWRITEBYTECODE', None)
        return dict(e, PYTHONDONTWRITEBYTECODE='1')

    def test_template_and_calibration(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = subprocess.run([str(PY), '-c', CHECKS, str(FACEFIT), tmp], capture_output=True, text=True,
                               timeout=600, env=self.env(tmp))
            self.assertEqual(r.returncode, 0, r.stderr[-3000:])
            out = json.loads(r.stdout.strip().splitlines()[-1])
        self.assertTrue(out['roundtrip'], 'the template is written back byte for byte')
        for k, d in out['det'].items():
            self.assertGreater(d, 0.24, f'{k} at its limit folds the mesh (det J {d:.3f})')
        self.assertTrue(out['calibration_sliders'], 'calibration.json has the sliders of identity.py: run `facefit calibrate`')
        self.assertLess(out['calibration_drift'], 1e-4, 'the template changed since calibration.json: run `facefit calibrate`')
        self.assertLess(out['average_sliders'], 0.02, 'the average face moves no slider')
        self.assertLess(out['linear_error'], 0.2, 'J predicts small slider mixes')
        self.assertGreater(out['eye_gap_reached'], 0.8, 'the fit moves the eye spacing as far as the photo asks')
        self.assertLess(out['recolor0'], 0.5, 'strength 0 keeps the colors')

    def test_fit_a_render_of_sol(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            build = subprocess.run([str(FACEFIT / 'build_render.sh'), str(WORK / 'bin')], capture_output=True, text=True, timeout=900)
            self.assertEqual(build.returncode, 0, build.stderr[-2000:])
            render = build.stdout.strip().splitlines()[-1]
            (tmp / 'jobs.json').write_text(json.dumps([{'vrm': str(ROOT / 'app/macos/Resources/Sol.vrm'),
                                                        'out': str(tmp / 'sol.png'), 'size': 768}]))
            r = subprocess.run([render, str(tmp / 'jobs.json')], capture_output=True, text=True, timeout=120)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            chars = tmp / 'Characters'
            r = subprocess.run([str(PY), str(FACEFIT / 'facefit.py'), 'fit', str(tmp / 'sol.png'), '--out', str(tmp / 'out')],
                               capture_output=True, text=True, timeout=600, env=self.env(chars))
            self.assertEqual(r.returncode, 0, r.stderr[-3000:])
            vrm = chars / 'Mine.vrm'
            self.assertTrue(vrm.exists())
            self.assertEqual(vrm.read_bytes()[:4], b'glTF')
            report = json.loads((chars / 'Mine.json').read_text())
            self.assertEqual(set(report['sliders']), set(json.loads((FACEFIT / 'calibration.json').read_text())['sliders']))
            self.assertTrue((tmp / 'out/Mine-preview.png').exists())
            self.assertTrue((tmp / 'out/Mine-gain2.5-lcd.png').exists())


if __name__ == '__main__':
    unittest.main()
