"""Connect AI apps to the AI Face MCP server ("ai-face"): Claude desktop, Codex, Claude Code
and AI Illuminati.

The MCP server is one small file (core/ai_face_mcp.py) that only forwards requests to the
running app. It is copied to ~/Library/Application Support/AI Face, because macOS does not
let the chat apps start a program stored in ~/Documents. Only AI Face's own entry in each
app's settings is touched (plus the "esp32-face" entry of older versions, which is
replaced), and the settings file is backed up first.

Every Connect makes a new connection key (connections.py) and writes it into the app's entry;
Disconnect removes the key, so the app is refused from its next request on. Where AI Face can write
and read back the app's own tool rules (Codex, Claude Code), it also writes them: face tools always
allowed, firmware update and keep awake asked, calendar changes allowed (AI Face asks itself), and
the connection's old per-AI limits blocked. Python standard library only.
"""
import json
import os
import re
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

from . import connections
from . import paths
from .i18n import T

NAME = 'ai-face'
OLD_NAMES = ('esp32-face',)   # earlier versions registered under this name
PYTHON = '/usr/bin/python3'
SERVER_FILE = 'ai_face_mcp.py'
HELPER_FILE = 'ai_face_awake.py'   # keep awake: Claude Code hooks and the `awake` command
# Files of earlier versions in the data folder (the server used to be a copy of the package).
OLD_FILES = ['esp32_mcp.py', 'source.json', 'face_modes.py', 'esp_display.py', 'flasher.py',
             'photo_library.py', 'controller.html']


def runtime():
    return paths.DATA


def server_path():
    return runtime() / SERVER_FILE


def helper_path():
    return runtime() / HELPER_FILE


def claude_code_settings():
    return Path.home() / '.claude' / 'settings.json'


def claude_config():
    return Path.home() / 'Library' / 'Application Support' / 'Claude' / 'claude_desktop_config.json'


def codex_config():
    return Path.home() / '.codex' / 'config.toml'


def illuminati_data():
    return Path.home() / 'Library' / 'Application Support' / 'AI Illuminati'


def illuminati_config():
    return illuminati_data() / 'mcp.json'


def illuminati_available():
    return Path('/Applications/AI Illuminati.app').is_dir() or illuminati_data().is_dir()


def _backup(path):
    if path.exists():
        backup = path.with_name(path.name + time.strftime('.backup-%Y%m%d-%H%M%S'))
        info = path.stat()
        # 0600 before anything is written: it may hold an (older) connection key
        fd = os.open(backup, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, 'wb') as f:
            os.fchmod(f.fileno(), 0o600)   # also when a backup of the same second existed
            f.write(path.read_bytes())
        os.utime(backup, ns=(info.st_atime_ns, info.st_mtime_ns))
        return backup
    return None


def _write(path, text, private=False):
    """Replace path with text in one step: a temp file of its own (two writers never share one) in
    the same folder, flushed to disk, then renamed over it. private: only the user may read it
    (0600; files holding a connection key), else the file keeps its mode (new files 0644)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    if private:
        mode = 0o600
    else:
        try:
            mode = path.stat().st_mode & 0o777
        except OSError:
            mode = 0o644
    fd, temp = tempfile.mkstemp(dir=str(path.parent), prefix='.' + path.name + '.', suffix='.tmp')
    try:
        with os.fdopen(fd, 'w') as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(temp, mode)
        os.replace(temp, path)
    except BaseException:
        try:
            os.unlink(temp)
        except OSError:
            pass
        raise


def key_files():
    """The apps' settings files AI Face writes a connection key into."""
    return (claude_config(), codex_config(), illuminati_config())


def protect_key_files():
    """Make the key files written by earlier versions (0644) readable only by the user. Only files
    that hold an AI Face key are touched; their contents are not."""
    for path in key_files():
        try:
            if path.stat().st_mode & 0o077 and 'AIFACE_KEY' in path.read_text():
                os.chmod(path, 0o600)
        except (OSError, ValueError):
            pass


def _key_ok(app, key):
    record = connections.find(key)
    return record is not None and record.get('app') == app


