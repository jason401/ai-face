"""The average face and how much people differ, measured the way photos are.

MediaPipe's canonical face model is not the average of what MediaPipe measures on real photos
(nose width 0.23 there, 0.28–0.32 on every test photo), so the average is taken from real front
portraits instead: the official photos of the current US Congress (public domain, from
github.com/unitedstates/images), downloaded once into the work folder, measured, and only the
features read only where the photo allows (a smiling photo gives no mouth width). reference.json keeps only the
numbers: per feature the mean and the standard deviation, for everyone and per gender.
Their bias (older, more men) is a known limit; another folder of photos can be used instead.

  reference.py [--folder DIR]     (no folder: the Congress photos)
"""
import argparse
import json
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np

import facefit
import measure
import paths

LEGISLATORS = 'https://unitedstates.github.io/congress-legislators/legislators-current.json'
PHOTO = 'https://unitedstates.github.io/images/congress/450x550/{}.jpg'
OUT = paths.HERE / 'reference.json'


def download():
    folder = paths.WORK / 'reference'
    folder.mkdir(parents=True, exist_ok=True)
    people = json.loads(urllib.request.urlopen(LEGISLATORS, timeout=30).read())
    genders = {}

    def get(p):
        bid = p['id']['bioguide']
        f = folder / f'{bid}.jpg'
        if not f.exists():
            try:
                f.write_bytes(urllib.request.urlopen(PHOTO.format(bid), timeout=30).read())
            except Exception:
                return
        genders[f.name] = p['bio'].get('gender')
    with ThreadPoolExecutor(8) as ex:
        list(ex.map(get, people))
    return folder, genders


def run(folder=None):
    """Each feature from the photos where the fit would trust it (facefit.checks): a smile
    drops the mouth and the eye opening, not the eye spacing."""
    genders = {}
    if folder is None:
        folder, genders = download()
        source = 'US Congress official portraits (public domain), github.com/unitedstates/images'
    else:
        folder, source = Path(folder), str(folder)
    feats = list(measure.FEATURES)
    rows = {g: {k: [] for k in feats} for g in ('all', 'F', 'M')}
    seen = used = 0
    for f in sorted(Path(folder).glob('*.jpg')):
        img, f35 = facefit.load(f)
        m = measure.measure(img)
        seen += 1
        if m is None or m['faces'] != 1 or abs(m['pose'][0]) > 10:
            continue
        try:
            _, trust = facefit.checks(m, img, f35)
        except SystemExit:
            continue
        used += 1
        for k in feats:
            if trust[k] >= 0.99:
                for g in ('all', genders.get(f.name)):
                    if g in rows:
                        rows[g][k].append(m['features'][k])
    out = {'source': source, 'photos': seen, 'used': used, 'features': feats}
    for g, r in rows.items():   # a feature seen in fewer than 10 photos is left out (the fit then uses the canonical face)
        r = {k: v for k, v in r.items() if len(v) >= 10}
        out[g] = {'n': {k: len(v) for k, v in r.items()},
                  'mean': {k: round(float(np.mean(v)), 5) for k, v in r.items()},
                  'std': {k: round(float(np.std(v, ddof=1)), 5) for k, v in r.items()}}
    OUT.write_text(json.dumps(out, indent=1) + '\n')
    return out


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('--folder')
    r = run(ap.parse_args().folder)
    print(f"{r['used']} of {r['photos']} photos used")
    can = measure.average_features()
    print('feature     canon   mean    std   cv      n   F mean  M mean')
    a = r['all']
    for k in r['features']:
        if k not in a['mean']:
            print(k.ljust(11), f'{can[k]:6.3f}  (too few photos)')
            continue
        g = lambda x: f"{r[x]['mean'][k]:6.3f}" if k in r[x]['mean'] else '     -'
        print(k.ljust(11), f"{can[k]:6.3f} {a['mean'][k]:6.3f} {a['std'][k]:6.3f} {a['std'][k] / abs(a['mean'][k]):5.2f} {a['n'][k]:4d}  "
              f"{g('F')} {g('M')}")
