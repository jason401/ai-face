"""Mirroring settings and the bits of the running mirror the server needs (see docs/MIRRORING.md).

settings.json "mirror" holds this Mac's role (off / share / view, off by default; never synced to
other Macs) and its choices. The app (MirrorController.swift) does the mirroring itself and keeps
mirror-state.json current: on the sharing Mac the last time someone used the mirror (KakaoLock: no
AI changes KakaoTalk's screen within BUSY_SECONDS of it), on the viewing Mac the sharing Mac it is
linked to. forward() passes a KakaoTalk call of this Mac's AIs to that Mac over the same wire as
the app (MirrorProtocol.swift): 4-byte big-endian length, 1-byte kind, JSON. The sharing Mac checks
the AI against its own settings. Python standard library only.
"""
import itertools
import json
import socket
import struct
import time

from . import moods as settings_store
from . import paths
from .i18n import T

DEFAULTS = dict(role='off', apps=dict(kakao=True), keep_display_on=True, notify=True, notify_preview=True, peer='')
ROLES = ('off', 'share', 'view')
STATE = paths.DATA / 'mirror-state.json'
STALE = 120            # seconds: an older state file is from an app that stopped
BUSY_SECONDS = 30      # "the mirror is in use": input from the viewing Mac this recently
PORT = 47823           # MirrorWire.port
MAX_FRAME = 256 << 10  # JSON frames only on this connection
KIND = dict(hello=1, ai_call=8, ai_result=9, ping=10, bye=11)
_ids = itertools.count(1)


def settings():
    data = settings_store.load_settings().get('mirror')
    out = json.loads(json.dumps(DEFAULTS))
    if isinstance(data, dict):
        if data.get('role') in ROLES:
            out['role'] = data['role']
        if isinstance(data.get('apps'), dict):
            out['apps']['kakao'] = data['apps'].get('kakao') is not False
        for key in ('keep_display_on', 'notify', 'notify_preview'):
            out[key] = data.get(key) is not False
        if isinstance(data.get('peer'), str):
            out['peer'] = data['peer'][:100]
    return out


def save(changes):
    """changes: any of role (off/share/view), apps {kakao: bool}, keep_display_on, notify,
    notify_preview (bool), peer (a sharing Mac's name)."""
    if not isinstance(changes, dict):
        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
    current = settings()
    if 'role' in changes:
        if changes['role'] not in ROLES:
            raise ValueError(T('역할은 끔·공유·보기 중 하나입니다.', 'The role is off, share or view.'))
        current['role'] = changes['role']
    if isinstance(changes.get('apps'), dict) and 'kakao' in changes['apps']:
        current['apps']['kakao'] = changes['apps']['kakao'] is not False
    for key in ('keep_display_on', 'notify', 'notify_preview'):
        if key in changes:
            current[key] = changes[key] is not False
    if 'peer' in changes:
        current['peer'] = str(changes['peer'] or '')[:100]
    settings_store.save_settings(mirror=current)
    return current


def state():
    """The running app's mirror state, or {} when there is none or it is stale."""
    try:
        data = json.loads(STATE.read_text())
    except (OSError, ValueError):
        return {}
    if not isinstance(data, dict) or not isinstance(data.get('updated'), (int, float)) \
            or time.time() - data['updated'] > STALE:
        return {}
    return data


def viewing():
    """This Mac is set to view: its AIs' KakaoTalk calls go to the sharing Mac."""
    return settings()['role'] == 'view'


def busy():
    """Someone used the mirror on the viewing Mac within BUSY_SECONDS (sharing Mac only)."""
    s = state()
    last = s.get('last_input')
    return s.get('role') == 'share' and isinstance(last, (int, float)) and time.time() - last < BUSY_SECONDS


def peer():
    """(host, port, name) of the sharing Mac the viewer is linked to, or None."""
    s = state()
    p = s.get('peer') if s.get('role') == 'view' and s.get('connected') is True else None
    if not isinstance(p, dict) or not isinstance(p.get('host'), str) or not p['host']:
        return None
    port = p.get('port') if isinstance(p.get('port'), int) and 0 < p['port'] < 65536 else PORT
    return p['host'], port, str(p.get('name') or p['host'])[:100]


def allowed_ais():
    """The AIs the sharing Mac lets read KakaoTalk, as it said when the viewer linked."""
    ais = state().get('allowed_ais')
    return [a for a in ais if isinstance(a, str)] if isinstance(ais, list) else []


def frame(kind, obj):
    payload = json.dumps(obj, ensure_ascii=False).encode()
    return struct.pack('>IB', len(payload) + 1, KIND[kind]) + payload


def read_frame(sock):
    """(kind number, object) of the next frame; ValueError on a bad one."""
    head = _exact(sock, 5)
    length, kind = struct.unpack('>IB', head)
    if not 1 <= length <= MAX_FRAME + 1:
        raise ValueError('frame too large')
    body = _exact(sock, length - 1)
    try:
        obj = json.loads(body)
    except ValueError:
        raise ValueError('bad frame')
    if not isinstance(obj, dict):
        raise ValueError('bad frame')
    return kind, obj


def _exact(sock, n):
    out = b''
    while len(out) < n:
        chunk = sock.recv(n - len(out))
        if not chunk:
            raise ValueError('connection closed')
        out += chunk
    return out


def not_connected():
    return ValueError(T('[mirror_not_connected] 맥미니와 연결되어 있지 않습니다. 두 Mac의 AI Face 설정 → 미러링을 확인해 주세요.',
                        '[mirror_not_connected] Not linked to the sharing Mac. Check Settings → Mirroring on both Macs.'))


def forward(agent, tool, args, timeout=60):
    """Runs a KakaoTalk tool (status, chats, read, search) on the sharing Mac. -> its text.
    PermissionError / ValueError with the sharing Mac's message otherwise."""
    target = peer()
    if target is None:
        raise not_connected()
    host, port, _name = target
    call_id = next(_ids)
    deadline = time.time() + timeout
    try:
        with socket.create_connection((host, port), timeout=5) as sock:
            sock.sendall(frame('hello', dict(v=1, role='ai', device=socket.gethostname()[:100], apps=['kakao'])))
            sock.sendall(frame('ai_call', dict(id=call_id, agent=str(agent or '')[:20], tool=tool, args=args)))
            while True:
                left = deadline - time.time()
                if left <= 0:
                    raise socket.timeout()
                sock.settimeout(left)
                kind, obj = read_frame(sock)
                if kind == KIND['bye']:
                    raise not_connected()
                if kind == KIND['ai_result'] and obj.get('id') == call_id:
                    break
    except socket.timeout:
        raise ValueError(T('[kakao_unresponsive] 맥미니가 제시간에 답하지 않았습니다.',
                           '[kakao_unresponsive] The sharing Mac did not answer in time.'))
    except (OSError, ValueError) as exc:
        if isinstance(exc, ValueError) and str(exc).startswith('['):
            raise
        raise not_connected()
    status = obj.get('status')
    if status == 200:
        return str(obj.get('text') or '')
    message = str(obj.get('message') or T('맥미니에서 읽지 못했습니다.', 'The sharing Mac could not read it.'))[:2000]
    if status == 403:
        raise PermissionError(message)
    raise ValueError(message)