def _tool_rules(limits):
    """(always allowed, asked, blocked) tool names for a connection with these old limits."""
    blocked = sorted(t for f in limits for t in connections.TOOLS.get(f, ()))
    allow = [t for t in connections.FACE_TOOLS + connections.TOOLS['calendar_write'] if t not in blocked]
    ask = [t for t in connections.ASK_TOOLS if t not in blocked]
    return allow, ask, blocked


# ---------------------------------------------------------------------------
# The server file
# ---------------------------------------------------------------------------
def install_server():
    """Copy the MCP server and the keep-awake helper next to the app's data (chat apps and
    hooks may not run programs from ~/Documents), and remove older server files."""
    runtime().mkdir(parents=True, exist_ok=True)
    for name in (SERVER_FILE, HELPER_FILE):
        source = paths.PACKAGE.parent / name
        if not source.is_file():
            raise ValueError(T(f'{name} 파일을 찾지 못했습니다.', f'{name} is missing.'))
        temp = runtime() / (name + '.tmp')
        shutil.copyfile(source, temp)
        temp.replace(runtime() / name)
    remove_old_files()


def install_helper():
    """The keep-awake helper (used by the `awake` command and the Claude Code hooks) is kept
    current on every start, whether or not an AI app is connected."""
    runtime().mkdir(parents=True, exist_ok=True)
    temp = runtime() / (HELPER_FILE + '.tmp')
    shutil.copyfile(paths.PACKAGE.parent / HELPER_FILE, temp)
    temp.replace(helper_path())


def remove_old_files():
    shutil.rmtree(runtime() / 'aiface', ignore_errors=True)
    for name in OLD_FILES:
        (runtime() / name).unlink(missing_ok=True)


def remove_server():
    """Server files only: settings, photos and history in the same folder are kept."""
    server_path().unlink(missing_ok=True)
    if hooks_status() == 'off':   # the hooks still use the helper otherwise
        helper_path().unlink(missing_ok=True)
    remove_old_files()


# ---------------------------------------------------------------------------
# Claude desktop: JSON, mcpServers.<name>
# ---------------------------------------------------------------------------
def _claude_entry(key):
    # AIFACE_AGENT: the AI it serves (Claude: orange ring); AIFACE_KEY: this connection's key.
    return {'command': PYTHON, 'args': [str(server_path())], 'env': {'AIFACE_AGENT': 'claude', 'AIFACE_KEY': key}}


def _entry_key(entry):
    env = entry.get('env') if isinstance(entry, dict) else None
    return env.get('AIFACE_KEY') if isinstance(env, dict) else None


def _claude_load():
    path = claude_config()
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text() or '{}')
    except ValueError:
        raise ValueError(T(f'Claude 설정 파일 형식이 올바르지 않아 고치지 않았습니다: {path}',
                           f'The Claude settings file is not valid JSON, so it was left alone: {path}'))
    if not isinstance(data, dict):
        raise ValueError(T(f'Claude 설정 파일 형식이 올바르지 않습니다: {path}',
                           f'The Claude settings file has an unexpected format: {path}'))
    return data


def claude_status():
    """'on', 'other' (registered, but an older name or another path), 'off' or 'error'."""
    try:
        servers = _claude_load().get('mcpServers') or {}
    except (OSError, ValueError, AttributeError):
        return 'error'
    if not isinstance(servers, dict):
        return 'error'
    entry = servers.get(NAME)
    if isinstance(entry, dict):
        args = entry.get('args') or []
        current = args and args[0] == str(server_path()) and _key_ok('claude', _entry_key(entry))
        return 'on' if current else 'other'
    return 'other' if any(isinstance(servers.get(n), dict) for n in OLD_NAMES) else 'off'


def claude_install(key):
    data = _claude_load()
    _backup(claude_config())
    servers = data.setdefault('mcpServers', {})
    if not isinstance(servers, dict):
        raise ValueError(T('Claude 설정의 mcpServers 형식이 올바르지 않습니다.',
                           'mcpServers in the Claude settings has an unexpected format.'))
    for old in OLD_NAMES:
        servers.pop(old, None)
    servers[NAME] = _claude_entry(key)
    _write(claude_config(), json.dumps(data, indent=2, ensure_ascii=False), private=True)
    return False   # Claude desktop's tool rules are not in a file AI Face can write


