"""Exercise the native reader and Python API with isolated, WAL-backed WhatsApp fixtures."""
import json
import os
from pathlib import Path
import select
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_messages import build_cli  # noqa: E402
from aiface import whatsapp_access as whatsapp  # noqa: E402

PHONE = '16505550123'
GROUP_JID = '120363899900555555@g.us'
DIRECT_JID = '123456789123456@lid'
EMAIL = 'private.person@example.test'
OTHER_PHONE = '+1 (408) 555-0199'
CODE = '487210'
EPOCH = 978307200


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs macOS Swift')
class WhatsAppTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory()
        cls.addClassCleanup(work.cleanup)
        cls.binary = build_cli(Path(work.name), whatsapp=True)

    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.source = self.root / 'Group Containers'
        self.source.mkdir()
        self.snapshots = self.root / 'snapshots'
        self.snapshots.mkdir()
        self.env = dict(AIFACE_WHATSAPP_DIR=str(self.source), TMPDIR=str(self.snapshots),
                        AIFACE_WHATSAPP_RUNNING='0', AIFACE_WHATSAPP_INSTALLED='1')
        whatsapp.settings_store.save_settings(whatsapp={})   # the 'whatsapp' section of settings.json
        for patcher in (
                        patch.object(whatsapp, 'LOG', self.root / 'access.jsonl'),
                        patch.object(whatsapp.paths, 'app_executable', return_value=self.binary),
                        patch.dict(os.environ, self.env)):
            patcher.start()
            self.addCleanup(patcher.stop)

        self.now = time.time() - EPOCH - 60
        self.chat = self.open_db('ChatStorage.sqlite', """
            CREATE TABLE ZWACHATSESSION (
                Z_PK INTEGER PRIMARY KEY, ZCONTACTJID TEXT, ZPARTNERNAME TEXT, ZLASTMESSAGEDATE REAL,
                ZUNREADCOUNT INTEGER, ZSESSIONTYPE INTEGER, ZREMOVED INTEGER, ZARCHIVED INTEGER
            );
            CREATE TABLE ZWAMESSAGE (
                Z_PK INTEGER PRIMARY KEY, ZCHATSESSION INTEGER, ZISFROMME INTEGER, ZTEXT TEXT,
                ZMESSAGEDATE REAL, ZMESSAGETYPE INTEGER, ZFROMJID TEXT, ZGROUPMEMBER INTEGER, ZPUSHNAME TEXT
            );
            CREATE TABLE ZWAGROUPMEMBER (Z_PK INTEGER PRIMARY KEY, ZMEMBERJID TEXT, ZCONTACTNAME TEXT, ZFIRSTNAME TEXT);
            CREATE TABLE ZWAPROFILEPUSHNAME (ZJID TEXT, ZPUSHNAME TEXT);
            """)
        self.contacts = self.open_db('ContactsV2.sqlite', """
            CREATE TABLE ZWAADDRESSBOOKCONTACT
                (ZFULLNAME TEXT, ZGIVENNAME TEXT, ZWHATSAPPID TEXT, ZLID TEXT, ZPHONENUMBER TEXT);
            """)
        self.lid = self.open_db('LID.sqlite', """
            CREATE TABLE ZWAPHONENUMBERLIDPAIR (ZLID TEXT, ZPHONENUMBER TEXT);
            CREATE TABLE ZWALIDPROPERTIES (ZLID TEXT, ZDISPLAYNAME TEXT);
            """)
        with self.contacts:
            self.contacts.execute('INSERT INTO ZWAADDRESSBOOKCONTACT VALUES (?,?,?,?,?)',
                                  ('Dana Park', 'Dana', PHONE + '@s.whatsapp.net', None, PHONE))
        with self.lid:
            self.lid.execute('INSERT INTO ZWAPHONENUMBERLIDPAIR VALUES (?,?)', (DIRECT_JID, PHONE))
            self.lid.execute('INSERT INTO ZWALIDPROPERTIES VALUES (?,?)', ('198765432123', 'LID Name'))
        with self.chat:
            self.chat.executemany('INSERT INTO ZWACHATSESSION VALUES (?,?,?,?,?,?,?,?)', [
                (3, DIRECT_JID, 'Stored Alias', self.now, 2, 0, 0, 0),
                (4, GROUP_JID, 'Study Team', self.now - 1, 0, 1, 0, 0),
                (5, '14085550199@s.whatsapp.net', OTHER_PHONE, self.now - 2, 0, 0, 0, 1),
                (6, '543673210000000@lid', '', self.now - 3, 0, 0, 1, 0),
                (7, '198765432123@lid', '', self.now - 4, 0, 0, 0, 0),
                (8, '43210@s.whatsapp.net', '', self.now - 5, 0, 0, 0, 0),
                (9, 'status@broadcast', 'Status', self.now - 6, 0, 0, 0, 0),
            ])
            self.chat.execute('INSERT INTO ZWAGROUPMEMBER VALUES (?,?,?,?)',
                              (8, '287234568900000@lid', '', 'CMCu/tIGIABIAZABAPABAtgCxPrIzZHklQM='))
            self.chat.executemany('INSERT INTO ZWAPROFILEPUSHNAME VALUES (?,?)', [
                (DIRECT_JID, 'Push Alias'),
                ('287234568900000@lid', 'Group Sender'),
                ('198765432123@lid', 'Lower Priority'),
            ])
            self.chat.executemany('INSERT INTO ZWAMESSAGE VALUES (?,?,?,?,?,?,?,?,?)', [
                (10, 3, 0, 'older fixture', self.now - 10, 0, DIRECT_JID, None, 'Message Alias'),
                (11, 3, 1, 'project reply', self.now, 0, '', None, ''),
                (12, 3, 0, f'project code is {CODE}; send to {EMAIL} or {OTHER_PHONE}, id {DIRECT_JID}.',
                 self.now, 0, DIRECT_JID, None, ''),
                (13, 4, 0, 'group project', self.now - 1, 0, GROUP_JID, 8, ''),
                (14, 5, 0, 'archived project', self.now - 2, 0, '14085550199@s.whatsapp.net', None, ''),
                (15, 6, 0, 'removed project', self.now - 3, 0, '', None, ''),
                (16, 7, 0, 'LID project', self.now - 4, 0, '', None, ''),
                (17, 8, 0, 'short project', self.now - 5, 0, '', None, ''),
                (18, 9, 0, 'broadcast project', self.now - 6, 0, '', None, ''),
            ])

    def open_db(self, name, schema):
        conn = sqlite3.connect(self.source / name)
        self.addCleanup(conn.close)
        conn.execute('PRAGMA journal_mode=WAL')
        conn.execute('PRAGMA wal_autocheckpoint=0')
        conn.executescript(schema)
        conn.execute('PRAGMA wal_checkpoint(TRUNCATE)')
        return conn

    def cli(self, *args, options=None, **env):
        result = subprocess.run([self.binary, '--whatsapp', *args],
                                input=json.dumps(options) if options is not None else '',
                                text=True, capture_output=True, check=True, timeout=15,
                                env={**os.environ, **self.env, **env})
        self.assertEqual(list(self.snapshots.iterdir()), [])
        return json.loads(result.stdout)

    def assert_private(self, output):
        for value in (PHONE, DIRECT_JID, GROUP_JID, EMAIL, OTHER_PHONE):
            self.assertNotIn(value, output)

    def test_snapshot_includes_three_live_wals_without_modifying_sources(self):
        names = sorted(self.source.iterdir())
        for db in ('ChatStorage.sqlite', 'ContactsV2.sqlite', 'LID.sqlite'):
            self.assertIn(self.source / (db + '-wal'), names)
            self.assertIn(self.source / (db + '-shm'), names)
        snapshot = {p: p.read_bytes() for p in names}
        result = self.cli('chats', '7', options={'hide_short': True})
        self.assertEqual(result['state'], 'app_closed')
        self.assertEqual([row['chat'] for row in result['chats']], [3, 4, 5, 7])
        self.assertEqual(result['chats'][0]['name'], 'Dana Park')
        self.assertEqual(result['chats'][0]['people'][0]['id'], 'wp6')
        self.assertEqual(result['chats'][1]['people'][0]['name'], 'Group Sender')
        self.assertEqual(result['chats'][2]['name'], 'unknown number (…0199)')
        self.assertEqual(result['chats'][3]['name'], 'LID Name')
        self.assertAlmostEqual(result['chats'][0]['last'], self.now + EPOCH)
        self.assert_private(json.dumps(result))
        self.assertEqual({p: p.read_bytes() for p in self.source.iterdir()}, snapshot)

    def test_read_and_search_respect_filters_and_cursors(self):
        page = self.cli('read', 'w3', '--limit', '1')
        self.assertEqual([m['id'] for m in page['messages']], [12])
        self.assertEqual(page['older'], 12)
        self.assert_private(json.dumps(page))
        older = self.cli('read', 'w3', '--limit', '5', '--before', '12')
        self.assertEqual([m['id'] for m in older['messages']], [10, 11])
        self.assertEqual(self.cli('read', '3', '--before', '13'), {'error': 'not_found'})
        self.assertEqual(self.cli('read', '3', options={'hidden': [3]}), {'error': 'not_found'})
        self.assertEqual(self.cli('read', '4', options={'groups': False}), {'error': 'not_found'})
        search = self.cli('search', '7', options={'q': 'project', 'person': 'wp6'})
        self.assertEqual([m['id'] for m in search['results']], [12, 11])
        search = self.cli('search', '7', options={'q': 'project', 'hidden': [3], 'groups': False})
        self.assertEqual([m['chat'] for m in search['results']], [5, 7, 8])
        self.assertEqual(self.cli('search', '7', options={'q': 'project', 'person': 'wp999'}), {'error': 'not_found'})
        self.assertEqual(self.cli('search', '7', 'project'), {'error': 'usage'})
        for private in (DIRECT_JID, PHONE, EMAIL, OTHER_PHONE):
            result = self.cli('search', '7', options={'q': private})
            self.assertEqual(result['results'], [])

    def test_closed_app_with_no_wal_sidecars_or_optional_databases(self):
        self.assertEqual(self.chat.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone(), (0, 0, 0))
        self.chat.close()
        self.contacts.close()
        self.lid.close()
        for path in self.source.iterdir():
            if path.name != 'ChatStorage.sqlite':
                path.unlink()
        page = self.cli('read', '3', '--limit', '1')
        self.assertEqual(page['state'], 'app_closed')
        self.assertEqual(page['messages'][0]['from'], 'Push Alias')
        self.assertEqual([p.name for p in self.source.iterdir()], ['ChatStorage.sqlite'])

    def test_python_text_settings_and_redaction(self):
        self.assertEqual(whatsapp.settings(), whatsapp.DEFAULTS)
        self.assertFalse(whatsapp.allowed())
        with self.assertRaises(PermissionError):
            whatsapp.chats('claude')
        whatsapp.save({'on': True})
        self.assertTrue(whatsapp.allowed())
        self.assertEqual(whatsapp.status()['state'], 'app_closed')
        chats = whatsapp.chats('gpt', unread=True)
        self.assertIn('#w3', chats)
        self.assertIn('Dana Park [wp6]', chats)
        self.assertIn(whatsapp.CLOSED, chats)
        self.assertNotIn('#w4', chats)
        read = whatsapp.read('claude', '#w3', limit=1)
        self.assertIn('Older messages: before=12', read)
        self.assertIn('[code hidden]', read)
        self.assertIn(whatsapp.CLOSED, read)
        self.assertNotIn(CODE, read)
        search = whatsapp.search('gpt', 'project', person='wp6')
        self.assertIn('2 result(s)', search)
        self.assertIn('Dana Park [wp6]', search)
        self.assertNotIn(CODE, search)
        for value in (CODE, PHONE, DIRECT_JID, EMAIL, OTHER_PHONE):
            result = whatsapp.search('gpt', value)
            self.assertIn('0 result(s)', result)
            self.assertNotIn(value, result)
        self.assertIn(whatsapp.CLOSED, whatsapp.search('gpt', 'no matching text'))
        self.assert_private(chats + read + search + whatsapp.LOG.read_text())
        whatsapp.save({'hidden': ['#w3', 3], 'show_groups': False})
        self.assertEqual(whatsapp.settings()['hidden'], [3])
        self.assertNotIn('#w3', whatsapp.chats('gpt'))
        self.assertNotIn('#w4', whatsapp.search('gpt', 'project'))
        with self.assertRaises(ValueError):
            whatsapp.read('gpt', '#w3')
        whatsapp.save({'hide_codes': False, 'show_groups': True, 'hidden': []})
        self.assertIn(CODE, whatsapp.read('claude', 'w3'))
        self.assertIn('#w4', whatsapp.chats('gpt'))

    def test_status_handles_missing_optional_tables_and_schema_changes(self):
        with self.chat:
            self.chat.execute('DROP TABLE ZWAGROUPMEMBER')
            self.chat.execute('DROP TABLE ZWAPROFILEPUSHNAME')
        self.assertEqual(self.cli('status', AIFACE_WHATSAPP_RUNNING='1'), {'access': 'allowed', 'state': 'ready'})
        with self.contacts:
            self.contacts.execute('ALTER TABLE ZWAADDRESSBOOKCONTACT DROP COLUMN ZLID')
        self.assertEqual(self.cli('status')['state'], 'schema_changed')
        self.assertEqual(self.cli('chats', '7'), {'error': 'schema_changed'})
        whatsapp.save({'on': True})
        self.assertEqual(whatsapp.status()['state'], 'schema_changed')
        with self.assertRaises(ValueError):
            whatsapp.read('claude', 'w3')
        empty = self.root / 'empty'
        empty.mkdir()
        self.assertEqual(self.cli('status', AIFACE_WHATSAPP_DIR=str(empty)),
                         {'access': 'missing', 'state': 'logged_out'})
        self.assertEqual(self.cli('status', AIFACE_WHATSAPP_DIR=str(empty), AIFACE_WHATSAPP_INSTALLED='0'),
                         {'access': 'missing', 'state': 'not_installed'})

    def test_sigterm_removes_snapshot_and_all_sidecars(self):
        process = subprocess.Popen([self.binary, '--whatsapp', 'status'], stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   env={**os.environ, **self.env, 'AIFACE_WHATSAPP_HOLD_COPY': '1'})
        try:
            # The fixture pauses after the clone operation and writes this readiness marker.
            self.assertTrue(select.select([process.stderr], [], [], 10)[0])
            self.assertEqual(process.stderr.readline(), 'copied\n')
            folder, = self.snapshots.iterdir()
            self.assertEqual(sorted(p.name for p in folder.iterdir()), sorted(p.name for p in self.source.iterdir()))
            process.terminate()
            process.communicate(timeout=5)
            self.assertEqual(process.returncode, 128 + 15)
            self.assertEqual(list(self.snapshots.iterdir()), [])
        finally:
            if process.poll() is None:
                process.kill()
            process.communicate()


if __name__ == '__main__':
    unittest.main()
