"""Messages CLI tests use synthetic databases in isolated temporary directories."""
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import isolate  # noqa: E402,F401

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.tests.messages_check.verify import build_cli, verify, verify_read, verify_search  # noqa: E402


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs macOS Swift')
class MessagesCLITests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory()
        cls.addClassCleanup(work.cleanup)
        cls.binary = build_cli(Path(work.name))

    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.temp = self.root / 'tmp'
        self.temp.mkdir()
        self.db = self.root / 'chat #%? café.db'

    def run_cli(self, *args, contacts=''):
        result = subprocess.run(
            [self.binary, '--messages', *args], input='', check=True, capture_output=True, text=True, timeout=10,
            env={**os.environ, 'AIFACE_MESSAGES_DB': str(self.db),
                 'AIFACE_MESSAGES_CONTACTS': str(contacts), 'TMPDIR': str(self.temp)},
        )
        self.assertEqual(result.stderr, '')
        self.assertEqual(list(self.temp.iterdir()), [])
        return json.loads(result.stdout)

    def assert_status(self, access, opened='direct', contacts='', expected_contacts='not_determined'):
        result = self.run_cli('status', contacts=contacts)
        self.assertEqual(set(result), {'access', 'macos', 'opened', 'contacts'}, result)
        self.assertEqual((result['access'], result['opened'], result['contacts']), (access, opened, expected_contacts))
        self.assertRegex(result['macos'], r'^\d+\.\d+\.\d+$')

    def test_empty_table_is_accessible(self):
        with sqlite3.connect(self.db) as db:
            db.execute('CREATE TABLE message (text)')
        self.assert_status('allowed')

    def test_missing(self):
        self.assert_status('missing')
        self.assertEqual(self.run_cli('read', '101'), {'error': 'missing'})
        self.assertFalse(self.db.exists())

    def test_contacts_status_is_independent_of_messages_access(self):
        fixture = self.root / 'contacts.json'
        for status in ('allowed', 'denied', 'not_determined'):
            with self.subTest(status=status):
                fixture.write_text(json.dumps({'status': status}), encoding='utf-8')
                self.assert_status('missing', contacts=fixture, expected_contacts=status)

    @unittest.skipIf(os.geteuid() == 0, 'file mode does not deny root')
    def test_denied(self):
        with sqlite3.connect(self.db) as db:
            db.execute('CREATE TABLE message (text)')
        self.db.chmod(0)
        self.assert_status('denied')
        self.assertEqual(self.run_cli('chats', '7'), {'error': 'no_access'})
        self.assertEqual(self.run_cli('read', '101'), {'error': 'no_access'})

    def test_schema_error_and_usage(self):
        with sqlite3.connect(self.db) as db:
            db.execute('CREATE TABLE other (text)')
        self.assertEqual(self.run_cli('status'), {'error': 'db_error', 'contacts': 'not_determined'})
        self.assertEqual(self.run_cli('status', 'extra'), {'error': 'usage'})

    def test_chats(self):
        root = self.root / 'chats'
        root.mkdir()
        verify(self.binary, root)

    def test_read_and_decode(self):
        root = self.root / 'read'
        root.mkdir()
        verify_read(self.binary, root)

    def test_search(self):
        root = self.root / 'search'
        root.mkdir()
        verify_search(self.binary, root)

    def test_requires_fixture_path(self):
        env = {**os.environ, 'AIFACE_MESSAGES_DB': '', 'AIFACE_MESSAGES_CONTACTS': ''}
        result = subprocess.run([self.binary, '--messages', 'status'], check=True,
                                capture_output=True, text=True, timeout=10, env=env)
        self.assertEqual(json.loads(result.stdout), {'error': 'db_error', 'contacts': 'not_determined'})

    def test_live_wal(self):
        with sqlite3.connect(self.db) as db:
            db.execute('PRAGMA journal_mode=wal')
            db.execute('PRAGMA wal_autocheckpoint=0')
            # The schema and row are both in the WAL, so reading only the main file fails.
            db.execute('CREATE TABLE message (text)')
            db.execute("INSERT INTO message VALUES ('fixture')")
            db.commit()
            self.assert_status('allowed')

    def test_wal_copy_without_usable_shm(self):
        subprocess.run([
            sys.executable, '-c',
            "import os, sqlite3, sys\n"
            "db = sqlite3.connect(sys.argv[1])\n"
            "db.execute('PRAGMA journal_mode=wal')\n"
            "db.execute('PRAGMA wal_autocheckpoint=0')\n"
            "db.execute('CREATE TABLE message (text)')\n"
            "db.commit()\n"
            "os._exit(0)\n", str(self.db),
        ], check=True, timeout=10)
        shm = Path(str(self.db) + '-shm')
        wal = Path(str(self.db) + '-wal')
        original = (self.db.read_bytes(), wal.read_bytes())
        if os.geteuid() != 0:
            with self.subTest(shm='unreadable'):
                shm.chmod(0)
                self.assert_status('allowed', 'copy')
                self.assertEqual(shm.stat().st_mode & 0o777, 0)
                self.assertEqual((self.db.read_bytes(), wal.read_bytes()), original)
        with self.subTest(shm='missing'):
            shm.unlink()
            self.assert_status('allowed', 'copy')
            self.assertFalse(shm.exists())
            self.assertEqual((self.db.read_bytes(), wal.read_bytes()), original)