def claude_remove():
    data = _claude_load()
    servers = data.get('mcpServers')
    names = [n for n in (NAME,) + OLD_NAMES if isinstance(servers, dict) and n in servers]
    if names:
        _backup(claude_config())
        for n in names:
            del servers[n]
        _write(claude_config(), json.dumps(data, indent=2, ensure_ascii=False), private=True)


# ---------------------------------------------------------------------------
# AI Illuminati: JSON like Claude desktop, in its own data folder (docs in AI Illuminati's
# docs/AI_FACE.md). It only reads the file (every 30 s) and treats ai-face as any MCP server: a new
# entry, or one whose command changed, stays off until the user turns it on in its Settings → MCP.
# ---------------------------------------------------------------------------
def _illuminati_entry(key):
    # Earlier AI Illuminati launchers passed args but not env, so the key is an argument too. Dropping
    # it waits until AI Illuminati leaves secret arguments out of the command it approves (else the
    # changed arguments turn ai-face off and forget its tool rules).
    return {'command': PYTHON, 'args': [str(server_path()), '--key', key],
            'env': {'AIFACE_AGENT': 'illuminati', 'AIFACE_KEY': key}}


def _illuminati_load():
    path = illuminati_config()
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text() or '{}')
    except ValueError:
        raise ValueError(T(f'AI Illuminati 설정 파일 형식이 올바르지 않아 고치지 않았습니다: {path}',
                           f'The AI Illuminati settings file is not valid JSON, so it was left alone: {path}'))
    if not isinstance(data, dict) or not isinstance(data.get('mcpServers', {}), dict):
        raise ValueError(T(f'AI Illuminati 설정 파일 형식이 올바르지 않습니다: {path}',
                           f'The AI Illuminati settings file has an unexpected format: {path}'))
    return data


def illuminati_status():
    """'on', 'other' (an entry pointing somewhere else), 'off' or 'error'."""
    try:
        entry = (_illuminati_load().get('mcpServers') or {}).get(NAME)
    except (OSError, ValueError, AttributeError):
        return 'error'
    if not isinstance(entry, dict):
        return 'off'
    args = entry.get('args') or []
    env = entry.get('env') if isinstance(entry.get('env'), dict) else {}
    # the same choice as the server file: env AIFACE_KEY (trimmed), else the --key argument
    key = str(env.get('AIFACE_KEY') or '').strip() or (args[2] if len(args) == 3 and args[1] == '--key' else None)
    return 'on' if args and args[0] == str(server_path()) and _key_ok('illuminati', key) else 'other'


def illuminati_install(key):
    data = _illuminati_load()
    data.setdefault('mcpServers', {})[NAME] = _illuminati_entry(key)   # other entries are kept
    _write(illuminati_config(), json.dumps(data, indent=2, ensure_ascii=False), private=True)
    return False   # its tool rules live inside AI Illuminati


def illuminati_remove():
    data = _illuminati_load()
    servers = data.get('mcpServers') or {}
    if NAME not in servers:
        return
    del servers[NAME]
    if not servers:
        data.pop('mcpServers', None)
    if data:
        _write(illuminati_config(), json.dumps(data, indent=2, ensure_ascii=False), private=True)
    else:
        illuminati_config().unlink(missing_ok=True)   # nothing else was in it


# ---------------------------------------------------------------------------
# Codex: TOML, [mcp_servers.<name>] (edited as text: no TOML library in Python 3.9)
# ---------------------------------------------------------------------------
_ANY_HEADER = re.compile(r'^\s*\[')


def _header(names):
    alts = '|'.join(re.escape(n) for n in names)
    return re.compile(r'^\s*\[\s*mcp_servers\s*\.\s*(?:"(?:%s)"|\'(?:%s)\'|(?:%s))\s*(?:\.[^\]]*)?\]\s*$'
                      % (alts, alts, alts))


def _codex_split(text, names):
    """Lines of the file without the tables of these servers, and those tables' lines."""
    header = _header(names)
    keep, ours, inside = [], [], False
    for line in text.splitlines():
        if _ANY_HEADER.match(line):
            inside = bool(header.match(line))
        (ours if inside else keep).append(line)
    return keep, ours


def codex_available():
    return codex_config().parent.is_dir()


def _codex_text():
    path = codex_config()
    return path.read_text() if path.exists() else ''


