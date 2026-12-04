"""Colors from the photo (MediaPipe's multiclass selfie segmenter and the landmarks, on this Mac)
and the template's textures recolored to them in CIE Lab, keeping each texture's own detail."""
import io

import numpy as np
from PIL import Image, ImageDraw

import measure as M
import paths

HAIR, BODY_SKIN, FACE_SKIN, CLOTHES, OTHER = 1, 2, 3, 4, 5


# sRGB (0..1) <-> CIE Lab (D65)
def _lin(c):
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def _srgb(c):
    c = np.clip(c, 0, 1)
    return np.where(c <= 0.0031308, c * 12.92, 1.055 * c ** (1 / 2.4) - 0.055)


_M = np.array([[0.4124, 0.3576, 0.1805], [0.2126, 0.7152, 0.0722], [0.0193, 0.1192, 0.9505]])
_W = np.array([0.95047, 1.0, 1.08883])


def lab(rgb):
    xyz = _lin(np.asarray(rgb, float)) @ _M.T / _W
    f = np.where(xyz > (6 / 29) ** 3, np.cbrt(xyz), xyz / (3 * (6 / 29) ** 2) + 4 / 29)
    return np.stack([116 * f[..., 1] - 16, 500 * (f[..., 0] - f[..., 1]), 200 * (f[..., 1] - f[..., 2])], -1)


def rgb(lab_):
    L, a, b = lab_[..., 0], lab_[..., 1], lab_[..., 2]
    fy = (L + 16) / 116
    f = np.stack([fy + a / 500, fy, fy - b / 200], -1)
    xyz = np.where(f > 6 / 29, f ** 3, 3 * (6 / 29) ** 2 * (f - 4 / 29)) * _W
    return _srgb(xyz @ np.linalg.inv(_M).T)


_segmenter = None


def segment(img):
    """Per-pixel class (HAIR, FACE_SKIN, …) of an HxWx3 uint8 picture."""
    global _segmenter
    import mediapipe as mp
    from mediapipe.tasks.python import BaseOptions, vision
    if _segmenter is None:
        o = vision.ImageSegmenterOptions(base_options=BaseOptions(model_asset_path=str(paths.SEGMENTER)),
                                         output_category_mask=True)
        _segmenter = vision.ImageSegmenter.create_from_options(o)
    r = _segmenter.segment(mp.Image(image_format=mp.ImageFormat.SRGB, data=np.ascontiguousarray(img)))
    return r.category_mask.numpy_view().reshape(img.shape[:2]).copy()


def polygon(shape, pts):
    m = Image.new('L', (shape[1], shape[0]), 0)
    ImageDraw.Draw(m).polygon([tuple(p) for p in pts], fill=1)
    return np.array(m, bool)


def robust(px, lo=25, hi=75):
    """The mean color of the pixels whose lightness is between two percentiles (no highlights,
    no deep shadows); None with too few pixels."""
    if len(px) < 30:
        return None
    L = lab(px / 255)[:, 0]
    a, b = np.percentile(L, [lo, hi])
    keep = (L >= a) & (L <= b)
    return px[keep].mean(0) / 255 if keep.sum() >= 10 else px.mean(0) / 255


