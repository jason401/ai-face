"""Ties the template to MediaPipe's landmarks once, then measures it from its own vertices.

MediaPipe follows real faces but not a stylized one: on Sol's renders the eye_size slider moved the
measured eye width by ~5% of what it does, the landmarks stay near the average human face. So the
template is measured by MediaPipe only once, on its plain front render: each landmark the
FEATURES need is snapped to the template vertex under it (frontmost, of the mesh it belongs to),
except the eyes', which MediaPipe misplaces there too and which come from the lids' rim.
After that a slider set's features are read from where those vertices go, exactly and without a
render, and J[feature][slider] = d feature / d slider is a finite difference. calibration.json keeps
the vertices, the template's own features and J; another template only needs this run again.
"""
import json
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

import identity
import measure
import paths
from glb import GLB, read_indices

SIZE = 512
FACE, LIPS, BROWS = 'Sculpted face and eyelids', 'Deformable upper and lower lips', 'Shaped eyebrows'


def needed():
    """The landmarks FEATURES read, and the mesh each one lies on."""
    m = measure
    out = {}
    for i in (m.FACE_R, m.FACE_L, m.JAW_R, m.JAW_L, m.TOP, m.CHIN, m.NOSE_R, m.NOSE_L, m.NOSE_BASE):
        out[i] = FACE
    for i in (*m.R_BROW, *m.L_BROW):
        out[i] = BROWS
    for i in (m.MOUTH_R, m.MOUTH_L, m.LIP_TOP, m.LIP_BOT):
        out[i] = LIPS
    return out


def eye_vertices(glb):
    """The eye corners and lid middles from the face mesh itself: on the open boundary loop
    around each eye joint, the outermost, innermost, top and bottom vertex. (MediaPipe puts a
    stylized eye's corners and lower lid inside the iris.)"""
    m = next(m for m in glb.j['meshes'] if m['name'] == FACE)
    assert len(m['primitives']) == 1
    pr = m['primitives'][0]
    x = glb.read(pr['attributes']['POSITION'])
    t = read_indices(glb, pr['indices']).reshape(-1, 3)
    e = np.sort(np.concatenate([t[:, [0, 1]], t[:, [1, 2]], t[:, [2, 0]]]), axis=1)
    edges, count = np.unique(e, axis=0, return_counts=True)
    rim = np.unique(edges[count == 1].ravel())
    out = {}
    for (o, i, top, bot), eye in (((measure.L_OUT, measure.L_IN, measure.L_TOP, measure.L_BOT), identity.EYE_L),
                                  ((measure.R_OUT, measure.R_IN, measure.R_TOP, measure.R_BOT), identity.EYE_R)):
        side = np.sign(eye[0])
        loop = rim[np.linalg.norm((x[rim] - eye) * [1, 1, 0.5], axis=1) < 0.035]
        sx = side * x[loop, 0]
        out[o], out[i] = int(loop[np.argmax(sx)]), int(loop[np.argmin(sx)])
        mid = (sx.max() + sx.min()) / 2
        band = loop[np.abs(sx - mid) < 0.12 * np.ptp(sx)]
        out[top], out[bot] = int(band[np.argmax(x[band, 1])]), int(band[np.argmin(x[band, 1])])
    return out


def render(jobs):
    with tempfile.NamedTemporaryFile('w', suffix='.json', delete=False) as f:
        json.dump(jobs, f)
    r = subprocess.run([str(paths.RENDER), f.name], capture_output=True, text=True)
    Path(f.name).unlink()
    if r.returncode != 0:
        raise RuntimeError(r.stdout + r.stderr)


def project(x, frame):
    """Scene points (metres) to picture pixels (x right, y down) and their depth (larger = nearer)."""
    p = x * frame['rootScale'] + frame['rootPosition']
    p = p * frame['worldScale'] + frame['worldPosition']
    t = np.tan(np.radians(frame['fov'] / 2))
    d = frame['cameraZ'] - p[:, 2]
    n = frame['size']
    return np.stack([n / 2 + p[:, 0] / d / t * n / 2, n / 2 - p[:, 1] / d / t * n / 2], 1), p[:, 2]