def codex_status():
    try:
        text = _codex_text()
    except OSError:
        return 'error'
    _, ours = _codex_split(text, (NAME,))
    if ours:
        current = any(str(server_path()) in line for line in ours) and _key_ok('codex', _codex_key(ours))
        return 'on' if current else 'other'
    _, old = _codex_split(text, OLD_NAMES)
    return 'other' if old else 'off'


_CODEX_KEY = re.compile(r'^\s*AIFACE_KEY\s*=\s*"([A-Za-z0-9_-]+)"\s*$')
_CODEX_LIST = re.compile(r'^\s*disabled_tools\s*=\s*\[(.*)\]\s*$')


def _codex_key(lines):
    return next((m.group(1) for m in map(_CODEX_KEY.match, lines) if m), None)


def _codex_block(key, limits):
    """Our table. Approval modes (Codex: auto | prompt | writes | approve): "writes" asks before any tool
    not marked read-only; per tool, face tools and calendar changes run without asking ("approve": AI Face
    asks before calendar changes itself), firmware and keep awake always ask ("prompt"). Blocked tools
    are left out of Codex's list (disabled_tools). Only these fixed values: an unknown one stops Codex."""
    allow, ask, blocked = _tool_rules(limits)
    block = [f'[mcp_servers.{NAME}]',
             f'command = {json.dumps(PYTHON)}',
             f'args = [{json.dumps(str(server_path()), ensure_ascii=False)}]',
             'default_tools_approval_mode = "writes"']
    if blocked:
        block.append('disabled_tools = [' + ', '.join(json.dumps(t) for t in blocked) + ']')
    block += ['', f'[mcp_servers.{NAME}.env]', 'AIFACE_AGENT = "gpt"', f'AIFACE_KEY = {json.dumps(key)}']
    for names, mode in ((allow, 'approve'), (ask, 'prompt')):
        for tool in names:
            block += ['', f'[mcp_servers.{NAME}.tools.{tool}]', f'approval_mode = "{mode}"']
    return block


def _codex_blocked(lines):
    for m in map(_CODEX_LIST.match, lines):
        if m:
            return {t.strip().strip('"') for t in m.group(1).split(',') if t.strip()}
    return set()


def codex_install(key, limits=()):
    """-> True when Codex's file now blocks every tool of the old limits (read back)."""
    path = codex_config()
    keep, _ = _codex_split(_codex_text(), (NAME,) + OLD_NAMES)
    while keep and not keep[-1].strip():
        keep.pop()
    _backup(path)
    _write(path, '\n'.join(keep + ([''] if keep else []) + _codex_block(key, limits)) + '\n', private=True)
    _, ours = _codex_split(_codex_text(), (NAME,))
    return _codex_key(ours) == key and set(_tool_rules(limits)[2]) <= _codex_blocked(ours)


def codex_remove():
    path = codex_config()
    if not path.exists():
        return
    keep, ours = _codex_split(path.read_text(), (NAME,) + OLD_NAMES)
    if ours:
        _backup(path)
        while keep and not keep[-1].strip():
            keep.pop()
        _write(path, '\n'.join(keep) + '\n' if keep else '', private=True)


# ---------------------------------------------------------------------------
# Claude Code (the terminal app): its own MCP list, changed with its official command
# `claude mcp add-json|remove -s user` (user scope: every folder). Its list lives in ~/.claude.json,
# which Claude Code rewrites itself, so AI Face only reads that file.
# ---------------------------------------------------------------------------
CLAUDE_CODE_DIRS = ['~/.local/bin', '~/.claude/local', '/opt/homebrew/bin', '/usr/local/bin',
                    '~/.npm-global/bin', '~/.bun/bin', '~/.volta/bin']


def _bundled_claude_code():
    """The copy of Claude Code inside the Claude app (its Code tab), newest version first.

    It lives in ~/Library/Application Support/Claude/claude-code/<version>/<id>/claude.app and
    is the same `claude` command, so people who only use the Code tab can be connected too."""
    def version(path):
        return tuple(int(n) if n.isdigit() else 0 for n in path.parents[4].name.split('.'))
    root = Path.home() / 'Library' / 'Application Support' / 'Claude' / 'claude-code'
    found = [p for p in root.glob('*/*/claude.app/Contents/MacOS/claude') if os.access(p, os.X_OK)]
    return str(max(found, key=version)) if found else None


