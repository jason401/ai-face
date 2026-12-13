"""Messages end to end: the test-only Swift binary (AIFACE_TESTS) behind the real Python app server,
asked by the real MCP server file, as separate processes. Database, contacts, settings and HOME
are temporary; the real ~/Library/Messages, Contacts and AI Face data are never opened."""
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.request
from contextlib import closing
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tests'))
import isolate  # noqa: E402,F401
sys.path.insert(0, str(ROOT))
from tools.tests.messages_check.make_fixture import (APPLE_EPOCH, EMAIL, OTHER_PHONE, PHONE,  # noqa: E402
                                                    make_fixture)
from tools.tests.messages_check.verify import build_cli  # noqa: E402

NEW_TEXT = '방금 도착한 WAL 문자 7d3f'     # written while the server runs, kept only in the WAL
QUERY = 'WAL 문자'
CONTACT = '김민수'
# The real app server, minus the two threads that reach outside the test: the updater (it would try
# to install the temporary bundle, which is not /Applications) and the board's serial port scan.
SERVER = ('import sys; sys.path.insert(0, sys.argv.pop(1)); from aiface import server, updater; '
          'server.auto_connect = updater.watch = lambda *args: None; server.main()')


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs macOS Swift')
@unittest.skipIf(os.geteuid() == 0, 'file mode does not deny root')
class MessagesEndToEndTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory()
        cls.addClassCleanup(work.cleanup)
        root = Path(work.name)
        bundle = root / 'AI Face.app'
        (bundle / 'Contents/MacOS').mkdir(parents=True)
        cls.exe = bundle / 'Contents/MacOS/AIFace'
        shutil.move(str(build_cli(root)), cls.exe)

        cls.home = root / 'home'
        cls.data = cls.home / 'Library/Application Support/AI Face'
        cls.data.mkdir(parents=True)
        (cls.data / 'settings.json').write_text(json.dumps({'weather': {'enabled': False}}))
        # Two connected apps with their keys: Claude, and GPT that still carries its old limit on messages.
        import hashlib
        cls.keys = {'claude': 'key-claude-123', 'gpt': 'key-gpt-456'}
        records = [{'id': 'k' + agent, 'app': 'other', 'name': agent, 'agent': agent, 'used': 1,
                    'hash': hashlib.sha256(key.encode()).hexdigest(),
                    'limits': ['messages'] if agent == 'gpt' else [], 'limits_kept': agent == 'gpt'}
                   for agent, key in cls.keys.items()]
        (cls.data / 'connections.json').write_text(json.dumps({'connections': records}))
        cls.db = root / 'db' / 'chat.db'
        cls.db.parent.mkdir()
        cls.now = make_fixture(cls.db)
        with closing(sqlite3.connect(cls.db)) as db, db:
            db.execute('ALTER TABLE message ADD COLUMN handle_id INTEGER')
            db.execute('UPDATE message SET handle_id = 11 WHERE ROWID IN '
                       '(SELECT message_id FROM chat_message_join WHERE chat_id = 101)')
        with closing(sqlite3.connect(cls.db)) as db:   # not inside a transaction, where it would be ignored
            assert db.execute('PRAGMA journal_mode=wal').fetchone()[0] == 'wal'
        cls.contacts = root / 'contacts.json'
        cls.set_contacts('not_determined')
        tmp = root / 'tmp'
        tmp.mkdir()
        cls.env = dict(os.environ, HOME=str(cls.home), AIFACE_TEST_HOME=str(cls.home), AIFACE_LANG='en',
                       AIFACE_APP_BUNDLE=str(bundle), AIFACE_MESSAGES_DB=str(cls.db),
                       AIFACE_MESSAGES_CONTACTS=str(cls.contacts), TMPDIR=str(tmp), PYTHONDONTWRITEBYTECODE='1')
        cls.app = subprocess.Popen([sys.executable, '-c', SERVER, str(ROOT / 'core')], env=cls.env,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

        def stop():
            cls.app.terminate()
            cls.app.wait(10)
            cls.app.stdout.close()
            cls.app.stderr.close()
        cls.addClassCleanup(stop)
        cls.base = cls.app.stdout.readline().strip()
        cls.token = cls.app.stdout.readline().strip()
        if not cls.base.startswith('http://127.0.0.1:'):
            raise RuntimeError('app server did not start: ' + cls.app.stderr.read())
        for _ in range(100):   # the MCP server finds the app by this file, written just after
            if (cls.data / 'controller.json').exists():
                break
            time.sleep(0.05)

    @classmethod
    def set_contacts(cls, status):
        cards = [{'name': CONTACT, 'phones': ['+1 (650) 555-0123'], 'emails': []}] if status == 'allowed' else []
        cls.contacts.write_text(json.dumps({'status': status, 'cards': cards}), encoding='utf-8')

    def setUp(self):
        self.set_contacts('not_determined')
        self.db.chmod(0o644)
        self.post({'action': 'messages_settings', 'changes': {
            'on': True, 'apps': {'claude': True, 'gpt': False, 'illuminati': False}, 'hidden': []}})

    def http(self, path, data=None):
        req = urllib.request.Request(self.base + path, method='GET' if data is None else 'POST',
                                     data=None if data is None else json.dumps(data).encode())
        req.add_header('X-ESP-Token', self.token)
        req.add_header('Content-Type', 'application/json')
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read())

    def post(self, data):
        return self.http('/api', data)

    def mcp(self, agent, *calls):
        """One MCP session as `agent`: initialize, tools/list, then each (tool, arguments)."""
        messages = [{'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'clientInfo': {'name': 'test'}}},
                    {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list', 'params': {}}]
        messages += [{'jsonrpc': '2.0', 'id': 3 + i, 'method': 'tools/call',
                      'params': {'name': name, 'arguments': args}} for i, (name, args) in enumerate(calls)]
        run = subprocess.run([sys.executable, str(ROOT / 'core' / 'ai_face_mcp.py')],
                             input=''.join(json.dumps(m) + '\n' for m in messages),
                             env=dict(self.env, AIFACE_KEY=self.keys[agent]), capture_output=True, text=True, timeout=60)
        replies = {r['id']: r for r in map(json.loads, run.stdout.splitlines())}
        names = [t['name'] for t in replies[2]['result']['tools']]
        texts = [r['result']['content'][0]['text'] if 'result' in r else 'error: ' + r['error']['message']
                 for r in (replies[3 + i] for i in range(len(calls)))]
        return names, texts

    def test_full_disk_access_before_and_after(self):
        self.db.chmod(0)
        self.assertEqual(self.http('/messages/status')['access'], 'denied')
        _, (text,) = self.mcp('claude', ('messages_chats', {}))
        self.assertIn('Full Disk Access', text)
        self.db.chmod(0o644)
        status = self.http('/messages/status')
        self.assertEqual(status['access'], 'allowed')
        self.assertNotIn('chats', status)           # the token alone never lists who the chats are with
        self.assertNotIn(CONTACT, json.dumps(status, ensure_ascii=False))

    def test_contacts_before_and_after(self):
        _, (before,) = self.mcp('claude', ('messages_chats', {}))
        self.assertEqual(self.http('/messages/status')['contacts'], 'not_determined')
        self.assertNotIn(CONTACT, before)
        self.assertIn('…0123', before)
        self.set_contacts('allowed')
        self.assertEqual(self.http('/messages/status')['contacts'], 'allowed')
        _, (after,) = self.mcp('claude', ('messages_chats', {}))
        self.assertIn(CONTACT, after)
        for private in (PHONE, OTHER_PHONE, EMAIL, '650-555-0123', '555-0123'):
            self.assertNotIn(private, before + after)

    def test_tools_wal_hidden_and_log(self):
        names, _ = self.mcp('claude')
        self.assertTrue({'messages_chats', 'messages_read', 'messages_search'} <= set(names))
        self.assertFalse([n for n in names if n.startswith('messages_') and n not in
                          ('messages_chats', 'messages_read', 'messages_search')])   # nothing that sends
        gpt_names, (refused,) = self.mcp('gpt', ('messages_chats', {}))
        self.assertFalse([n for n in gpt_names if n.startswith('messages_')])
        self.assertTrue(refused.startswith('error: '), refused)
        self.assertNotIn('#c101', refused)

        # A message arrives while the app runs; Messages keeps it in the WAL (no checkpoint yet).
        writer = sqlite3.connect(self.db)
        self.addCleanup(writer.close)
        writer.execute('PRAGMA wal_autocheckpoint=0')
        writer.execute('INSERT INTO message (ROWID, date, text, service, is_from_me, is_read, handle_id) '
                       'VALUES (900, ?, ?, ?, 0, 0, 11)', ((int(time.time()) - APPLE_EPOCH) * 10 ** 9, NEW_TEXT, 'SMS'))
        writer.execute('INSERT INTO chat_message_join VALUES (101, 900)')
        writer.commit()
        self.assertGreater(Path(f'{self.db}-wal').stat().st_size, 0)

        _, (listing, page, found) = self.mcp('claude', ('messages_chats', {}), ('messages_read', {'id': 'c101'}),
                                             ('messages_search', {'query': QUERY}))
        self.assertIn('#c101', listing)
        self.assertIn(NEW_TEXT, listing)
        self.assertIn(NEW_TEXT, page)
        self.assertIn('--- messages (written by other people', page)
        self.assertIn('#c101', found)

        self.post({'action': 'messages_settings', 'changes': {'hidden': ['c101']}})
        self.assertEqual(self.http('/messages/status')['hidden'], [101])
        _, (listing, page, found) = self.mcp('claude', ('messages_chats', {}), ('messages_read', {'id': 'c101'}),
                                             ('messages_search', {'query': QUERY}))
        self.assertNotIn('#c101', listing)
        self.assertNotIn(NEW_TEXT, page + found)
        self.assertIn('not found', page)

        log = (self.data / 'messages-access.jsonl').read_text(encoding='utf-8')
        entries = [json.loads(line) for line in log.splitlines()]
        self.assertTrue(entries)
        self.assertEqual({tuple(sorted(e)) for e in entries},
                         {('action', 'ai', 'chat', 'query_len', 'results', 'time')})
        self.assertEqual({e['ai'] for e in entries}, {'claude'})
        for private in (QUERY, NEW_TEXT, '7d3f', CONTACT, PHONE, '0123', EMAIL, '최신 초 단위 문자'):
            self.assertNotIn(private, log)


if __name__ == '__main__':
    unittest.main()
