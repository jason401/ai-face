"""Identity sliders on the Sol template: one fixed mesh, and each slider a smooth spatial deformer
(center, ellipsoid falloff, affine) applied in head space to every mesh at once, so seams between
meshes stay closed. Expression morphs are carried over exactly, delta' = F(x + delta) - F(x);
normals follow the field's inverse transpose; the eye globes move as the field's affine at the eye
joint (without the lid-only handles, so the iris stays round), and the eye joints and their bind matrices move with them.

Slider values are in [-1, 1]; SLIDERS[name] is the largest value that keeps the mesh unfolded
(det J > 0.25 everywhere, tests/test_facefit.py).
"""
import numpy as np

from glb import GLB

# Sol's head space (metres, the glTF scene).
EYE_L = np.array([0.043165, 1.530391, 0.050838])   # the eye joints
EYE_R = EYE_L * [-1, 1, 1]
HEAD_C = np.array([0.0, 1.53, 0.0])

# name: (largest |value|, what it does)
SLIDERS = {
    'face_width': (1.0, 'whole face narrower / wider'),
    'jaw_width': (1.0, 'jaw narrower / wider'),
    'chin_length': (1.0, 'chin shorter / longer'),
    'cheek': (1.0, 'cheekbones flatter / fuller'),
    'eye_size': (1.0, 'eyes smaller / larger'),
    'eye_aspect': (1.0, 'eyes narrower (slit) / rounder'),
    'eye_spacing': (0.8, 'eyes closer / farther apart'),
    'eye_height': (1.0, 'eyes lower / higher'),
    'eye_tilt': (1.0, 'outer corners down / up'),
    'brow_height': (0.7, 'brows lower / higher'),
    'nose_size': (1.0, 'nose smaller / larger'),
    'nose_height': (1.0, 'nose lower / higher'),
    'mouth_width': (1.0, 'mouth narrower / wider'),
    'mouth_height': (1.0, 'mouth lower / higher'),
}


def rot_z(deg):
    a = np.radians(deg)
    return np.array([[np.cos(a), -np.sin(a), 0], [np.sin(a), np.cos(a), 0], [0, 0, 1]])


class Handle:
    def __init__(self, c, r, core, m=None, t=(0, 0, 0), rigid=True):
        self.c, self.r, self.core = np.asarray(c, float), np.asarray(r, float), core
        self.m = np.eye(3) if m is None else np.asarray(m, float)
        self.t = np.asarray(t, float)
        self.rigid = rigid   # also moves the eye globes (False: only the skin around them)

    def __call__(self, x):
        d = x - self.c
        q = np.linalg.norm(d / self.r, axis=-1)
        s = np.clip((q - self.core) / (1 - self.core), 0, 1)
        w = 1 - s * s * (3 - 2 * s)
        return x + w[..., None] * (d @ (self.m - np.eye(3)).T + self.t)


def handles(p):
    v = lambda k: float(np.clip(p.get(k, 0), -SLIDERS[k][0], SLIDERS[k][0])) if k in SLIDERS else 0.0
    h = []
    # Whole-face shape first, then local features.
    h.append(Handle(HEAD_C, (0.3, 0.16, 0.3), 0.7, np.diag([1 + 0.12 * v('face_width'), 1, 1])))
    h.append(Handle((0, 1.43, 0.0), (0.13, 0.055, 0.16), 0.3, np.diag([1 + 0.2 * v('jaw_width'), 1, 1])))
    h.append(Handle((0, 1.418, 0.03), (0.07, 0.04, 0.09), 0.2, t=(0, -0.012 * v('chin_length'), 0.004 * v('chin_length'))))
    for side, e in ((1, EYE_L), (-1, EYE_R)):
        h.append(Handle((side * 0.065, 1.475, 0.05), (0.04, 0.035, 0.05), 0.2,
                        t=(side * 0.006 * v('cheek'), 0, 0.005 * v('cheek'))))
        eye = (0.052, 0.046, 0.055)
        h.append(Handle(e, eye, 0.6, (1 + 0.25 * v('eye_size')) * rot_z(side * 12 * v('eye_tilt')),
                        t=(side * 0.01 * v('eye_spacing'), 0.01 * v('eye_height'), 0)))
        # The opening only: lids taller or flatter around the eye, the globe stays round.
        h.append(Handle(e + [0, 0, 0.01], (0.034, 0.03, 0.04), 0.45, np.diag([1, 1 + 0.22 * v('eye_aspect'), 1]), rigid=False))
        # Brows, and the fringe in front of them a little, so raised brows do not hide under it.
        h.append(Handle((side * 0.042, 1.557, 0.07), (0.05, 0.02, 0.06), 0.4, t=(0, 0.008 * v('brow_height'), 0)))
    h.append(Handle((0, 1.497, 0.085), (0.026, 0.028, 0.035), 0.3, (1 + 0.35 * v('nose_size')) * np.eye(3),
                    t=(0, 0.006 * v('nose_height'), 0)))
    h.append(Handle((0, 1.461, 0.08), (0.048, 0.022, 0.045), 0.35, np.diag([1 + 0.3 * v('mouth_width'), 1, 1]),
                    t=(0, 0.007 * v('mouth_height'), 0)))
    return h


