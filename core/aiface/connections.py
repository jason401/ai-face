"""Connected apps: one key per AI app connection, like Google's "connected apps".

AI Face decides what is connected, what the AIs may see (each feature's switch and choices) and the
rules no AI can break (no sending, only AI-made events change, ...). Which AI may use which tool is
decided in each AI app (always allow / ask / block per tool), the way Notion and Google MCP servers
work. So every connection gets the same tools; what tells connections apart is their key.

Connect writes a new random key into that app's MCP entry (env AIFACE_KEY). The MCP server sends it with every request and the app's
server checks it: Disconnect removes the key, so that app is refused from its next request on, even
if its server process keeps running. Only a hash of each key is kept here (connections.json).

Old limits: before keys, AI Face itself allowed each AI per feature (settings 'apps', e.g. GPT could not
read mail). When an app is moved to a key, its old limits are written into that app's own tool rules
where AI Face can write and read them back (Codex config.toml, Claude Code settings.json); for the other
apps (Claude desktop, AI Illuminati, other apps) AI Face keeps applying the old limits to that connection
('limits_kept') until the user lifts them. Requests without a key (servers started before the update)
keep the old per-AI limits, and are refused once every connection has used its key (keys made for pasting
into another app do not count). Standard library only.
"""
import hashlib
import hmac
import json
import os
import secrets
import threading
import time

from . import moods as settings_store
from . import paths

FILE = 'connections.json'
AGENTS = ('claude', 'gpt', 'other')   # the AI kind: ring color and logs ('other': any other MCP app)
# Connect buttons: target -> (name shown, the AI kind). Any other app connects through "Connect another app…".
APPS = {'claude': ('Claude desktop', 'claude'), 'codex': ('Codex', 'gpt'), 'claude_code': ('Claude Code', 'claude'),
        'illuminati': ('AI Illuminati', 'other')}   # any model answers in it: the 'other' kind
# Every feature an AI may be kept from, and its MCP tools (the app-side rules name tools).
TOOLS = {
    'calendar': ('calendar_events', 'calendar_list'),
    'calendar_write': ('calendar_add_event', 'calendar_update_event', 'calendar_delete_event'),
    'mail': ('mail_messages', 'mail_read'),
    'messages': ('messages_chats', 'messages_read', 'messages_search'),
    'kakao': ('kakao_status', 'kakao_chats', 'kakao_read', 'kakao_search'),
    'whatsapp': ('whatsapp_chats', 'whatsapp_read', 'whatsapp_search'),
    'folders': ('folders_list', 'folder_files', 'folder_search', 'folder_read'),
    'transcripts': ('transcripts_list', 'transcript_search', 'transcript_read'),
    'awake': ('keep_awake', 'release_awake', 'awake_status'),
}
FEATURES = tuple(TOOLS)
# Tools that change only the face: the app-side rule is "always allow".
FACE_TOOLS = ('set_expression', 'get_expression', 'start_timer', 'cancel_timer', 'show_photo', 'show_clock')
# Tools the app should ask about every time (AI Face itself does not ask).
ASK_TOOLS = ('update_firmware', 'keep_awake', 'mail_send', 'mail_mark', 'mail_move', 'mail_trash')
TOUCH_EVERY = 60          # seconds between 'used' updates of one connection
_lock = threading.Lock()
_touched = {}


class Refused(PermissionError):
    """The request's key is unknown (the app was disconnected), or it has none and keys are required."""


def path():
    return paths.DATA / FILE


def _hash(key):
    return hashlib.sha256(str(key).encode()).hexdigest()


def load():
    try:
        data = json.loads(path().read_text())
    except (OSError, ValueError):
        return []
    items = data.get('connections') if isinstance(data, dict) else None
    return [c for c in items if isinstance(c, dict) and isinstance(c.get('id'), str)
            and isinstance(c.get('hash'), str)] if isinstance(items, list) else []


