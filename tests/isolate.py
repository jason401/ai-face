"""Imported by every test module before aiface: a temporary HOME, so tests never read or
write the real AI Face data folder (settings, photos, expression history)."""
import atexit
import os
import shutil
import tempfile

if not os.environ.get('AIFACE_TEST_HOME'):
    HOME = tempfile.mkdtemp(prefix='aiface-test-home-')
    os.environ['AIFACE_TEST_HOME'] = HOME
    os.environ['HOME'] = HOME
    os.environ['AIFACE_LANG'] = 'ko'   # the tests check the Korean messages; test_i18n covers English
    atexit.register(shutil.rmtree, HOME, True)


def old_path(test, mcp=None, data=None):
    """A state from right after the update: some connected app has not used its new key yet, so a
    server without a key still works with the old per-AI limits (connections.py). mcp: patch the MCP
    server module; data: also write it into this AI Face data folder (for the app's own server)."""
    import json
    from pathlib import Path
    from unittest.mock import patch
    record = json.dumps({'connections': [{'id': 'k0', 'app': 'other', 'agent': 'other', 'hash': 'x' * 64, 'used': 0,
                                          'pasted': False}]})
    if data is not None:
        Path(data).mkdir(parents=True, exist_ok=True)
        (Path(data) / 'connections.json').write_text(record)
    if mcp is not None:
        folder = Path(tempfile.mkdtemp(prefix='aiface-test-conn-'))
        test.addCleanup(shutil.rmtree, folder, True)
        (folder / 'connections.json').write_text(record)
        for name, value in (('CONNECTIONS', folder / 'connections.json'), ('KEY', '')):
            p = patch.object(mcp, name, value)
            p.start()
            test.addCleanup(p.stop)