def sample(img, m, white_balance=False):
    """Skin, hair, iris, lips and brow colors (sRGB 0..1), the hair's coverage, glasses."""
    h, w = img.shape[:2]
    p = m['pixels'][:, :2]
    seg = segment(img)
    poly = lambda ids: polygon(img.shape, p[ids])
    eyes = poly(M.RIGHT_EYE) | poly(M.LEFT_EYE)
    lips = poly(M.LIPS_OUT) & ~poly(M.LIPS_IN)
    brows = poly(M.RIGHT_BROW) | poly(M.LEFT_BROW)
    cheeks = poly(M.RIGHT_CHEEK) | poly(M.LEFT_CHEEK) | poly(M.FOREHEAD)
    out = {}

    # White balance from the sclera: the light, grey pixels in the eye opening off the iris.
    yy, xx = np.mgrid[0:h, 0:w]
    iris = np.zeros((h, w), bool)
    radii = []
    for c, ring in ((468, (469, 470, 471, 472)), (473, (474, 475, 476, 477))):
        r = float(np.mean([np.linalg.norm(p[i] - p[c]) for i in ring]))
        radii.append(r)
        iris |= (xx - p[c, 0]) ** 2 + (yy - p[c, 1]) ** 2 < (1.1 * r) ** 2
    sclera = img[eyes & ~iris].astype(float)
    wb = np.ones(3)
    if len(sclera) > 40:
        L = lab(sclera / 255)
        light = sclera[(L[:, 0] > np.percentile(L[:, 0], 60)) & (np.hypot(L[:, 1], L[:, 2]) < 25)]
        if len(light) > 15:
            ref = light.mean(0)
            # A sclera is not white; take half of its cast away, and not more than 15%.
            wb = np.clip((ref.mean() / ref) ** 0.5, 0.85, 1.15)
    out['white_balance'] = wb.round(3).tolist()
    # Measured, not applied unless asked: on studio portraits it always pulled toward blue (a
    # sclera is warmer than grey, and the lids shade it), which turned the skin grey.
    use = wb if white_balance else np.ones(3)
    fix = lambda c: None if c is None else np.clip(c * use, 0, 1)

    skin_px = img[cheeks & (seg == FACE_SKIN) & ~eyes & ~brows & ~lips].astype(float)
    out['skin'] = fix(robust(skin_px, 30, 85))
    hair_px = img[seg == HAIR].astype(float)
    out['hair'] = fix(robust(hair_px, 15, 70))
    lip_px = img[lips].astype(float)
    out['lips'] = fix(robust(lip_px, 20, 80))
    brow_px = img[brows].astype(float)
    if len(brow_px) > 30:   # the darkest third is the hair of the brow, the rest skin
        L = lab(brow_px / 255)[:, 0]
        brow_px = brow_px[L < np.percentile(L, 33)]
    out['brows'] = fix(robust(brow_px, 10, 90))
    ring = np.zeros((h, w), bool)
    for c, r in zip((468, 473), radii):
        d2 = (xx - p[c, 0]) ** 2 + (yy - p[c, 1]) ** 2
        ring |= (d2 > (0.4 * r) ** 2) & (d2 < (0.9 * r) ** 2)
    out['iris'] = fix(robust(img[ring & eyes].astype(float), 10, 80))

    # Hair coverage: the forehead band under the hairline guess and how far the hair hangs.
    W = np.linalg.norm(p[M.FACE_R] - p[M.FACE_L])
    H = np.linalg.norm(p[M.TOP] - p[M.CHIN])
    brow_y = p[[*M.R_BROW, *M.L_BROW], 1].mean()
    band = (yy > p[M.TOP, 1]) & (yy < brow_y) & (xx > p[M.R_OUT, 0]) & (xx < p[M.L_OUT, 0])
    bangs = float((seg[band] == HAIR).mean()) if band.any() else 0.0
    hair_rows = np.flatnonzero((seg == HAIR).any(1))
    low = float((hair_rows.max() - p[M.CHIN, 1]) / H) if len(hair_rows) else -1.0
    length = 'none' if not len(hair_rows) else 'short' if low < -0.25 else 'medium' if low < 0.35 else 'long'
    if low >= 0.35 and hair_rows.max() >= h - 2:
        length = 'long (past the picture)'
    near_eyes = (yy > p[[*M.R_BROW, *M.L_BROW], 1].min()) & (yy < p[M.NOSE_TIP, 1]) & \
                (xx > p[M.FACE_R, 0]) & (xx < p[M.FACE_L, 0])
    out['hair_style'] = {'bangs': round(bangs, 2), 'has_bangs': bangs > 0.35, 'length': length,
                         'below_chin': round(low, 2)}
    out['glasses'] = float((seg[near_eyes] == OTHER).mean()) > 0.04
    out['face_px'] = round(float(W), 1)
    return out, seg


# The template's textures and what each one is.
SOL = {'skin': (0, 1, 6), 'hair': (3, 8), 'iris': (2,), 'lips': (4,)}
SOL_BROWS, SOL_LASHES = 'Dark cocoa brows', 'Espresso lash line'


def _texture(glb, i):
    return np.array(Image.open(io.BytesIO(glb.image(i))).convert('RGB'), float) / 255


def _png(a):
    b = io.BytesIO()
    Image.fromarray((np.clip(a, 0, 1) * 255 + 0.5).astype(np.uint8)).save(b, 'PNG', optimize=True)
    return b.getvalue()


