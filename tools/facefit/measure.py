"""Measuring a face with MediaPipe Face Landmarker, on this Mac: 478 landmarks, ARKit-named
blendshape scores and the head pose. The landmarks are turned to the front by a rigid fit to
MediaPipe's canonical face model, then read as ratios (FEATURES), so a photo and a render of the
template are measured the same way. The canonical model itself, measured the same way, is the
average face that a photo's differences are taken from.
"""
import numpy as np

import paths

# MediaPipe face mesh indices (the subject's right is the image's left).
R_OUT, R_IN, L_IN, L_OUT = 33, 133, 362, 263
R_TOP, R_BOT, L_TOP, L_BOT = 159, 145, 386, 374
R_BROW, L_BROW = (105, 66, 107), (334, 296, 336)
FACE_R, FACE_L = 234, 454          # the face's sides at the cheekbones
JAW_R, JAW_L = 172, 397            # the jaw's corners
TOP, CHIN = 10, 152
NOSE_R, NOSE_L, NOSE_TIP, NOSE_BASE = 129, 358, 1, 2
MOUTH_R, MOUTH_L, LIP_TOP, LIP_BOT = 61, 291, 0, 17

RIGHT_EYE = [33, 7, 163, 144, 145, 153, 154, 155, 133, 173, 157, 158, 159, 160, 161, 246]
LEFT_EYE = [263, 249, 390, 373, 374, 380, 381, 382, 362, 398, 384, 385, 386, 387, 388, 466]
LIPS_OUT = [61, 146, 91, 181, 84, 17, 314, 405, 321, 375, 291, 409, 270, 269, 267, 0, 37, 39, 40, 185]
LIPS_IN = [78, 95, 88, 178, 87, 14, 317, 402, 318, 324, 308, 415, 310, 311, 312, 13, 82, 81, 80, 191]
RIGHT_BROW = [70, 63, 105, 66, 107, 55, 65, 52, 53, 46]
LEFT_BROW = [300, 293, 334, 296, 336, 285, 295, 282, 283, 276]
RIGHT_CHEEK = [117, 118, 101, 36, 205, 187, 123]
LEFT_CHEEK = [346, 347, 330, 266, 425, 411, 352]
FOREHEAD = [109, 10, 338, 337, 151, 108]

# name: (how it is read, which sliders it mostly answers). Ratios to the face's width (W) or
# height (H) between the forehead's top landmark and the chin.
FEATURES = {
    'eye_w': 'eye width / W',
    'eye_open': 'eye opening / eye width',
    'eye_gap': 'inner corners apart / W',
    'eye_y': 'eyes above the chin / H',
    'eye_tilt': 'outer corner above the inner, degrees',
    'brow_y': 'brows above the eyes / H',
    'nose_w': 'nose width / W',
    'nose_y': 'nose base above the chin / H',
    'mouth_w': 'mouth width / W',
    'mouth_y': 'mouth above the chin / H',
    'face_ratio': 'W / H',
    'jaw_w': 'jaw corners apart / W',
    'chin_h': 'lower lip to chin / H',
}


def canonical():
    v = [list(map(float, ln.split()[1:4])) for ln in open(paths.CANONICAL) if ln.startswith('v ')]
    return np.array(v[:468])


def frontal(points):
    """Rigid (rotation, uniform scale) fit of the 468 face points to the canonical face:
    the points in its frame and the rotation (yaw, pitch, roll in degrees)."""
    c = canonical()
    x = points[:468] * [1, -1, -1]           # image (y down, z away) to the model's (y up, z out)
    xm, cm = x.mean(0), c.mean(0)
    a, b = x - xm, c - cm
    u, s, vt = np.linalg.svd(a.T @ b)
    d = np.sign(np.linalg.det(u @ vt))
    r = u @ np.diag([1, 1, d]) @ vt          # a @ r ≈ b
    scale = (s * [1, 1, d]).sum() / (a ** 2).sum()
    out = ((points * [1, -1, -1]) - xm) @ r * scale + cm
    # The head's turn: the rotation that takes the canonical face onto the photo's.
    rt = r.T
    yaw = np.degrees(np.arctan2(-rt[2, 0], np.hypot(rt[0, 0], rt[1, 0])))
    pitch = np.degrees(np.arctan2(rt[2, 1], rt[2, 2]))
    roll = np.degrees(np.arctan2(rt[1, 0], rt[0, 0]))
    return out, (float(yaw), float(pitch), float(roll))


def features(p):
    """FEATURES from frontal points (canonical frame, y up)."""
    d = lambda i, j: float(np.linalg.norm(p[i, :2] - p[j, :2]))
    y = lambda *ii: float(np.mean([p[i, 1] for i in ii]))
    W, H = d(FACE_R, FACE_L), y(TOP) - y(CHIN)
    eye_y = y(R_OUT, R_IN, L_IN, L_OUT)
    eye_w = (d(R_OUT, R_IN) + d(L_IN, L_OUT)) / 2

    def tilt(o, i, side):
        v = p[o, :2] - p[i, :2]
        return np.degrees(np.arctan2(v[1], abs(v[0])))
    return {
        'eye_w': eye_w / W,
        'eye_open': (d(R_TOP, R_BOT) + d(L_TOP, L_BOT)) / 2 / eye_w,
        'eye_gap': d(R_IN, L_IN) / W,
        'eye_y': (eye_y - y(CHIN)) / H,
        'eye_tilt': float((tilt(R_OUT, R_IN, -1) + tilt(L_OUT, L_IN, 1)) / 2),
        'brow_y': (y(*R_BROW, *L_BROW) - eye_y) / H,
        'nose_w': d(NOSE_R, NOSE_L) / W,
        'nose_y': (y(NOSE_BASE) - y(CHIN)) / H,
        'mouth_w': d(MOUTH_R, MOUTH_L) / W,
        'mouth_y': (y(MOUTH_R, MOUTH_L, LIP_TOP, LIP_BOT) - y(CHIN)) / H,
        'face_ratio': W / H,
        'jaw_w': d(JAW_R, JAW_L) / W,
        'chin_h': (y(LIP_BOT) - y(CHIN)) / H,
    }


_landmarker = None


def landmarker():
    global _landmarker
    if _landmarker is None:
        from mediapipe.tasks.python import BaseOptions, vision
        o = vision.FaceLandmarkerOptions(base_options=BaseOptions(model_asset_path=str(paths.LANDMARKER)),
                                         output_face_blendshapes=True, num_faces=2)
        _landmarker = vision.FaceLandmarker.create_from_options(o)
    return _landmarker


def detect(rgb):
    """rgb: HxWx3 uint8. The largest face: pixel landmarks (x, y, z in pixels), the blendshape
    scores, how many faces there were; None without a face."""
    import mediapipe as mp
    h, w = rgb.shape[:2]
    r = landmarker().detect(mp.Image(image_format=mp.ImageFormat.SRGB, data=np.ascontiguousarray(rgb)))
    if not r.face_landmarks:
        return None
    faces = [np.array([[q.x * w, q.y * h, q.z * w] for q in f]) for f in r.face_landmarks]
    k = int(np.argmax([np.ptp(f[:, 0]) * np.ptp(f[:, 1]) for f in faces]))
    scores = {c.category_name: float(c.score) for c in r.face_blendshapes[k]}
    return faces[k], scores, len(faces)


def measure(rgb):
    found = detect(rgb)
    if found is None:
        return None
    px, scores, n = found
    front, pose = frontal(px)
    return {'pixels': px, 'front': front, 'pose': pose, 'scores': scores, 'faces': n, 'features': features(front)}


def average_features():
    return features(canonical())
