"""Expression log: every face change (when, who chose it, which mood), one JSON line per
change in a file per day, and summaries for the app's History tab and the get_expression
MCP tool. Only the mood is kept, never anything from the conversation.
Python standard library only."""
import datetime
import functools
import math
import threading
import json
import os
import re
import time
from collections import Counter

from . import connections, paths

OTHER = 'other'   # group of a mood that is not in the catalog any more

FOLDER = paths.DATA / 'history'
OWNERS = ('claude', 'gpt', 'other', 'user')
REGISTRATION_ID = re.compile(r'k(?:[0-9a-f]{8}|[0-9a-f]{32})')
LEGACY_ILLUMINATI = ('illuminati', 'ai_illuminati', 'ai-illuminati')
KEEP_DAYS = 400
LOCK = threading.RLock()


def locked(fn):
    @functools.wraps(fn)
    def run(*args, **kwargs):
        with LOCK:
            return fn(*args, **kwargs)
    return run


def _day(t):
    return datetime.date.fromtimestamp(t).isoformat()


def _file(day):
    return FOLDER / f'{day}.jsonl'


@locked
def record(owner, emotion, now=None, *, app=None, app_name=None):
    """Append one face change. Never raises: the log is a nice-to-have."""
    now = time.time() if now is None else now
    if owner not in OWNERS or not isinstance(emotion, str) or not emotion:
        return
    try:
        FOLDER.mkdir(parents=True, exist_ok=True)
        from . import history_sync
        entry = dict(t=round(now, 1), owner=owner, emotion=emotion)
        if app in connections.APPS or app and REGISTRATION_ID.fullmatch(app):
            entry['app'] = app
            if app not in connections.APPS and app_name:
                entry['app_name'] = app_name
        if device := history_sync.device_id():
            entry['device'] = device
        line = json.dumps(entry, ensure_ascii=False)
        with open(_file(_day(now)), 'a') as f:
            f.write(line + '\n')
    except OSError:
        pass


def events(day):
    """[{t, owner, emotion}] of one day ('YYYY-MM-DD'), oldest first."""
    try:
        datetime.date.fromisoformat(day)
        lines = _file(day).read_text().splitlines()
    except (OSError, ValueError, TypeError):
        return []
    return decode_events('\n'.join(lines))


def decode_events(text):
    out = []
    for line in text.splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if (isinstance(e, dict) and isinstance(e.get('owner'), str)
                and isinstance(e.get('emotion'), str)
                and type(e.get('t')) in (int, float) and math.isfinite(e['t'])):
            try:
                _day(e['t'])
            except (ValueError, OverflowError, OSError):
                continue
            out.append(_normalize_owner(e))
    return out


def read_events(path):
    return decode_events(path.read_text())


def _normalize_owner(event):
    owner = event['owner']
    if owner in OWNERS:
        return event
    # Preserve the explicit source before converting older owners for the group-based API.
    event = dict(event, owner='other')
    if owner in LEGACY_ILLUMINATI:
        event.setdefault('app', 'illuminati')
    return event

@locked
def assign_legacy(device):
    from .history_sync import atomic
    for path in FOLDER.glob('*.jsonl'):
        rows = read_events(path)
        changed = False
        for row in rows:
            if 'device' not in row:
                row['device'] = device
                changed = True
        if changed:
            atomic(path, ''.join(json.dumps(e, ensure_ascii=False) + '\n' for e in rows).encode())


def recent(n=20, now=None):
    """The last n changes, newest first (looks back up to a week)."""
    now = time.time() if now is None else now
    out = []
    for back in range(8):
        day = _day(now - back * 86400)
        out.extend(reversed(events(day)))
        if len(out) >= n:
            break
    return out[:n]


def picks(n=5, known=None, now=None, days=60):
    """Moods the user picked by hand, newest first, each once (the face picker's "Recent" list).
    AI choices are left out: they would fill the list with working moods. known: ids still
    in the catalog."""
    now = time.time() if now is None else now
    out = []
    for back in range(days):
        for e in reversed(events(_day(now - back * 86400))):
            mood = e['emotion']
            if e['owner'] == 'user' and mood not in out and (known is None or mood in known):
                out.append(mood)
                if len(out) >= n:
                    return out
    return out


def _stats(events, info):
    counts = Counter(e['emotion'] for e in events)
    groups = Counter()
    for mood, count in counts.items():
        groups[info.get(mood, {}).get('group_id', OTHER)] += count
    top = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))[:3]
    return dict(count=len(events),
                top=[dict(id=k, name=info.get(k, {}).get('name', k), count=v) for k, v in top],
                groups=dict(groups))


def _owners(list_, info):
    return {owner: _stats([e for e in list_ if e['owner'] == owner], info) for owner in OWNERS}


def _app(event):
    """Use only explicit attribution. The generic groups cannot identify a particular app."""
    for key in ('app', 'app_color_key'):
        app = event.get(key)
        if isinstance(app, str):
            if app in LEGACY_ILLUMINATI:
                return 'illuminati'
            if app in connections.APPS or REGISTRATION_ID.fullmatch(app):
                return app
    return {'claude': 'claude_legacy', 'gpt': 'gpt', 'user': 'user'}.get(event['owner'], 'other')