def mesh_positions(glb, name):
    m = next(m for m in glb.j['meshes'] if m['name'] == name)
    return np.concatenate([glb.read(pr['attributes']['POSITION']) for pr in m['primitives']])


class Template:
    """The template's corresponding vertices and its features at any slider set."""

    def __init__(self, cal, glb=None):
        glb = glb or GLB(paths.TEMPLATE)
        self.frame = cal['frame']
        self.index = {int(k): v for k, v in cal['vertices'].items()}
        cache = {}
        self.points = {}
        for i, (mesh, v) in self.index.items():
            if mesh not in cache:
                cache[mesh] = mesh_positions(glb, mesh)
            self.points[i] = cache[mesh][v]

    def features(self, params):
        f = identity.field(identity.handles(params))
        ids = list(self.points)
        px, _ = project(f(np.array([self.points[i] for i in ids])), self.frame)
        p = np.zeros((478, 3))
        p[ids, 0], p[ids, 1] = px[:, 0], -px[:, 1]   # y up, like the frontal frame
        return measure.features(p)


def run(work=None):
    names, feats = list(identity.SLIDERS), list(measure.FEATURES)
    glb = GLB(paths.TEMPLATE)
    with tempfile.TemporaryDirectory() as tmp:
        png = Path(tmp) / 'base.png'
        render([{'vrm': str(paths.TEMPLATE), 'out': str(png), 'size': SIZE}])
        frame = json.loads(Path(str(png) + '.json').read_text())
        rgb = np.array(Image.open(png).convert('RGB'))
    m = measure.measure(rgb)
    if m is None:
        raise RuntimeError('MediaPipe found no face on the template')
    vertices, miss = {}, {}
    for i, mesh in needed().items():
        xy, z = project(mesh_positions(glb, mesh), frame)
        dist = np.linalg.norm(xy - m['pixels'][i, :2], axis=1)
        near = np.flatnonzero(dist < max(2.0, dist.min() + 1.0))
        v = int(near[np.argmax(z[near])])
        vertices[str(i)] = [mesh, v]
        miss[str(i)] = round(float(dist[v]), 2)
    for i, v in eye_vertices(glb).items():
        vertices[str(i)] = [FACE, v]
    cal = {'template': paths.TEMPLATE.name, 'frame': frame, 'vertices': vertices, 'snap_px': miss}
    t = Template(cal, glb)
    base = t.features({})
    J = {f: {} for f in feats}
    for k in names:
        h = 0.25 * identity.SLIDERS[k][0]
        up, down = t.features({k: h}), t.features({k: -h})
        for f in feats:
            J[f][k] = round((up[f] - down[f]) / (2 * h), 6)
    cal.update({
        'sliders': names,
        'features': feats,
        'base': {k: round(v, 5) for k, v in base.items()},
        'base_mediapipe': {k: round(v, 5) for k, v in m['features'].items()},
        'average': {k: round(v, 5) for k, v in measure.average_features().items()},
        'J': J,
    })
    paths.CALIBRATION.write_text(json.dumps(cal, indent=1) + '\n')
    if work:   # the snapped vertices over the render, to check by eye
        im = Image.fromarray(rgb)
        d = ImageDraw.Draw(im)
        xy = {i: project(np.array([t.points[i]]), frame)[0][0] for i in t.points}
        for i, p in xy.items():
            q = m['pixels'][i, :2]
            d.line([tuple(q), tuple(p)], fill=(255, 255, 0))
            d.ellipse([p[0] - 3, p[1] - 3, p[0] + 3, p[1] + 3], outline=(0, 255, 0))
        im.save(Path(work) / 'calibration.png')
    return cal


if __name__ == '__main__':
    import sys
    c = run(sys.argv[1] if len(sys.argv) > 1 else None)
    names = c['sliders']
    print('snap px: max', max(c['snap_px'].values()))
    print('feature'.ljust(11), ' '.join(n[:6].rjust(6) for n in names), '  base  mp-base   avg')
    for f in c['features']:
        print(f.ljust(11), ' '.join(f'{c["J"][f][n]:6.3f}' for n in names),
              f'{c["base"][f]:6.3f} {c["base_mediapipe"][f]:6.3f} {c["average"][f]:6.3f}')