def shift(tex, ref, target, keep_detail=1.0, mask=None):
    """tex moved in Lab so that its mean `ref` lands on `target`; mask limits it to some pixels."""
    t = lab(tex)
    out = t.copy()
    out[..., 0] = target[0] + (t[..., 0] - ref[0]) * keep_detail
    out[..., 1:] = t[..., 1:] - ref[1:] + target[1:]
    out[..., 0] = np.clip(out[..., 0], 2, 98)
    res = rgb(out)
    if mask is not None:
        res = np.where(mask[..., None], res, tex)
    return res


def stylize(colors, mix=None):
    """Photo colors to the character's: skin brighter and a little cleaner than lit skin, hair
    and iris kept, lips between the photo's and the template's (as Lab targets)."""
    mix = mix or {}
    out = {}
    if colors.get('skin') is not None:
        s = lab(colors['skin'])
        s[0] = 0.55 * s[0] + 0.45 * 82        # a cartoon's skin is lit evenly: toward L* 82
        s[1:] *= 0.9
        c = np.hypot(s[1], s[2])
        if c > 22:                            # ruddy or sunlit photos would turn the whole face red
            s[1:] *= 22 / c
        out['skin'] = s
    if colors.get('hair') is not None:
        h = lab(colors['hair'])
        h[0] = float(np.clip(h[0] * 1.15 + 5, 14, 92))   # hair in a photo is mostly its shadowed side
        out['hair'] = h
    if colors.get('iris') is not None:
        i = lab(colors['iris'])
        i[0] = float(np.clip(i[0] * 1.25 + 8, 22, 70))   # photo irises read darker than drawn ones
        c = np.hypot(i[1], i[2])
        if c > 1e-3:
            i[1:] *= max(c, 12) / c * 1.3
        out['iris'] = i
    if colors.get('lips') is not None:
        out['lips'] = lab(colors['lips'])
    if colors.get('brows') is not None:
        out['brows'] = lab(colors['brows'])
    return out


def recolor(glb, colors, strength=1.0):
    """Moves Sol's skin, hair, iris and lip textures and its brow color to `colors` (Lab targets
    from stylize); strength 0 keeps Sol's own."""
    done = {}
    if 'skin' in colors:
        ref = lab(_texture(glb, SOL['skin'][0]).reshape(-1, 3)).mean(0)
        tgt = ref + (colors['skin'] - ref) * strength
        for i in SOL['skin']:
            glb.set_image(i, _png(shift(_texture(glb, i), ref, tgt)))
        done['skin'] = tgt
    if 'hair' in colors:
        ref = lab(_texture(glb, SOL['hair'][0]).reshape(-1, 3)).mean(0)
        tgt = ref + (colors['hair'] - ref) * strength
        k = 1 + 0.6 * max(0.0, (tgt[0] - ref[0]) / 60)   # light hair shows more of its strands
        for i in SOL['hair']:
            glb.set_image(i, _png(shift(_texture(glb, i), ref, tgt, k)))
        done['hair'] = tgt
    if 'iris' in colors:
        t = _texture(glb, SOL['iris'][0])
        L = lab(t)
        chroma = np.hypot(L[..., 1], L[..., 2])
        mask = (chroma > 12) & (L[..., 0] > 18) & (L[..., 0] < 80)   # the iris, not the sclera, pupil or glints
        ref = L[mask].mean(0)
        tgt = ref + (colors['iris'] - ref) * strength
        glb.set_image(SOL['iris'][0], _png(shift(t, ref, tgt, 1.0, mask)))
        done['iris'] = tgt
    if 'lips' in colors:
        t = _texture(glb, SOL['lips'][0])
        ref = lab(t.reshape(-1, 3)).mean(0)
        tgt = ref + (colors['lips'] - ref) * 0.6 * strength
        glb.set_image(SOL['lips'][0], _png(shift(t, ref, tgt)))
        done['lips'] = tgt
    brow = colors.get('brows', colors.get('hair'))
    if brow is not None:
        # The app reads baseColorFactor as sRGB (Face3DVRM.materials), so it is written as sRGB.
        for m in glb.j['materials']:
            if m['name'] == SOL_BROWS:
                b = brow.copy()
                b[0] = min(b[0], 35)
                old = lab(np.array(m['pbrMetallicRoughness']['baseColorFactor'][:3]))
                b = old + (b - old) * strength
                m['pbrMetallicRoughness']['baseColorFactor'] = [*np.clip(rgb(b), 0, 1).round(4).tolist(), 1]
                done['brows'] = b
    return {k: np.clip(rgb(v), 0, 1).round(3).tolist() for k, v in done.items()}
