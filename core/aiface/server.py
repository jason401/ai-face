"""AI Face's local server: the API behind the menu bar app (face, menu, settings window)
and the MCP server. Started by the macOS app (core/run_server.py); listens on 127.0.0.1
only, and changes need the token printed on the second line of output."""
import argparse
import base64
import datetime
import json
import os
import secrets
import signal
import threading
import urllib.parse
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from . import VERSION
from . import awake
from . import calendar_access
from . import folder_access
from . import history
from . import history_sync
from . import i18n
from .i18n import T
from . import integrations
from . import mail_access
from . import kakao_access
from . import messages_access
from . import whatsapp_access
from . import connections
from . import mirror_access
from . import transcript_access
from . import updater
from . import weather
from . import library as photo_library
from . import moods as face_modes
from . import paths
from . import stream
from .board import Device, ports

# Lets the MCP server (ai_face_mcp.py, started by each chat app) find this app.
# Kept outside ~/Documents so the MCP server can read it.
DISCOVERY = paths.DISCOVERY


def write_catalog():
    """The moods, for the MCP server's tool list (it has no copy of the mood code)."""
    catalog = [dict(id=m['id'], name_en=m['name_en'], name_ko=m['name_ko'],
                    group_en=face_modes.GROUP_EN.get(m.get('group_id'), ''),
                    hint=face_modes.HINTS.get(m['id'], ''))
               for m in face_modes.emotions()]
    paths.CATALOG.parent.mkdir(parents=True, exist_ok=True)
    temp = paths.CATALOG.with_suffix('.tmp')
    temp.write_text(json.dumps(catalog, ensure_ascii=False, indent=1))
    temp.replace(paths.CATALOG)


def _who(owner):
    return paths.AGENT_NAMES.get(owner) or T('사용자(직접)', 'the user (by hand)')


def expression_text(view, limit=10, now=None):
    """What get_expression tells the AI: the face now, recent changes, today's counts."""
    now = time.time() if now is None else now
    names = {m['id']: m['name'] for m in face_modes.emotions()}
    recent = history.recent(limit, now)
    what = view.get('name') or view.get('emotion') or view.get('kind')
    board = T('연결됨', 'connected') if view.get('board') else T('없음', 'none')
    lines = [T(f"지금 얼굴: {what} (고른 쪽: {_who(view.get('owner'))}, 보드 {board})",
               f"Now showing: {what} (chosen by {_who(view.get('owner'))}, board {board})"),
             '',
             T(f'최근 {len(recent)}번의 변화 (최신순):', f'Last {len(recent)} changes (newest first):')]
    for e in recent:
        stamp = datetime.datetime.fromtimestamp(e['t']).strftime('%m-%d %H:%M')
        lines.append(f"- {stamp} {_who(e['owner'])}: {names.get(e['emotion'], e['emotion'])} ({e['emotion']})")
    today = history.summary(datetime.date.fromtimestamp(now).isoformat(), face_modes.emotions())
    lines.append('')
    lines.append(T(f"오늘 합계 {today['total']}번:", f"Today: {today['total']} changes"))
    for owner in history.OWNERS:
        info = today['owners'][owner]
        top = ', '.join(f"{t['name']} {t['count']}" for t in info['top']) or '-'
        lines.append(T(f"- {_who(owner)}: {info['count']}번 (많이 지은 표정: {top})",
                       f"- {_who(owner)}: {info['count']} (most often: {top})"))
    return '\n'.join(lines)


def write_discovery(port, token):
    DISCOVERY.parent.mkdir(parents=True, exist_ok=True)
    temp = DISCOVERY.with_suffix('.tmp')
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as f:
        json.dump(dict(port=port, token=token, pid=os.getpid()), f)
    temp.replace(DISCOVERY)


def remove_discovery(token):
    try:
        if json.loads(DISCOVERY.read_text()).get('token') == token:
            DISCOVERY.unlink()
    except (OSError, ValueError):
        pass


def auto_connect(device, stop, interval=3, retry=30):
    """Connect a board as soon as it is plugged in. A board that fails (old firmware, port
    busy) is tried again only every `retry` seconds: opening the port can restart it."""
    failed = {}
    while not stop.wait(interval):
        if device.fd is not None or device.paused:
            continue
        found = ports()
        port = next((p for p in found if time.monotonic() - failed.get(p, -1e9) >= retry), None)
        if not port or not device.lock.acquire(blocking=False):
            continue   # busy (e.g. a firmware upload holds the lock)
        try:
            if device.fd is None and not device.paused:
                device.connect(port)
                failed.pop(port, None)
        except (OSError, ValueError, TimeoutError) as exc:
            device.close()
            failed[port] = time.monotonic()
            device.message = str(exc)
        finally:
            device.lock.release()


def watch_board(device, stop, interval=0.25):
    """Follow screens the board changed by itself (touch swipes), keep a stream alive while its
    app's lease runs (and end it after), and show a face that waited for the stream to end."""
    streamed = False
    while not stop.wait(interval):
        if device.fd is None or not device.lock.acquire(blocking=False):
            continue
        try:
            device.poll_events()
            device.stream_tick()
            device.catch_up()
            device.refresh_owner_ring()
        except OSError:
            device.close()   # unplugged: auto_connect takes over
        except (ValueError, TimeoutError) as exc:
            device.streaming = False
            device.message = str(exc)
        finally:
            device.lock.release()
        if streamed and not device.streaming:
            updater.notify_idle(device)   # an update may have waited for the stream
        streamed = device.streaming


