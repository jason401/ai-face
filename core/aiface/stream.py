"""Streaming: whole pictures drawn on the Mac (240x240, RGB565 little-endian) sent to the
board as they change. Only the parts that differ from the last picture go over USB, each as
a rectangle in the smaller of two forms: raw pixels or runs of one color. The board command is
STREAM:<x>:<y>:<w>:<h>:<enc>:<n>:<adler32> followed by n bytes (see the firmware).
Boards that answer STREAM:CAPS also take whole JPEG pictures (STREAM:J, docs/STREAMING_V3.md);
the server checks them with jpeg_info() and passes them on as they are.

Other apps stream through the server (docs/STREAMING_API.md): one app at a time, each with a
session and a lease, so a crashed app cannot keep the board."""
import secrets
import sys
import zlib
from array import array
from itertools import groupby

from .i18n import T

SIZE = 240
FRAME_BYTES = SIZE * SIZE * 2
TILE = 16                  # changes are found in 16x16 tiles (240 = 15 tiles)
MAX_PIXELS = SIZE * 32     # largest rectangle the board unpacks at once
MAX_BYTES = 16384          # largest payload the board takes in one command
RAW, RUNS = 0, 1
PING_EVERY = 1.0           # seconds without a change before the Mac says it is still there
# How long a picture's reply may take. The board answers within ~0.1 s; a reply lost on the
# line must cost less than the board's 3 s without data (STREAM_IDLE_MS), or it leaves the
# stream screen: this plus the 0.4 s resync, then the next picture goes.
REPLY_TIMEOUT = 1.5
API = 2                    # version of the streaming API in docs/STREAMING_API.md (2: JPEG frames)
JPEG_MAX = 32768           # largest JPEG picture the board takes (STREAM:J)
AVATAR_APP = 'AI Face Youngil'  # low priority: any explicit stream may take its place
USER_APP = 'AI Face'       # AI Face's own streaming window: the user, who may always take over
LEASE = 5.0                # default seconds a stream lives after its app's last request
MAX_LEASE = 600.0          # e.g. one picture shown for a few minutes
MAX_NAME = 60


class StreamBusy(ValueError):
    """Another app is streaming (HTTP 409)."""

    def __init__(self, app):
        self.app = app
        super().__init__(f'{app} is streaming to the board.')


class JpegOff(ValueError):
    """The board takes no JPEG now (older firmware, or no memory for it this stream): HTTP 400
    with reason "jpeg_off", and the app sends raw pictures from then on. Other refused JPEG
    pictures get reason "bad_jpeg": only that picture is refused."""


def app_name(name):
    """The name an app streams under (None or empty: AI Face itself)."""
    if name is None:
        return USER_APP
    if not isinstance(name, str) or not name.strip() or len(name.strip()) > MAX_NAME:
        raise ValueError(f'"app" must be a name of 1 to {MAX_NAME} characters.')
    return ' '.join(name.split())


def lease_seconds(lease):
    if lease is None:
        return LEASE
    if isinstance(lease, bool) or not isinstance(lease, (int, float)) or not 1 <= lease <= MAX_LEASE:
        raise ValueError(f'"lease" must be 1 to {MAX_LEASE:.0f} seconds.')
    return float(lease)


def new_session():
    return secrets.token_urlsafe(16)


def _visible(tx, ty):
    """Whether any pixel of the tile at (tx, ty) lies on the round screen (240 across)."""
    r = SIZE / 2
    nx, ny = min(max(r, tx), tx + TILE), min(max(r, ty), ty + TILE)
    return (nx - r) ** 2 + (ny - r) ** 2 < r * r


# Tiles wholly outside the circle are never sent: the board cannot show them.
VISIBLE = frozenset((tx, ty) for ty in range(0, SIZE, TILE) for tx in range(0, SIZE, TILE) if _visible(tx, ty))


def checksum(data):
    return zlib.adler32(data) & 0xFFFFFFFF


def runs(pixels):
    """RGB565 bytes -> <count-1><lo><hi> runs (up to 256 pixels each)."""
    a = array('H')
    a.frombytes(pixels)
    if sys.byteorder == 'big':
        a.byteswap()
    out = bytearray()
    for color, group in groupby(a):
        n = sum(1 for _ in group)
        while n:
            k = min(n, 256)
            out += bytes((k - 1, color & 255, color >> 8))
            n -= k
    return bytes(out)


def crop(frame, x, y, w, h):
    return b''.join(frame[((y + j) * SIZE + x) * 2:((y + j) * SIZE + x + w) * 2] for j in range(h))


def changed(old, new):
    """Rectangles (x, y, w, h) that cover every visible pixel where new differs from old (all
    of them when there is no old picture). Neighboring changed tiles in a row become one
    rectangle; rectangles of the same width stack downward while they stay small enough to send."""
    done, open_ = [], {}
    for ty in range(0, SIZE, TILE):
        band, tx = [], 0
        while tx < SIZE:
            start = tx
            while tx < SIZE and (tx, ty) in VISIBLE and (old is None or any(
                    old[((y * SIZE) + tx) * 2:((y * SIZE) + tx + TILE) * 2] !=
                    new[((y * SIZE) + tx) * 2:((y * SIZE) + tx + TILE) * 2] for y in range(ty, ty + TILE))):
                tx += TILE
            if tx > start:
                band.append((start, tx - start))
            else:
                tx += TILE
        still = {}
        for x, w in band:
            r = open_.pop((x, w), None)
            if r and (r[3] + TILE) * w <= MAX_PIXELS:
                still[(x, w)] = (x, r[1], w, r[3] + TILE)
            else:
                if r:
                    done.append(r)
                still[(x, w)] = (x, ty, w, TILE)
        done.extend(open_.values())
        open_ = still
    done.extend(open_.values())
    return sorted(done, key=lambda r: (r[1], r[0]))