def _apps(events, info):
    grouped = {}
    for event in events:
        grouped.setdefault(_app(event), []).append(event)
    result = {}
    for app, rows in grouped.items():
        stats = _stats(rows, info)
        if REGISTRATION_ID.fullmatch(app):
            name = next((e['app_name'] for e in reversed(rows) if isinstance(e.get('app_name'), str)
                         and e['app_name']), None)
            if name:
                stats['name'] = name[:60]
        result[app] = stats
    return result


def _timeline(list_, info):
    return [dict(t=e['t'], owner=e['owner'], app=_app(e), emotion=e['emotion'],
                 name=info.get(e['emotion'], {}).get('name', e['emotion']),
                 group=info.get(e['emotion'], {}).get('group_id', OTHER)) for e in list_]


def summary(day, moods):
    """Counts for one day. moods: [{id, name, group}] (the catalog) for names and groups."""
    info = {m['id']: m for m in moods}
    list_ = events(day)
    return dict(day=day, total=len(list_), owners=_owners(list_, info), timeline=_timeline(list_, info))


KINDS = ('day', 'week', 'month', 'year')


def period_range(kind, day):
    """First and last date of the day, week (Monday to Sunday), month or year holding <day>."""
    try:
        d = datetime.date.fromisoformat(day)
    except (ValueError, TypeError):
        d = datetime.date.today()
    if kind == 'week':
        start = d - datetime.timedelta(days=d.weekday())
        return start, start + datetime.timedelta(days=6)
    if kind == 'month':
        start = d.replace(day=1)
        following = (start + datetime.timedelta(days=32)).replace(day=1)
        return start, following - datetime.timedelta(days=1)
    if kind == 'year':
        return datetime.date(d.year, 1, 1), datetime.date(d.year, 12, 31)
    return d, d


def period(kind, day, moods, source=None):
    """Counts for the day, week, month or year holding <day>, plus what its chart needs:
    day -> timeline (every change); week -> rows per day, each with its changes' times;
    month -> rows per day with counts per owner; year -> rows per month with counts."""
    kind = kind if kind in KINDS else 'day'
    info = {m['id']: m for m in moods}
    start, end = period_range(kind, day)
    last = min(end, datetime.date.today())
    days = {}
    grouped = None
    if source is not None:
        grouped = {}
        for e in source:
            key = _day(e['t'])
            grouped.setdefault(key, []).append(_normalize_owner(e))
    d = start
    while d <= last:
        days[d.isoformat()] = events(d.isoformat()) if grouped is None else grouped.get(d.isoformat(), [])
        d += datetime.timedelta(days=1)
    every = [e for list_ in days.values() for e in list_]

    def counts(list_):
        owners = Counter(e['owner'] for e in list_)
        return dict({owner: owners[owner] for owner in OWNERS},
                    app_counts=dict(Counter(_app(e) for e in list_)))

    rows = []
    if kind == 'week':
        for back in range(7):
            key = (start + datetime.timedelta(days=back)).isoformat()
            rows.append(dict(day=key, timeline=[dict(t=e['t'], owner=e['owner'], app=_app(e))
                                                for e in days.get(key, [])]))
    elif kind == 'month':
        d = start
        while d <= end:
            rows.append(dict(day=d.isoformat(), **counts(days.get(d.isoformat(), []))))
            d += datetime.timedelta(days=1)
    elif kind == 'year':
        for month in range(1, 13):
            prefix = f'{start.year:04d}-{month:02d}'
            rows.append(dict(day=prefix, **counts([e for k, list_ in days.items() if k.startswith(prefix) for e in list_])))
    return dict(kind=kind, start=start.isoformat(), end=end.isoformat(), total=len(every),
                owners=_owners(every, info), apps=_apps(every, info),
                timeline=_timeline(every, info) if kind == 'day' else [], rows=rows)


def week(day):
    """Changes per owner for the 7 days ending on <day>: [{day, claude, gpt, user}]."""
    try:
        end = datetime.date.fromisoformat(day)
    except (ValueError, TypeError):
        end = datetime.date.today()
    out = []
    for back in range(6, -1, -1):
        d = (end - datetime.timedelta(days=back)).isoformat()
        list_ = events(d)
        row = dict(day=d)
        for owner in OWNERS:
            row[owner] = sum(1 for e in list_ if e['owner'] == owner)
        out.append(row)
    return out


@locked
def clear():
    """Delete this Mac's records; preserve migrated records owned by another Mac."""
    from .history_sync import device_id, atomic, request
    mine = device_id()
    removed = 0
    for path in FOLDER.glob('*.jsonl'):
        rows = read_events(path)
        keep = [e for e in rows if e.get('device') and e.get('device') != mine]
        removed += len(rows) - len(keep)
        if keep:
            atomic(path, ''.join(json.dumps(e, ensure_ascii=False) + '\n' for e in keep).encode())
        else:
            path.unlink(missing_ok=True)
    request()
    return removed


@locked
def prune(now=None):
    """Remove day files older than KEEP_DAYS."""
    now = time.time() if now is None else now
    cutoff = _day(now - KEEP_DAYS * 86400)
    try:
        for name in os.listdir(FOLDER):
            if name.endswith('.jsonl') and name[:-6] < cutoff:
                (FOLDER / name).unlink()
    except OSError:
        pass