def watch_awake(device, stop, interval=5):
    """Keep awake: end it at its deadline or on low battery (see awake.check)."""
    while not stop.wait(interval):
        try:
            reason = awake.check()
        except OSError:
            reason = ''
        if reason:
            device.message = T(f'깨어 있기를 껐습니다: {reason}', f'Keep awake turned off: {reason}')
            updater.notify_idle(device)


def expire_working(device, stop, interval=10):
    """Return to calm when an AI left a working mood on (see Device.expire_working)."""
    while not stop.wait(interval):
        if not device.lock.acquire(blocking=False):
            continue   # busy (e.g. a firmware upload)
        try:
            device.expire_working()
        except (OSError, ValueError, TimeoutError):
            pass
        finally:
            device.lock.release()


STREAM_PATHS = ('/stream/start', '/stream/frame', '/stream/keepalive', '/stream/stats', '/stream/stop')


def stream_request(device, path, headers, read):
    """One streaming request (docs/STREAMING_API.md) -> (HTTP status, reply). Start / keep
    alive / stop, or one picture: a whole raw RGB565 picture of which only the changed parts
    go to the board, or (Content-Type: image/jpeg) a whole JPEG picture passed on as it is.
    The app sends the next one after the reply. Apps name themselves in "start" and send the
    session they got back with X-Stream-Session; AI Face's own window sends none.
    The body is read before device.lock is taken, so an app that sends slowly does not hold
    up the board."""
    body = stream_body(headers, read)
    with device.lock:
        return _stream_reply(device, path, headers, body)


def stream_body(headers, read):
    """The whole body, at most one raw picture long, or None. A JPEG over stream.JPEG_MAX is
    still read whole, so the 400 reply reaches the app."""
    try:
        length = int(headers.get('Content-Length', 0))
        if not 0 <= length <= stream.FRAME_BYTES:
            return None
        body = read(length)
    except (OSError, ValueError):
        return None
    return body if len(body) == length else None   # shorter: the app went away mid-body


def _stream_reply(device, path, headers, body):
    session = headers.get('X-Stream-Session') or None
    jpeg = path == '/stream/frame' and (headers.get('Content-Type') or '').split(';')[0].strip().lower() == 'image/jpeg'
    try:
        if body is None:
            raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
        if jpeg and not body:
            raise ValueError(T('JPEG 그림이 비어 있어요.', 'The JPEG picture is empty.'))
        if path == '/stream/start':
            request = json.loads(body) if body.strip() else {}
            if not isinstance(request, dict):
                raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
            if device.fd is None and not device.paused and ports():
                try:
                    device.connect(ports()[0])
                except (OSError, ValueError, TimeoutError):
                    device.close()
            result = device.stream_start(request.get('app'), request.get('lease'))
        elif path == '/stream/frame':
            result = device.stream_jpeg_frame(body, session) if jpeg else device.stream_frame(body, session)
            # In-band latest target. No polling of calendar, mail or settings at frame rate.
            if result.get('streaming') and device.stream_app == stream.AVATAR_APP:
                result['avatar'] = device.avatar_target(time.time())
        elif path == '/stream/keepalive':
            result = device.stream_keepalive(session)
        elif path == '/stream/stats':
            return 200, device.stream_stats(session)
        else:
            device.stream_stop(session)
            result = dict(streaming=False)
        return 200, dict(result, message=device.message)
    except stream.StreamBusy as exc:
        return 409, {'message': T(f'{exc.app}이(가) 보드에 스트리밍 중이에요.', f'{exc.app} is streaming to the board.'),
                     'streaming': False, 'busy_by': exc.app}
    except (OSError, ValueError, TimeoutError) as exc:
        # A bad request (wrong picture size, a JPEG the board cannot draw, bad JSON) leaves a
        # running stream alone.
        if isinstance(exc, OSError):
            device.close()
        mine = device.streaming and (session == device.stream_session if session
                                     else device.stream_app == stream.USER_APP)
        reply = {'message': str(exc), 'streaming': mine}
        if jpeg and not isinstance(exc, OSError):   # only this picture, or no JPEG at all now
            reply['reason'] = 'jpeg_off' if isinstance(exc, stream.JpegOff) else 'bad_jpeg'
        return 400, reply


# Routes the AIs use (through the MCP server) and the feature each needs. They need the token and
# the connection's key (connections.py): a removed key is refused, and the agent comes from the key.
AI_ROUTES = {
    '/calendar/events': 'calendar', '/calendar/list': 'calendar',
    '/mail/messages': 'mail', '/mail/read': 'mail',
    '/messages/chats': 'messages', '/messages/read': 'messages', '/messages/search': 'messages',
    '/whatsapp/chats': 'whatsapp', '/whatsapp/read': 'whatsapp', '/whatsapp/search': 'whatsapp',
    '/kakao/ai_status': 'kakao', '/kakao/chats': 'kakao', '/kakao/read': 'kakao', '/kakao/search': 'kakao',
    '/folders/list': 'folders', '/folders/files': 'folders', '/folders/search': 'folders', '/folders/read': 'folders',
    '/transcripts/list': 'transcripts', '/transcripts/search': 'transcripts', '/transcripts/read': 'transcripts',
}