def field(hs):
    def f(x):
        for hh in hs:
            x = hh(x)
        return x
    return f


def jacobian(f, x, eps=1e-4):
    """dF/dx at each row of x: (n, 3, 3)."""
    x = np.atleast_2d(x)
    cols = [(f(x + eps * e) - f(x - eps * e)) / (2 * eps) for e in np.eye(3)]
    return np.stack(cols, axis=-1)


def min_det(params, glb):
    """The smallest det J of the field over the template's skin vertices (< 0: the mesh folds)."""
    f = field(handles(params))
    worst = np.inf
    for x in skin_positions(glb):
        worst = min(worst, float(np.linalg.det(jacobian(f, x)).min()))
    return worst


def skin_positions(glb):
    for m in glb.j['meshes']:
        if m['name'].startswith('Joint-driven eye'):
            continue
        for pr in m['primitives']:
            yield glb.read(pr['attributes']['POSITION'])


def apply(glb, params):
    """Deforms the template in place by the slider values."""
    hs = handles(params)
    f = field(hs)
    globe = field([hh for hh in hs if hh.rigid])
    eyes = {'leftEye': EYE_L, 'rightEye': EYE_R}
    affine = {}
    for k, e in eyes.items():
        affine[k] = (jacobian(globe, e)[0], globe(e[None])[0])   # the skin's own affine there, so the globe stays inside it
    done = set()
    for m in glb.j['meshes']:
        rigid = m['name'].startswith('Joint-driven eye')
        for pr in m['primitives']:
            ia = pr['attributes']['POSITION']
            if ia in done:
                continue
            x = glb.read(ia)
            if rigid:
                new, lin = np.empty_like(x), np.empty((len(x), 3, 3))
                for k, e in eyes.items():
                    sel = (x[:, 0] > 0) == (e[0] > 0)
                    jm, fe = affine[k]
                    new[sel] = (x[sel] - e) @ jm.T + fe
                    lin[sel] = jm
            else:
                new, lin = f(x), jacobian(f, x)
            for t in pr.get('targets', []):
                ti = t['POSITION']
                if ti in done:
                    continue
                idx, d = glb.read_sparse(ti)
                glb.write_sparse(ti, d if rigid else f(x[idx] + d) - new[idx])
                done.add(ti)
            if 'NORMAL' in pr['attributes'] and pr['attributes']['NORMAL'] not in done:
                ni = pr['attributes']['NORMAL']
                n = glb.read(ni)
                nn = np.einsum('nji,nj->ni', np.linalg.inv(lin), n)   # (J^-T) n
                glb.write(ni, nn / np.maximum(np.linalg.norm(nn, axis=1, keepdims=True), 1e-9))
                done.add(ni)
            glb.write(ia, new)
            done.add(ia)
    # The eye joints (local translation under an unrotated head) and their bind matrices.
    skin = glb.j['skins'][0]
    ibm = glb.read(skin['inverseBindMatrices'])
    for ji, node in enumerate(skin['joints']):
        nd = glb.j['nodes'][node]
        if nd.get('name') in eyes:
            d = affine[nd['name']][1] - eyes[nd['name']]
            nd['translation'] = [nd['translation'][i] + d[i] for i in range(3)]
            ibm[ji, 12:15] -= d
    glb.write(skin['inverseBindMatrices'], ibm)


def make(template, params):
    g = GLB(template)
    apply(g, params)
    return g