def claude_code_cli():
    """The `claude` command, or None when Claude Code is not installed."""
    dirs = [os.path.expanduser(d) for d in CLAUDE_CODE_DIRS]
    return (shutil.which('claude', path=os.pathsep.join(dirs + os.environ.get('PATH', '').split(os.pathsep)))
            or _bundled_claude_code())


def claude_code_config():
    return Path.home() / '.claude.json'


def claude_code_status():
    try:
        text = claude_code_config().read_text() if claude_code_config().exists() else '{}'
        servers = (json.loads(text or '{}') or {}).get('mcpServers') or {}
    except (OSError, ValueError, AttributeError):
        return 'error'
    if not isinstance(servers, dict):
        return 'error'
    entry = servers.get(NAME)
    if isinstance(entry, dict):
        args = entry.get('args') or []
        current = args and args[0] == str(server_path()) and _key_ok('claude_code', _entry_key(entry))
        return 'on' if current else 'other'
    return 'other' if any(isinstance(servers.get(n), dict) for n in OLD_NAMES) else 'off'


def _claude_code(*args):
    cli = claude_code_cli()
    if cli is None:
        raise ValueError(T('Claude Code가 설치되어 있지 않습니다.', 'Claude Code is not installed.'))
    env = dict(os.environ, PATH=os.pathsep.join([os.path.dirname(cli), '/opt/homebrew/bin', '/usr/local/bin',
                                                  '/usr/bin', '/bin']))
    try:
        return subprocess.run([cli, 'mcp', *args], capture_output=True, text=True, timeout=15,
                              stdin=subprocess.DEVNULL, env=env, cwd=str(Path.home()))
    except (OSError, subprocess.SubprocessError) as exc:
        raise ValueError(T(f'Claude Code 명령을 실행하지 못했습니다: {exc}', f'Could not run Claude Code: {exc}'))


def claude_code_install(key, limits=()):
    """-> True when Claude Code's settings now deny every tool of the old limits (read back)."""
    for name in (NAME,) + OLD_NAMES:   # replace an older registration (fine if there is none)
        _claude_code('remove', '-s', 'user', name)
    # add-json, not `add -e KEY=value`: newer versions let -e take every word after it, name included
    entry = {'type': 'stdio', 'command': PYTHON, 'args': [str(server_path())],
             'env': {'AIFACE_AGENT': 'claude', 'AIFACE_KEY': key}}
    p = _claude_code('add-json', '-s', 'user', NAME, json.dumps(entry))
    if p.returncode != 0 or claude_code_status() != 'on':
        raise ValueError(T('Claude Code에 등록하지 못했습니다: ', 'Could not register with Claude Code: ')
                         + (p.stderr or p.stdout).strip()[:300])
    return permissions_install(limits)


def claude_code_remove():
    for name in (NAME,) + OLD_NAMES:
        _claude_code('remove', '-s', 'user', name)
    permissions_remove()


# ---------------------------------------------------------------------------
# Claude Code tool rules (~/.claude/settings.json permissions, rules like mcp__ai-face__mail_read).
# Claude Code checks deny, then ask, then allow. Only rules AI Face added are ever removed: they are
# listed in ~/Library/Application Support/AI Face/claude-code-rules.json.
# ---------------------------------------------------------------------------
def _rules_file():
    return runtime() / 'claude-code-rules.json'


def _rule(tool):
    return f'mcp__{NAME}__{tool}'


def _added_rules():
    try:
        data = json.loads(_rules_file().read_text())
        return {k: [r for r in data.get(k, []) if isinstance(r, str)] for k in ('allow', 'ask', 'deny')}
    except (OSError, ValueError, AttributeError):
        return {'allow': [], 'ask': [], 'deny': []}


def _without_added(data):
    perms = data.get('permissions')
    if not isinstance(perms, dict):
        return
    for kind, rules in _added_rules().items():
        if isinstance(perms.get(kind), list):
            perms[kind] = [r for r in perms[kind] if r not in rules]
            if not perms[kind]:
                del perms[kind]
    if not perms:
        del data['permissions']


