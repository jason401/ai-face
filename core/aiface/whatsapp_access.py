"""WhatsApp (the Mac app) for the AIs: reading only. Nothing here sends, deletes or marks messages read.

CONTRACT (filled in by the WhatsApp reader work; the server and the MCP server already call these):
  DEFAULTS = dict(on=False, hidden=[], hide_codes=True, show_groups=True)   # AI access off by default
  settings() -> dict like DEFAULTS            save(changes) -> settings()
  allowed() -> bool (the one switch)          status() -> dict for the settings window
  chats(agent, days=7, query=None, unread=False, limit=20) -> text
  read(agent, chat, limit=50, before=None) -> text            (chat ids "w3", people "wp12")
  search(agent, query, days=30, limit=30, person=None) -> text
  PermissionError when off / no Full Disk Access, ValueError otherwise. agent is only logged.
"""
DEFAULTS = dict(on=False, hidden=[], hide_codes=True, show_groups=True)


def _not_ready(*_args, **_kwargs):
    raise ValueError('WhatsApp reading is not available in this version.')


def settings():
    return dict(DEFAULTS, hidden=[])


def save(changes):
    _not_ready()


def allowed():
    return False


def status():
    return dict(access='unavailable', state='unavailable', last='', last_access=None, **settings())


chats = read = search = _not_ready