def _save(items):
    target = path()
    target.parent.mkdir(parents=True, exist_ok=True)
    temp = target.with_name(target.name + '.tmp')
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as f:
        json.dump({'connections': items}, f, ensure_ascii=False, indent=1)
    temp.replace(target)


def by_app(app):
    return next((c for c in load() if c.get('app') == app), None)


def create(app, limits=(), kept=False, name=None, agent=None, pasted=False):
    """A new connection for app (replacing that app's old one). -> (record, key). The key is shown
    only here: it goes into the app's MCP entry and only its hash is kept. pasted: made by "Connect
    another app…" for the user to paste; no server of that app ran before it, so it never keeps the
    old path open."""
    default_name, default_agent = APPS.get(app, ('Other app', 'other'))
    key = secrets.token_urlsafe(32)
    record = dict(id='k' + secrets.token_hex(16 if app == 'other' else 4),
                  app=app, name=str(name or default_name)[:60],
                  agent=agent if agent in AGENTS else default_agent, hash=_hash(key), created=int(time.time()),
                  used=0, limits=sorted(f for f in set(limits) if f in FEATURES), limits_kept=bool(kept and limits),
                  pasted=bool(pasted))
    with _lock:
        items = [c for c in load() if app == 'other' or c.get('app') != app]
        items.append(record)
        _save(items)
    return record, key


def update(cid, **fields):
    with _lock:
        items = load()
        for c in items:
            if c['id'] == cid:
                c.update({k: v for k, v in fields.items() if k in ('limits_kept', 'name', 'rules')})
                if not c.get('limits'):
                    c['limits_kept'] = False
        _save(items)


def restore(record):
    """Put back a connection replaced by a Connect that failed (its key is still in the app's entry)."""
    with _lock:
        items = [c for c in load() if c['id'] != record['id']]
        items.append(record)
        _save(items)


def remove(app=None, cid=None):
    """Forget the connection(s): their keys stop working right away."""
    with _lock:
        items = load()
        kept = [c for c in items if not ((app and c.get('app') == app) or (cid and c['id'] == cid))]
        if len(kept) != len(items):
            _save(kept)
    return len(items) - len(kept)


def find(key):
    if not isinstance(key, str) or not key:
        return None
    digest = _hash(key)
    return next((c for c in load() if hmac.compare_digest(c['hash'], digest)), None)


def touch(record, now=None):
    """Note that this connection used its key (shown as "last used"; closes the old path once all did)."""
    now = time.time() if now is None else now
    if record.get('used') and now - _touched.get(record['id'], 0) < TOUCH_EVERY:
        return
    _touched[record['id']] = now
    with _lock:
        items = load()
        for c in items:
            if c['id'] == record['id']:
                c['used'] = int(now)
        _save(items)


def adopt():
    """Connections an earlier version made for an app that has no Connect button now, or with an AI kind
    that is gone, become "other app" connections: same key, name and limits, so they keep working. Other
    apps connected before they had their own ring color ('gpt', the old default) get it too. Connections
    of earlier versions without 'pasted': the "other" ones were made by "Connect another app…"."""
    with _lock:
        items = load()
        changed = False
        for c in items:
            app, agent = c.get('app'), c.get('agent')
            if 'pasted' not in c:
                c['pasted'] = app == 'other'
                changed = True
            if app not in APPS and app != 'other' or agent not in AGENTS or (app, agent) == ('other', 'gpt'):
                c['app'] = app if app in APPS else 'other'
                c['agent'] = APPS[app][1] if app in APPS else 'other'
                changed = True
        if changed:
            _save(items)
    return changed


def old_path_open(items=None):
    """Requests without a key are still taken (with the old per-AI limits) while some connection has
    not used its key yet: its app runs a server started before the update. A key made for pasting
    does not count: nobody may have pasted it, and that app had no server before."""
    items = load() if items is None else items
    # Keep this rule in sync with the standalone MCP shim's connection().
    return any(not c.get('used') and not c.get('pasted', c.get('app') == 'other') for c in items)