def pieces(old, new):
    """(x, y, w, h, enc, payload) for each changed rectangle, in the smaller form."""
    if len(new) != FRAME_BYTES or (old is not None and len(old) != FRAME_BYTES):
        raise ValueError('A streamed picture must be 240x240 RGB565 (115200 bytes).')
    out = []
    for x, y, w, h in changed(old, new):
        raw = crop(new, x, y, w, h)
        packed = runs(raw)
        enc, data = (RUNS, packed) if len(packed) < len(raw) else (RAW, raw)
        out.append((x, y, w, h, enc, data))
    return out


def unpack(enc, data, count):
    """Pixels back from a payload, as the board does (for tests)."""
    if enc == RAW:
        return data
    out = bytearray()
    for i in range(0, len(data), 3):
        out += bytes(data[i + 1:i + 3]) * (data[i] + 1)
    if len(out) != count * 2:
        raise ValueError('wrong pixel count')
    return bytes(out)


def jpeg_info(data):
    """Width, height and chroma sampling of a JPEG picture the board can draw: one whole
    file (SOI ... EOI), baseline (SOF0), 240x240, 3 components sampled 4:2:0 (Y 2x2, Cb and
    Cr 1x1; the board's decoder draws nothing of other layouts). Anything else: ValueError
    with a message for the app's user. The headers are read; the scan data is only skipped
    to the next marker (not decoded), so two pictures one after the other are refused."""
    bad = ValueError(T('JPEG 파일이 온전하지 않아요 (SOI로 시작해 EOI로 끝나는 한 장 전체여야 해요).',
                       'This is not a whole JPEG file (one picture from SOI to EOI).'))
    if len(data) < 4 or data[:2] != b'\xff\xd8' or data[-2:] != b'\xff\xd9':
        raise bad
    i, info, restart, scanned = 2, None, False, False
    while True:
        if i + 2 > len(data) or data[i] != 0xFF:
            raise bad
        marker = data[i + 1]
        if marker == 0xFF:   # fill byte before a marker
            i += 1
            continue
        if marker == 0xD9:   # end of image: must be the end of the body
            if i != len(data) - 2 or not scanned:
                raise bad
            return dict(info, restart=restart)
        if marker == 0x01 or 0xD0 <= marker <= 0xD7:   # markers without a length
            i += 2
            continue
        if marker in (0x00, 0xD8) or i + 4 > len(data):
            raise bad
        length = int.from_bytes(data[i + 2:i + 4], 'big')
        if length < 2 or i + 2 + length > len(data) - 2:
            raise bad
        seg = data[i + 4:i + 2 + length]
        if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):   # start of frame
            if marker != 0xC0:
                raise ValueError(T('baseline JPEG만 보낼 수 있어요 (progressive 등은 안 돼요).',
                                   'Only baseline JPEG works (not progressive or other kinds).'))
            if info is not None or len(seg) < 6 or len(seg) < 6 + 3 * seg[5]:
                raise bad
            h, w, n = int.from_bytes(seg[1:3], 'big'), int.from_bytes(seg[3:5], 'big'), seg[5]
            if (w, h) != (SIZE, SIZE):
                raise ValueError(T(f'JPEG 크기는 {SIZE}×{SIZE}여야 해요 (이 그림은 {w}×{h}).',
                                   f'The JPEG must be {SIZE}x{SIZE} (this one is {w}x{h}).'))
            if n != 3 or [seg[7 + 3 * k] for k in range(3)] != [0x22, 0x11, 0x11]:
                raise ValueError(T('JPEG는 4:2:0 컬러여야 해요 (Y 2×2, Cb·Cr 1×1).',
                                   'The JPEG must be 4:2:0 color (Y 2x2, Cb and Cr 1x1).'))
            info = dict(width=w, height=h, sampling='4:2:0')
        elif marker == 0xDD:
            restart = True
        elif marker == 0xDA:   # start of scan: the picture data follows, up to the next marker
            if info is None or not seg or not 1 <= seg[0] <= 4 or len(seg) != 4 + 2 * seg[0] \
                    or i + 2 + length >= len(data) - 2:
                raise bad
            i += 2 + length
            while True:   # 0xFF in the data is followed by 0x00 (stuffed), RSTn or fill
                i = data.find(b'\xff', i)
                nxt = data[i + 1]   # the body ends with FF D9, so a 0xFF is found and has a next byte
                if nxt == 0x00 or 0xD0 <= nxt <= 0xD7:
                    i += 2
                elif nxt == 0xFF:
                    i += 1
                else:
                    break
            scanned = True
            continue
        i += 2 + length