def permissions_install(limits=()):
    data = _code_load()
    if not isinstance(data.get('permissions', {}), dict):
        return False   # an unexpected format: left alone, AI Face keeps the old limits itself
    _backup(claude_code_settings())
    _without_added(data)
    allow, ask, blocked = _tool_rules(limits)
    perms = data.setdefault('permissions', {})
    added = {}
    for kind, tools in (('allow', allow), ('ask', ask), ('deny', blocked)):
        current = perms.get(kind) if isinstance(perms.get(kind), list) else []
        new = [_rule(t) for t in tools if _rule(t) not in current]   # the user's own rules stay theirs
        if new or current:
            perms[kind] = current + new
        added[kind] = new
    if not perms:
        del data['permissions']
    _write(claude_code_settings(), json.dumps(data, indent=2, ensure_ascii=False))
    _write(_rules_file(), json.dumps(added, indent=1))
    try:
        denied = set((_code_load().get('permissions') or {}).get('deny') or [])
    except (OSError, ValueError, AttributeError):
        return False
    return all(_rule(t) in denied for t in blocked)


def permissions_remove():
    if not claude_code_settings().exists() or not any(_added_rules().values()):
        _rules_file().unlink(missing_ok=True)
        return
    try:
        data = _code_load()
    except ValueError:
        return
    _backup(claude_code_settings())
    _without_added(data)
    _write(claude_code_settings(), json.dumps(data, indent=2, ensure_ascii=False))
    _rules_file().unlink(missing_ok=True)


# ---------------------------------------------------------------------------
# Claude Code hooks (~/.claude/settings.json): keep the Mac awake while Claude Code works
# ---------------------------------------------------------------------------
HOOK_EVENTS = {'UserPromptSubmit': 'on', 'PreToolUse': 'on', 'Stop': 'off', 'SessionEnd': 'off'}


def _hook_command(mode):
    return f"{PYTHON} '{helper_path()}' hook {mode}"


def _ours(group):
    return isinstance(group, dict) and any(isinstance(h, dict) and HELPER_FILE in str(h.get('command', ''))
                                           for h in group.get('hooks') or [])


def _code_load():
    path = claude_code_settings()
    if not path.exists():
        return {}
    try:
        data = json.loads(path.read_text() or '{}')
    except ValueError:
        raise ValueError(T(f'Claude Code 설정 파일 형식이 올바르지 않아 고치지 않았습니다: {path}',
                           f'The Claude Code settings file is not valid JSON, so it was left alone: {path}'))
    if not isinstance(data, dict) or not isinstance(data.get('hooks', {}), dict):
        raise ValueError(T(f'Claude Code 설정 파일 형식이 올바르지 않습니다: {path}',
                           f'The Claude Code settings file has an unexpected format: {path}'))
    return data


def hooks_status():
    """'on' (all our hooks, current path), 'other' (ours, but incomplete or another path), 'off', 'error'."""
    try:
        hooks = _code_load().get('hooks') or {}
    except (OSError, ValueError):
        return 'error'
    found = {e: [g for g in (hooks.get(e) or []) if _ours(g)] for e in HOOK_EVENTS}
    if not any(found.values()):
        return 'off'
    exact = all(any(h.get('command') == _hook_command(m) for g in found[e] for h in g['hooks'])
                for e, m in HOOK_EVENTS.items())
    return 'on' if exact else 'other'


def _hooks_without_ours(data):
    hooks = data.setdefault('hooks', {})
    for event in list(hooks):
        if isinstance(hooks[event], list):
            hooks[event] = [g for g in hooks[event] if not _ours(g)]
            if not hooks[event]:
                del hooks[event]
    return hooks


def hooks_install():
    data = _code_load()
    _backup(claude_code_settings())
    hooks = _hooks_without_ours(data)
    for event, mode in HOOK_EVENTS.items():
        group = {'hooks': [{'type': 'command', 'command': _hook_command(mode), 'timeout': 5}]}
        if event == 'PreToolUse':
            group['matcher'] = '*'
        hooks.setdefault(event, []).append(group)
    _write(claude_code_settings(), json.dumps(data, indent=2, ensure_ascii=False))


def hooks_remove():
    if hooks_status() == 'off' or not claude_code_settings().exists():
        return
    data = _code_load()
    _backup(claude_code_settings())
    hooks = _hooks_without_ours(data)
    if not hooks:
        del data['hooks']
    _write(claude_code_settings(), json.dumps(data, indent=2, ensure_ascii=False))