# /api actions the MCP server sends ('awake' only with minutes 0: release_awake all=true).
AI_ACTIONS = ('emotion', 'timer', 'mode', 'photo_show', 'firmware', 'awake_acquire', 'awake_release', 'awake')


def ai_caller(headers, agent, feature=None, mirror_ok=False):
    """The connection behind an AI's request (PermissionError when refused). mirror_ok: a KakaoTalk call
    the viewing Mac forwarded through MirrorHost; that Mac checked its own caller already."""
    if mirror_ok and headers.get('X-AIFace-Mirror') == '1' and not headers.get('X-AIFace-Key'):
        return connections.Caller(agent=agent)
    who = connections.caller(headers.get('X-AIFace-Key'), agent)
    if feature:
        who.require(feature)
    return who


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--no-browser', action='store_true')   # accepted for old launchers
    parser.parse_args()
    try:
        paths.migrate_data()   # ESP32Face -> AI Face (earlier versions)
    except OSError:
        pass
    device = Device()
    token = secrets.token_urlsafe(32)
    try:
        history_sync.initialize()
    except (OSError, ValueError):
        pass
    history.prune()
    face_modes.save_settings(language=i18n.lang())   # the MCP server speaks the app's language
    try:
        awake.startup()
    except OSError:
        pass
    try:
        write_catalog()
        integrations.refresh()   # current server file; apps registered by older versions move over
    except (OSError, ValueError):
        pass

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def reply(self, status, data, kind='application/json'):
            if isinstance(data, bytes):   # e.g. an original from the photo library
                body = data
                self.send_response(status)
                self.send_header('Content-Type', kind)
            else:
                body = (json.dumps(data, ensure_ascii=False) if kind == 'application/json' else data).encode()
                self.send_response(status)
                self.send_header('Content-Type', kind + '; charset=utf-8')
            self.send_header('Content-Length', str(len(body)))
            self.send_header('Cache-Control', 'no-store')
            self.send_header('X-Frame-Options', 'DENY')
            self.end_headers()
            self.wfile.write(body)

        def allowed(self):
            return self.headers.get('Host') == '127.0.0.1:' + str(self.server.server_port)

        def do_GET(self):
            if self.path in ('/', '/view', '/status', '/update', '/emotions', '/recent', '/awake', '/expression',
                             '/stream/info', '/mcp/usage'):
                return self.handle_get()
            self.tracked(self.handle_get)

        def do_POST(self):
            if self.path == '/install/cancel' and self.allowed() and self.headers.get('X-ESP-Token') == token:
                updater.cancel_installation()
                return self.reply(200, {})
            self.tracked(self.handle_post)

        def tracked(self, operation):
            if not updater.request_started():
                return self.reply(503, {'message': 'AI Face is installing an update. Try again shortly.'})
            try:
                operation()
            finally:
                updater.request_finished(device)

        def handle_get(self):
            if not self.allowed():
                return self.reply(403, {'error': 'Invalid host'})
            self.ai_agent = None
            feature = AI_ROUTES.get(urllib.parse.urlparse(self.path).path)
            if feature:
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                claimed = (urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).get('agent') or [None])[0]
                try:
                    self.ai_agent = ai_caller(self.headers, claimed, feature, mirror_ok=feature == 'kakao').agent
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
            if self.path == '/':
                return self.reply(200, 'AI Face ' + VERSION, 'text/plain')
            if self.path == '/emotions':
                return self.reply(200, face_modes.emotions())
            if self.path.startswith('/photo/'):
                try:   # /photo/<id>?v=<n> (the query only defeats caching)
                    data = face_modes.local_photo(int(self.path[7:].split('?')[0]))
                except ValueError:
                    data = None
                if data is None:
                    return self.reply(404, {})
                return self.reply(200, base64.b64encode(data).decode(), 'text/plain')
            if self.path == '/library':
                return self.reply(200, photo_library.listing())
            if self.path.startswith('/library/'):
                try:
                    data, kind = photo_library.read(urllib.parse.unquote(self.path[9:].split('?')[0]))
                except (OSError, ValueError):
                    return self.reply(404, {})
                return self.reply(200, data, kind)
            if self.path == '/view':   # for the menu bar face; no lock (a flash can hold it for minutes)
                if self.headers.get('X-ESP-Token') == token and 'X-Youngil-Idle' in self.headers:
                    device.set_youngil_activity(self.headers['X-Youngil-Idle'])
                # Waiting emails (their whole text) and recent sends only with the app's token.
                mail = (dict(mail_pending=mail_access.pending(), mail_sent=mail_access.notices(),
                             mail_organized=mail_access.organize_notices())
                        if self.headers.get('X-ESP-Token') == token else {})
                return self.reply(200, dict(device.view(), awake=awake.status(),
                                            install_pending=bool(updater.load_state().get("want_install")),
                                            calendar_pending=calendar_access.pending(), weather=weather.scene(),
                                            **mail, **updater.offer()))
            if self.path == '/stream/info':   # can an app stream now? No token, no lock
                return self.reply(200, device.stream_info())
            if self.path == '/status':   # for the settings window; no lock either
                return self.reply(200, dict(device.status(), version=VERSION, revision=paths.running_revision(), awake=awake.status()))
            if self.path == '/history/sync':
                return self.reply(200, history_sync.status())
            if self.path.startswith('/history'):
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                day = (query.get('day') or [time.strftime('%Y-%m-%d')])[0]
                if self.path.startswith('/history/period'):
                    kind = (query.get('kind') or ['day'])[0]
                    return self.reply(200, history.period(
                        kind, day, face_modes.emotions(),
                        source=history_sync.aggregate((query.get('device') or ['all'])[0], kind, day)))
                if self.path.startswith('/history/week'):
                    return self.reply(200, history.week(day))
                return self.reply(200, history.summary(day, face_modes.emotions()))
            if self.path == '/recent':   # the face picker's "Recent": moods picked by hand
                return self.reply(200, history.picks(5, {m['id'] for m in face_modes.emotions()}))
            if self.path.startswith('/expression'):   # for the MCP server's get_expression
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                try:
                    limit = int((query.get('limit') or ['10'])[0])
                except ValueError:
                    limit = 10
                limit = limit if 1 <= limit <= 50 else 10
                return self.reply(200, {'text': expression_text(device.view(youngil=False), limit)})
            if self.path.startswith('/calendar/'):   # calendar reads: token needed (personal data)
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                arg = lambda k: (query.get(k) or [None])[0]
                route = urllib.parse.urlparse(self.path).path
                try:
                    if route == '/calendar/status':
                        return self.reply(200, calendar_access.status())
                    if route == '/calendar/events':
                        return self.reply(200, {'text': calendar_access.events(
                            self.ai_agent, arg('start'), arg('end'), arg('q'))})
                    if route == '/calendar/list':
                        return self.reply(200, {'text': calendar_access.calendar_names(self.ai_agent)})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except ValueError as exc:
                    return self.reply(400, {'message': str(exc)})
                return self.reply(404, {})
            if self.path.startswith('/mail/'):   # mail reads: token needed (personal data)
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                arg = lambda k: (query.get(k) or [None])[0]
                route = urllib.parse.urlparse(self.path).path
                try:
                    if route == '/mail/status':
                        return self.reply(200, mail_access.status())
                    if route == '/mail/messages':
                        return self.reply(200, {'text': mail_access.messages(
                            self.ai_agent, arg('days'), arg('q'), arg('unread') == '1', arg('limit'),
                            fresh=arg('fresh') == '1', mailbox=arg('mailbox'))})
                    if route == '/mail/read':
                        return self.reply(200, {'text': mail_access.read(self.ai_agent, arg('id'))})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except ValueError as exc:
                    return self.reply(400, {'message': str(exc)})
                return self.reply(404, {})
            if self.path.startswith('/messages/'):   # Messages history: token needed (personal data)
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                arg = lambda k: (query.get(k) or [None])[0]
                route = urllib.parse.urlparse(self.path).path
                try:
                    if route == '/messages/status':
                        return self.reply(200, messages_access.status())
                    if route == '/messages/chats':
                        return self.reply(200, {'text': messages_access.chats(
                            self.ai_agent, arg('days'), arg('q'), arg('unread') == '1', arg('limit'))})
                    if route == '/messages/read':
                        return self.reply(200, {'text': messages_access.read(
                            self.ai_agent, arg('id'), arg('limit'), arg('before'))})
                    if route == '/messages/search':
                        return self.reply(200, {'text': messages_access.search(
                            self.ai_agent, arg('q'), arg('days'), arg('limit'), arg('person'))})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except ValueError as exc:
                    return self.reply(400, {'message': str(exc)})
                return self.reply(404, {})
            if self.path.startswith('/whatsapp/'):   # WhatsApp: token needed (personal data)
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                arg = lambda k: (query.get(k) or [None])[0]
                route = urllib.parse.urlparse(self.path).path
                try:
                    if route == '/whatsapp/status':
                        return self.reply(200, whatsapp_access.status())
                    if route == '/whatsapp/chats':
                        return self.reply(200, {'text': whatsapp_access.chats(
                            self.ai_agent, arg('days'), arg('q'), arg('unread') == '1', arg('limit'))})
                    if route == '/whatsapp/read':
                        return self.reply(200, {'text': whatsapp_access.read(
                            self.ai_agent, arg('id'), arg('limit'), arg('before'))})
                    if route == '/whatsapp/search':
                        return self.reply(200, {'text': whatsapp_access.search(
                            self.ai_agent, arg('q'), arg('days'), arg('limit'), arg('person'))})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except ValueError as exc:
                    return self.reply(400, {'message': str(exc)})
                return self.reply(404, {})
            if self.path.startswith('/kakao/'):   # KakaoTalk: token needed (personal data)
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                arg = lambda k: (query.get(k) or [None])[0]
                route = urllib.parse.urlparse(self.path).path
                try:
                    if route == '/kakao/status':
                        return self.reply(200, kakao_access.status())
                    if route == '/kakao/ai_status':
                        return self.reply(200, {'text': kakao_access.ai_status(self.ai_agent)})
                    if route == '/kakao/chats':
                        return self.reply(200, {'text': kakao_access.chats(self.ai_agent, arg('limit'), arg('unread') == '1')})
                    if route == '/kakao/read':
                        return self.reply(200, {'text': kakao_access.read(self.ai_agent, arg('room'), arg('limit'))})
                    if route == '/kakao/search':
                        return self.reply(200, {'text': kakao_access.search(self.ai_agent, arg('q'), arg('limit'))})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except ValueError as exc:
                    return self.reply(400, {'message': str(exc)})
                return self.reply(404, {})
            if self.path.startswith('/mirror/'):   # this Mac's mirroring choices: token needed
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                if urllib.parse.urlparse(self.path).path == '/mirror/status':
                    return self.reply(200, dict(mirror_access.settings(), state=mirror_access.state()))
                return self.reply(404, {})
            if self.path.startswith('/folders/'):   # shared folders: token needed (personal files)
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                arg = lambda k: (query.get(k) or [None])[0]
                route = urllib.parse.urlparse(self.path).path
                try:
                    if route == '/folders/status':
                        return self.reply(200, folder_access.status())
                    if route == '/folders/list':
                        return self.reply(200, {'text': folder_access.folders_text(self.ai_agent)})
                    if route == '/folders/files':
                        return self.reply(200, {'text': folder_access.files(
                            self.ai_agent, arg('folder'), arg('path'), arg('recursive') == '1')})
                    if route == '/folders/search':
                        return self.reply(200, {'text': folder_access.search(
                            self.ai_agent, arg('q'), arg('folder'), arg('content') != '0')})
                    if route == '/folders/read':
                        return self.reply(200, {'text': folder_access.read(
                            self.ai_agent, arg('folder'), arg('path'), arg('offset'), arg('first'), arg('last'))})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except (ValueError, OSError) as exc:
                    return self.reply(400, {'message': str(exc)})
                return self.reply(404, {})
            if self.path.startswith('/transcripts/'):   # meeting transcripts: token needed (personal data)
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                arg = lambda k: (query.get(k) or [None])[0]
                route = urllib.parse.urlparse(self.path).path
                try:
                    if route == '/transcripts/status':
                        return self.reply(200, transcript_access.status())
                    if route == '/transcripts/list':
                        return self.reply(200, {'text': transcript_access.listing(
                            self.ai_agent, arg('days'), arg('q'), arg('limit'))})
                    if route == '/transcripts/search':
                        return self.reply(200, {'text': transcript_access.search(
                            self.ai_agent, arg('q'), arg('limit'))})
                    if route == '/transcripts/read':
                        return self.reply(200, {'text': transcript_access.read(
                            self.ai_agent, arg('id'), arg('offset'))})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except (ValueError, OSError) as exc:
                    return self.reply(400, {'message': str(exc)})
                return self.reply(404, {})
            if self.path == '/awake':   # keep awake, for the helper and the MCP server
                return self.reply(200, {'text': awake.describe(), 'status': awake.status()})
            if self.path == '/mcp':
                return self.reply(200, dict(integrations.status(), connections=integrations.connected_apps()))
            if self.path == '/mcp/usage':
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                return self.reply(200, {c['id']: c.get('used', 0) for c in connections.load()})
            if self.path == '/mail/organize':
                # An AI marks, moves or trashes mail it saw. Not under the device lock (Mail takes seconds).
                try:
                    length = int(self.headers.get('Content-Length', 0))
                    if not 0 < length <= 65536:
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    data = json.loads(self.rfile.read(length))
                    if not isinstance(data, dict) or data.get('op') not in mail_access.ORGANIZE_OPS:
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    who = ai_caller(self.headers, data.get('agent'), 'mail_organize')
                    who.require('mail')
                    return self.reply(200, {'text': mail_access.organize(who, data['op'], data, still=who.still)})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except (ValueError, OSError) as exc:
                    return self.reply(400, {'message': str(exc)})
            if self.path == '/weather':
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                return self.reply(200, dict(weather.status(), board_supported=device.weather_supported))
            if self.path.startswith('/weather/locations?'):
                if self.headers.get('X-ESP-Token') != token:
                    return self.reply(403, {'message': 'Invalid token'})
                try:
                    query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                    return self.reply(200, {'locations': weather.locations((query.get('q') or [''])[0])})
                except (OSError, ValueError) as exc:
                    return self.reply(400, {'message': str(exc)})
            if self.path == '/update':   # automatic updates, for the settings window
                return self.reply(200, updater.status())
            if self.path == '/state':
                with device.lock:
                    return self.reply(200, device.state())
            self.reply(404, {})

        def handle_post(self):
            if not self.allowed() or self.headers.get('X-ESP-Token') != token:
                return self.reply(403, {'error': 'Invalid token'})
            if self.path == '/install/prepare':
                reason = updater.prepare_installation(device)
                return self.reply(409 if reason else 200, {'message': reason})
            if self.path == '/library':
                # Raw image bytes; the original file name comes URL-encoded in X-File-Name.
                try:
                    length = int(self.headers.get('Content-Length', 0))
                    if not 0 < length <= photo_library.MAX_BYTES:
                        raise ValueError(T('사진 파일이 비어 있거나 너무 큽니다 (최대 60MB).', 'The photo file is empty or too big (max 60 MB).'))
                    name = urllib.parse.unquote(self.headers.get('X-File-Name', ''))
                    stored = photo_library.add(name, self.rfile.read(length))
                    return self.reply(200, {'name': stored, 'library': photo_library.listing()})
                except (OSError, ValueError) as exc:
                    return self.reply(400, {'message': str(exc)})
            if self.path == '/calendar/write':
                # An AI adds / changes / deletes an event. Not under the device lock: it may
                # wait up to two minutes for the user's OK in the confirmation window.
                try:
                    length = int(self.headers.get('Content-Length', 0))
                    if not 0 < length <= 65536:
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    data = json.loads(self.rfile.read(length))
                    if not isinstance(data, dict):
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    who = ai_caller(self.headers, data.get('agent'), 'calendar_write')
                    who.require('calendar')
                    agent, op = who.agent, data.get('op')
                    # who.still: a connection removed while the confirmation waited changes nothing
                    if op == 'add':
                        text = calendar_access.add(agent, data, still=who.still)
                    elif op == 'update':
                        text = calendar_access.update(agent, data.get('id'), data, still=who.still)
                    elif op == 'delete':
                        text = calendar_access.delete(agent, data.get('id'), still=who.still)
                    else:
                        raise ValueError(T('알 수 없는 요청입니다.', 'Unknown request.'))
                    return self.reply(200, {'text': text})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except (ValueError, OSError) as exc:
                    return self.reply(400, {'message': str(exc)})
            if self.path == '/mail/write':
                # An AI opens a compose window or sends an email. Not under the device lock: it may wait
                # for the user's OK ("Ask me in AI Face") and for Mail.
                try:
                    length = int(self.headers.get('Content-Length', 0))
                    if not 0 < length <= 131072:
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    data = json.loads(self.rfile.read(length))
                    if not isinstance(data, dict) or data.get('op') not in ('compose', 'send'):
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    op = data['op']
                    who = ai_caller(self.headers, data.get('agent'), 'mail_' + op)
                    who.require('mail')
                    return self.reply(200, {'text': mail_access.write(who, op, data, still=who.still)})
                except PermissionError as exc:
                    return self.reply(403, {'message': str(exc)})
                except (ValueError, OSError) as exc:
                    return self.reply(400, {'message': str(exc)})
            if self.path == '/weather':
                try:
                    length = int(self.headers.get('Content-Length', 0))
                    if not 0 < length <= 8192: raise ValueError('Invalid request')
                    return self.reply(200, weather.save(json.loads(self.rfile.read(length))))
                except (OSError, ValueError, TypeError) as exc:
                    return self.reply(400, {'message': str(exc)})
            if self.path == '/folders':
                # The settings window or the menu adds / removes / pauses a shared folder.
                try:
                    length = int(self.headers.get('Content-Length', 0))
                    if not 0 < length <= 65536:
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    data = json.loads(self.rfile.read(length))
                    if not isinstance(data, dict):
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    return self.reply(200, folder_access.handle(data))
                except (ValueError, OSError) as exc:
                    return self.reply(400, {'message': str(exc), 'status': folder_access.status()})
            if self.path in STREAM_PATHS:
                return self.reply(*stream_request(device, self.path, self.headers, self.rfile.read))
            if self.path != '/api':
                return self.reply(404, {})
            with device.lock:
                status = 200
                quitting = False
                try:
                    length = int(self.headers.get('Content-Length', 0))
                    if not 0 < length <= 262144:   # a photo is ~154 KB as base64
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    data = json.loads(self.rfile.read(length))
                    if not isinstance(data, dict):
                        raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                    action = data.get('action')
                    # An AI's request (the MCP server sends its key; old servers only an agent): a removed
                    # key is refused, and the face / keep-awake attribution comes from the connection.
                    who = None
                    ai_request = bool(self.headers.get('X-AIFace-Key')) or (
                        action == 'emotion' and data.get('agent') not in (None, 'user')) or (
                        action in ('awake_acquire', 'awake_release') and str(data.get('id', '')).startswith('mcp:'))
                    if ai_request:
                        if action not in AI_ACTIONS or (action == 'awake' and data.get('minutes') != 0):
                            raise PermissionError('Not available to AI apps.')
                        who = ai_caller(self.headers, data.get('agent') or str(data.get('id', ''))[4:])
                        if action in ('awake_acquire', 'awake_release') or (action == 'awake' and data.get('minutes') == 0):
                            who.require('awake')
                            if not awake.ai_on():
                                raise PermissionError(T('사용자가 AI 깨어 있기 요청을 꺼 두었습니다 (설정 → AI → 깨어 있기).',
                                                        'The user turned off AI keep awake (AI Face settings → AI → Keep awake).'))
                        if action in ('awake_acquire', 'awake_release'):
                            data['id'] = 'mcp:' + who.id
                            data['label'] = who.name
                    # A board that was plugged in after the app started is picked up here.
                    if action not in ('connect', 'disconnect', 'quit', 'firmware', 'mcp_install', 'mcp_remove', 'mcp_forget',
                                      'awake_acquire', 'awake_release', 'awake_resume', 'awake_settings', 'calendar_settings',
                                      'calendar_decide', 'calendar_undo', 'mail_settings', 'mail_decide', 'mail_undo', 'messages_settings', 'whatsapp_settings', 'mcp_other', 'mcp_lift', 'kakao_settings', 'mirror_settings', 'transcript_settings', 'update_settings',
                                      'update_channel', 'update_check', 'update_install') \
                            and device.fd is None and not device.paused and ports():
                        try:
                            device.connect(ports()[0])
                        except (OSError, ValueError, TimeoutError):
                            device.close()
                    if action == 'connect':
                        device.paused = False
                        device.connect(data.get('port') or (ports()[0] if ports() else None))
                    elif action == 'emotion':
                        preset = next((m for m in face_modes.emotions() if m['id'] == data.get('id')), None)
                        if preset is None:
                            raise ValueError(T('감정을 선택해 주세요.', 'Choose a mood.'))
                        owner = who.agent if who else data.get('agent', 'user')
                        device.show_emotion(preset, owner, app_color_key=who.app_color_key if who else None,
                                            app_name=who.name if who else None)
                    elif action == 'disconnect':
                        device.close()
                        device.paused = True   # until 'connect': lets Arduino IDE use the port
                        device.message = T('USB 연결 해제 · 이제 Arduino 업로드가 가능합니다.', 'USB released. You can upload with Arduino now.')
                    elif action == 'mode':
                        device.set_mode(data.get('mode'), data.get('time'))
                    elif action == 'timer':
                        # seconds = 0 cancels; 'agent' is ignored (the ring color is the timer color).
                        device.start_timer(data.get('seconds'), data.get('color', 'blue'))
                    elif action == 'photo':
                        data_id = data.get('id')   # replace this photo (fit changed), else add
                        data = data.get('data')
                        if not isinstance(data, str):
                            raise ValueError(T('사진 데이터가 없습니다.', 'No photo data.'))
                        device.upload_photo(base64.b64decode(data, validate=True), data_id)
                    elif action == 'photo_show':
                        device.show_photo(data.get('id'))
                    elif action == 'photo_delete':
                        device.delete_photo(data.get('id'))
                    elif action == 'firmware':
                        device.flash_firmware(data.get('port') or None)
                    elif action == 'awake':
                        # minutes > 0: stay awake that long (replaces a running period); 0: off.
                        minutes = data.get('minutes', 0)
                        if minutes == 0:
                            # reason: from the app's heat / Low Power Mode watch, else the user
                            reason = {'heat': T('Mac이 뜨거워요', 'the Mac is hot'),
                                      'low_power': T('저전력 모드', 'Low Power Mode')}.get(data.get('reason'))
                            # The user's Turn off ends every lease and pauses automatic ones for an hour.
                            awake.off_all(reason or T('직접 껐어요', 'turned off by hand'), pause=not reason, force=not reason)
                            device.message = T(f'깨어 있기를 껐습니다: {reason}', f'Keep awake turned off: {reason}') \
                                if reason else T('깨어 있기를 껐습니다.', 'Keep awake is off.')
                        else:
                            awake.start(minutes)
                            device.message = T('뚜껑을 닫아도 깨어 있어요.', 'Staying awake, even with the lid closed.')
                    elif action == 'awake_acquire':
                        # A lease from a Claude Code hook, an `awake` job or an AI (MCP).
                        pid = data.get('pid')
                        held = awake.acquire(data.get('id'), data.get('minutes'), data.get('label', ''),
                                             pid=pid if type(pid) is int else None, auto=bool(data.get('auto')))
                        if not held:
                            raise ValueError(T('사용자가 자동 깨어 있기를 잠시 멈췄습니다.',
                                               'The user paused automatic keep awake for now.'))
                    elif action == 'awake_release':
                        awake.release(data.get('id'))
                    elif action == 'awake_resume':
                        awake.resume_auto()
                    elif action == 'awake_settings':   # AI access switch and which AIs may ask (settings window)
                        if 'on' not in data and 'apps' not in data:
                            raise ValueError(T('잘못된 요청입니다.', 'Bad request.'))
                        if 'on' in data:
                            awake.save_ai_on(data.get('on'))
                        if 'apps' in data:
                            awake.save_agents(data.get('apps'))
                    elif action == 'calendar_settings':
                        calendar_access.save(data.get('changes'))
                    elif action == 'mail_settings':
                        mail_access.save(data.get('changes'))
                    elif action == 'messages_settings':
                        messages_access.save(data.get('changes'))
                    elif action == 'whatsapp_settings':
                        whatsapp_access.save(data.get('changes'))
                    elif action == 'kakao_settings':
                        kakao_access.save(data.get('changes'))
                    elif action == 'mirror_settings':
                        mirror_access.save(data.get('changes'))
                    elif action == 'transcript_settings':
                        transcript_access.save(data.get('changes'))
                    elif action == 'update_settings':
                        updater.set_enabled(data.get('enabled'))
                    elif action == 'update_channel':   # Stable / Beta (main), then look right away
                        updater.set_channel(data.get('channel'))
                        threading.Thread(target=updater.check, args=(device, True), daemon=True).start()
                    elif action == 'update_check':   # "Check now": only looks for a new version
                        threading.Thread(target=updater.check, args=(device, True), daemon=True).start()
                    elif action == 'update_install':   # "Update now": tests, builds, installs (minutes)
                        threading.Thread(target=updater.request_install, args=(device,), daemon=True).start()
                    elif action == 'calendar_decide':
                        calendar_access.decide(data.get('id'), data.get('allow'))
                    elif action == 'mail_decide':
                        mail_access.decide(data.get('id'), data.get('allow'))
                    elif action == 'mail_undo':   # the settings window's Undo (the app's token; never an AI action)
                        mail_access.undo_organized(data.get('id'))
                        device.message = T('메일 정리를 되돌렸습니다.', 'Mail change undone.')
                    elif action == 'calendar_undo':
                        calendar_access.undo(data.get('n'))
                        device.message = T('변경을 되돌렸습니다.', 'Undone.')
                    elif action == 'awake_setup':
                        awake.open_setup(remove=data.get('remove') is True)
                        device.message = T('터미널에서 설정을 마쳐 주세요.', 'Finish the setup in Terminal.')
                    elif action == 'history_sync_settings':
                        history_sync.configure(data.get('enabled'), data.get('import_existing', True))
                    elif action == 'history_sync_now':
                        history_sync.request()
                    elif action == 'history_clear':
                        n = history.clear()
                        device.message = T(f'기록 {n}개를 지웠습니다.', f'Deleted {n} history entries.')
                    elif action == 'library_delete':
                        photo_library.delete(data.get('name'))
                        device.message = T('보관함에서 사진을 지웠습니다.', 'Removed from the photo library.')
                    elif action == 'library_open':
                        photo_library.open_in_finder()
                        device.message = T('Finder에서 사진 보관함을 열었습니다.', 'Opened the photo library in Finder.')
                    elif action == 'saver':
                        device.set_saver(data.get('saver'))
                    elif action == 'style':
                        device.set_style(data.get('mono'))
                    elif action == 'clock_style':
                        device.set_clock_style(data.get('style'))
                    elif action == 'light':
                        device.set_light(data.get('light'))
                    elif action == 'mcp_install':
                        target = data.get('target')
                        integrations.install(target)
                        if target == 'claude_code_awake':
                            device.message = T('Claude Code 깨어 있기 훅을 등록했습니다.', 'Installed the Claude Code keep-awake hook.')
                        else:
                            device.message = T('등록했습니다. 해당 앱 줄의 안내를 따르세요.',
                                               'Registered. Follow the instructions on the app’s row.')
                    elif action == 'mcp_other':   # "Connect another app…": the entry is copied by the app
                        self.reply(200, integrations.connect_other(str(data.get('name') or '')[:60]))
                        return
                    elif action == 'mcp_lift':   # the user lifts a connection's old per-AI limits
                        integrations.lift_limits(str(data.get('id') or ''))
                    elif action == 'mcp_forget':   # remove one connection (e.g. "another app") by its id
                        connections.remove(cid=str(data.get('id') or ''))
                        awake.release('mcp:' + str(data.get('id') or ''))   # its keep-awake request ends too
                    elif action == 'mcp_remove':
                        target = data.get('target')
                        gone = connections.by_app(target)
                        integrations.remove(target)
                        if gone:
                            awake.release('mcp:' + gone['id'])
                        if target == 'claude_code_awake':
                            device.message = T('Claude Code 깨어 있기 훅을 해제했습니다.', 'Removed the Claude Code keep-awake hook.')
                        else:
                            device.message = T('연결을 해제했습니다. 해당 앱의 다음 요청부터 거절합니다.',
                                               'Disconnected. AI Face will refuse that app’s next request.')
                    elif action == 'quit':
                        device.close()
                        device.message = T('종료되었습니다.', 'Stopped.')
                        quitting = True
                    else:
                        raise ValueError(T('알 수 없는 요청입니다.', 'Unknown request.'))
                except PermissionError as exc:
                    status = 403
                    device.message = str(exc)
                except (OSError, ValueError, TypeError) as exc:
                    status = 400
                    if isinstance(exc, OSError):
                        device.close()
                    device.message = str(exc)
                self.reply(status, device.state())
                if quitting:
                    threading.Thread(target=self.server.shutdown, daemon=True).start()

    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    print('http://127.0.0.1:' + str(server.server_port), flush=True)
    print(token, flush=True)   # read by the menu bar app (POST requests need it)
    write_discovery(server.server_port, token)
    stop = threading.Event()
    threading.Thread(target=auto_connect, args=(device, stop), daemon=True).start()
    threading.Thread(target=expire_working, args=(device, stop), daemon=True).start()
    threading.Thread(target=watch_awake, args=(device, stop), daemon=True).start()
    threading.Thread(target=watch_board, args=(device, stop), daemon=True).start()
    threading.Thread(target=updater.watch, args=(device, stop), daemon=True).start()
    threading.Thread(target=weather.watch, args=(device, stop), daemon=True).start()
    threading.Thread(target=history_sync.watch, args=(stop,), daemon=True).start()
    threading.Thread(target=mail_access.watch, args=(stop,), daemon=True).start()
    # The app stops the server with SIGTERM: run the cleanup below (keep awake off) then too.
    def terminated(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, terminated)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        stop.set()
        history_sync.shutdown()
        try:
            awake.stop(T('AI Face를 종료했어요', 'AI Face quit'))
        except OSError:
            pass
        with device.lock:
            device.close()
        server.server_close()
        remove_discovery(token)


if __name__ == '__main__':
    main()
