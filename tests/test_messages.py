"""Messages status uses synthetic databases and never touches the current user's Messages."""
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

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs macOS Swift')
class MessagesStatusTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory()
        cls.addClassCleanup(work.cleanup)
        root = Path(work.name)
        main = root / 'main.swift'
        main.write_text('import Darwin\nexit(MessagesCLI.run(Array(CommandLine.arguments.dropFirst())))\n')
        cls.binary = root / 'messages-check'
        build = subprocess.run([
            'xcrun', 'swiftc', '-swift-version', '5', '-D', 'AIFACE_TESTS',
            '-o', str(cls.binary), str(ROOT / 'app/macos/Messages.swift'), str(main),
        ], capture_output=True, text=True, timeout=120)
        if build.returncode:
            raise RuntimeError(build.stderr)

    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.temp = self.root / 'tmp'
        self.temp.mkdir()
        self.db = self.root / 'chat #%? café.db'

    def run_cli(self, *args):
        result = subprocess.run([self.binary, *args], check=True, capture_output=True, text=True, timeout=10,
                                env={**os.environ, 'AIFACE_MESSAGES_DB': str(self.db), 'TMPDIR': str(self.temp)})
        self.assertEqual(result.stderr, '')
        self.assertEqual(list(self.temp.iterdir()), [])
        return json.loads(result.stdout)

    def assert_status(self, access, opened='direct'):
        result = self.run_cli('status')
        self.assertEqual(set(result), {'access', 'macos', 'opened'}, result)
        self.assertEqual((result['access'], result['opened']), (access, opened))
        self.assertRegex(result['macos'], r'^\d+\.\d+\.\d+$')

    def test_empty_table_is_accessible(self):
        with sqlite3.connect(self.db) as db:
            db.execute('CREATE TABLE message (text)')
        self.assert_status('allowed')

    def test_missing(self):
        self.assert_status('missing')
        self.assertFalse(self.db.exists())

    @unittest.skipIf(os.geteuid() == 0, 'file mode does not deny root')
    def test_denied(self):
        with sqlite3.connect(self.db) as db:
            db.execute('CREATE TABLE message (text)')
        self.db.chmod(0)
        self.assert_status('denied')

    def test_schema_error_and_usage(self):
        with sqlite3.connect(self.db) as db:
            db.execute('CREATE TABLE other (text)')
        self.assertEqual(self.run_cli('status'), {'error': 'db_error'})
        self.assertEqual(self.run_cli('status', 'extra'), {'error': 'usage'})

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