def old_limits(agent, settings=None):
    """What the per-AI switches of earlier versions kept this AI from (their defaults included):
    reading was Claude only, calendar writing no AI, KakaoTalk Claude only, keep awake every AI."""
    data = settings_store.load_settings() if settings is None else settings
    data = data if isinstance(data, dict) else {}

    def apps(section, key='apps'):
        value = (data.get(section) or {}).get(key) if isinstance(data.get(section), dict) else None
        return value if isinstance(value, dict) else {}

    blocked = set()
    viewing = (data.get('mirror') or {}).get('role') == 'view' if isinstance(data.get('mirror'), dict) else False
    for feature, section in (('calendar', 'calendar'), ('mail', 'mail'), ('messages', 'messages'),
                             ('kakao', 'kakao'), ('folders', 'folders'), ('transcripts', 'transcripts')):
        if feature == 'kakao' and viewing:
            continue   # a viewing Mac: the sharing Mac decides which AIs may read KakaoTalk
        if apps(section).get(agent, agent == 'claude') is not True:
            blocked.add(feature)
    if apps('calendar', 'write_apps').get(agent, False) is not True:
        blocked.add('calendar_write')
    if apps('awake').get(agent, True) is False:
        blocked.add('awake')
    return blocked


def agent_of(name):
    """The AI kind a request without a key claims. An unknown name (e.g. a kind of an earlier version) is
    'other', which had no old permissions: it never inherits GPT's."""
    name = str(name or '').strip().lower()
    if name in ('claude', 'gpt'):
        return name
    return 'gpt' if name in ('chatgpt', 'codex', 'openai') else 'other'


class Caller:
    """Who sent a request: a connection (by key) or an old server without a key."""

    def __init__(self, record=None, agent=None, blocked=()):
        self.record = record
        self.agent = (record.get('agent') if record.get('agent') in AGENTS else 'other') if record else agent_of(agent)
        self.id = record['id'] if record else self.agent
        self.name = record['name'] if record else paths.AGENT_NAMES.get(self.agent, self.agent)
        self.blocked = set(blocked)

    @property
    def app_color_key(self):
        if not self.record:
            return None
        app = self.record.get('app')
        # A Connect button keeps the same preference when its connection key is replaced.
        return app if app in APPS else self.id

    def require(self, feature):
        if feature in self.blocked:
            raise PermissionError(
                'This app is not allowed to use that in AI Face (old limit kept for this connection; '
                'the user can lift it in AI Face settings → AI → Connected apps).' if self.record else
                'This AI is not allowed to use that in AI Face. Restart the AI app so it uses its new connection.')

    def still(self):
        """Raises if the connection was removed meanwhile (e.g. while a confirmation waited)."""
        if self.record and not any(c['id'] == self.record['id'] for c in load()):
            raise Refused(REMOVED)


REMOVED = ('This app was disconnected from AI Face. Connect it again in AI Face settings → AI → Connected apps.')
NO_KEY = ('This AI app connects to AI Face without its key. Connect it again in AI Face settings → AI → '
          'Connected apps and follow the instructions on its row.')


def caller(key, agent=None):
    """The Caller of a request with this key (header X-AIFace-Key) and claimed agent. Raises Refused."""
    if key:
        record = find(key)
        if record is None:
            raise Refused(REMOVED)
        touch(record)
        return Caller(record, blocked=record.get('limits') or () if record.get('limits_kept') else ())
    if not old_path_open():
        raise Refused(NO_KEY)
    who = agent_of(agent)
    return Caller(agent=who, blocked=old_limits(who) | {'whatsapp', 'mail_compose', 'mail_send', 'mail_organize'})   # new features only with a key


def public(record):
    """A connection for the settings window (never the hash)."""
    return {k: record.get(k) for k in ('id', 'app', 'name', 'agent', 'created', 'used', 'limits', 'limits_kept')}