# ---------------------------------------------------------------------------
TARGETS = {'claude': (claude_status, claude_install, claude_remove),
           'codex': (codex_status, codex_install, codex_remove),
           'claude_code': (claude_code_status, claude_code_install, claude_code_remove),
           'illuminati': (illuminati_status, illuminati_install, illuminati_remove),
           'claude_code_awake': (hooks_status, hooks_install, hooks_remove)}


def status():
    return dict(claude=claude_status(), codex=codex_status(), codex_available=codex_available(),
                claude_code=claude_code_status(), claude_code_available=claude_code_cli() is not None,
                illuminati=illuminati_status(), illuminati_available=illuminati_available(),
                claude_code_awake=hooks_status(), server=str(server_path()), helper=str(helper_path()),
                python=PYTHON)


def _connect(target, migrate=False):
    """A new key for this app and its entry rewritten. The old limits move along: the previous
    connection's, or (migrate: an app connected before keys) what the per-AI switches allowed."""
    previous = connections.by_app(target)
    agent = connections.APPS[target][1]
    if previous is not None:
        limits, lifted = previous.get('limits') or [], not previous.get('limits_kept')
    else:
        limits, lifted = (sorted(connections.old_limits(agent)) if migrate else []), False
    record, key = connections.create(target, limits)
    try:
        if target in ('codex', 'claude_code'):
            moved = TARGETS[target][1](key, limits)
        else:
            moved = TARGETS[target][1](key)
    except Exception:
        connections.remove(cid=record['id'])
        if previous is not None:   # the old entry and its key stay as they were
            connections.restore(previous)
        raise
    # Old limits the app now enforces itself (read back) are lifted here; else AI Face keeps them.
    connections.update(record['id'], limits_kept=bool(limits) and not moved and not (lifted and previous))
    return record


def install(target):
    if target == 'claude_code_awake':
        install_server()   # the hooks run the helper copied next to the server
        hooks_install()
        return status()
    if target not in connections.APPS:
        raise ValueError(T('알 수 없는 앱입니다.', 'Unknown app.'))
    install_server()
    _connect(target)
    return status()


def remove(target):
    if target not in TARGETS:
        raise ValueError(T('알 수 없는 앱입니다.', 'Unknown app.'))
    TARGETS[target][2]()   # the server file stays: Claude Code or other apps may still use it
    if target in connections.APPS:
        connections.remove(app=target)   # its key stops working now, even if its server still runs
    return status()


def connect_other(name=''):
    """"Connect another app…": a key and the entry to paste into that app's MCP settings."""
    install_server()
    record, key = connections.create('other', name=name.strip() or T('다른 앱', 'Other app'))
    entry = {'command': PYTHON, 'args': [str(server_path())], 'env': {'AIFACE_KEY': key}}
    return dict(connection=connections.public(record), entry={'mcpServers': {NAME: entry}})


def lift_limits(cid):
    """The user lifts a connection's old limits: from now on only that app's own tool rules apply."""
    connections.update(cid, limits_kept=False)


def connected_apps():
    """For the settings window: every connection, with its app's registration status."""
    states = status()
    out = []
    for c in connections.load():
        item = connections.public(c)
        item['status'] = states.get(c['app'], 'on') if c['app'] in connections.APPS else 'on'
        out.append(item)
    return out


def refresh():
    """Run when the app starts: keep the installed server file current, and move apps that
    were connected by an older version (other name or path) to the current registration."""
    install_helper()
    protect_key_files()
    connected = [t for t, (st, _, _) in TARGETS.items() if st() in ('on', 'other')]
    if connected or server_path().exists():
        install_server()
    else:
        remove_old_files()
    for target in connected:
        try:   # one app failing (e.g. Claude Code's command missing) must not stop the others
            if TARGETS[target][0]() == 'other':
                if target in connections.APPS:
                    _connect(target, migrate=True)   # also moves apps connected before keys
                else:
                    TARGETS[target][1]()
        except Exception:
            pass
    # A connection whose app was removed from it by hand (not through AI Face) is forgotten.
    for c in connections.load():
        if c['app'] in connections.APPS and TARGETS[c['app']][0]() == 'off':
            connections.remove(cid=c['id'])
