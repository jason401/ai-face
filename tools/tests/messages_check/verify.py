"""Exercise --messages chats against temporary databases with an AIFACE_TESTS binary."""
import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import closing
from pathlib import Path

if __package__:
    from .make_fixture import EMAIL, GUIDS, OTHER_PHONE, PHONE, QUOTED_EMAIL, make_fixture
else:
    from make_fixture import EMAIL, GUIDS, OTHER_PHONE, PHONE, QUOTED_EMAIL, make_fixture

ROOT = Path(__file__).resolve().parents[3]


def build_cli(root):
    main = root / "main.swift"
    main.write_text(
        'import Darwin\n'
        'guard CommandLine.arguments.dropFirst().first == "--messages" else { exit(1) }\n'
        'exit(MessagesCLI.run(Array(CommandLine.arguments.dropFirst(2))))\n',
        encoding="utf-8",
    )
    binary = root / "messages-check"
    build = subprocess.run([
        "xcrun", "swiftc", "-swift-version", "5", "-D", "AIFACE_TESTS",
        "-o", binary, ROOT / "app/macos/Messages.swift", main,
    ], capture_output=True, text=True, timeout=120)
    if build.returncode:
        raise RuntimeError(build.stderr)
    return binary


def verify(binary, root):
    db = root / "chat #%? café.db"
    now = make_fixture(db)
    original = hashlib.sha256(db.read_bytes()).digest()
    tmp = root / "tmp"
    tmp.mkdir()
    forbidden = root / "private-strings"
    private_strings = [PHONE, OTHER_PHONE, "+1 (408) 555-0456", EMAIL, QUOTED_EMAIL, *GUIDS.values()]
    forbidden.write_text("\n".join(private_strings) + "\n", encoding="utf-8")

    def run(days="7", options=None, database=db, *, raw=None):
        if raw is None:
            raw = "" if options is None else json.dumps(options)
        result = subprocess.run(
            [binary, "--messages", "chats", days], input=raw, capture_output=True, text=True,
            env={**os.environ, "AIFACE_MESSAGES_DB": str(database), "TMPDIR": str(tmp)},
            check=True, timeout=10,
        )
        assert result.stderr == "", result.stderr
        assert list(tmp.iterdir()) == [], list(tmp.iterdir())
        decoded = json.loads(result.stdout)
        strings = [result.stdout]
        if isinstance(decoded, list):
            for row in decoded:
                strings.extend((row["name"], row["preview"]))
                strings.extend(person["name"] for person in row["people"])
        grep = subprocess.run(["/usr/bin/grep", "-Fq", "-f", forbidden],
                              input="\n".join(strings), text=True, timeout=10)
        assert grep.returncode == 1, "a fixture phone, email or GUID escaped Swift (or grep failed)"
        return decoded

    def ids(rows):
        return [row["chat"] for row in rows]

    rows = run()
    assert ids(rows) == [104, 102, 101, 107, 108, 110], rows
    email, group, sms, unnamed_group, single_handle_group, empty_group = rows
    assert sms == {
        "chat": 101, "name": "연락처 [전화번호]", "group": False, "service": "SMS", "last": now - 300,
        "unread": 2, "people": [{"id": "p11", "name": "모르는 번호 (…0123)"}],
        "short": False, "preview": "최신 초 단위 문자",
    }, sms
    assert email == {
        "chat": 104, "name": "모르는 이메일 (…@example.test)", "group": False, "service": "RCS",
        "last": now - 200 + 0.6, "unread": 1, "people": [{"id": "p12", "name": "모르는 이메일 (…@example.test)"}],
        "short": False, "preview": "[이메일] · [이메일] · [전화번호] · [대화 ID] · 방[대화 ID]",
    }, email
    assert (group["name"], group["group"], group["service"], group["preview"]) == ("실험 그룹", True, "iMessage", ""), group
    assert [person["id"] for person in group["people"]] == ["p11", "p12"], group
    assert unnamed_group["group"] and not unnamed_group["short"] and unnamed_group["unread"] == 0, unnamed_group
    assert unnamed_group["name"] == "모르는 번호 (…2345), 모르는 번호 (…0456)", unnamed_group
    assert single_handle_group["group"] and not single_handle_group["short"], single_handle_group
    assert empty_group["group"] and empty_group["people"] == [] and empty_group["name"] == "그룹 대화", empty_group
    assert ids(run("10")) == [104, 102, 101, 107, 108, 110, 105]
    assert ids(run(options={"hidden": [104, 102, 103], "limit": 1})) == [101]
    assert ids(run(options={"hidden": [*range(1000, 2100), 104]})) == [102, 101, 107, 108, 110]
    assert ids(run(options={"groups": False})) == [104, 101]
    assert ids(run(options={"groups": False, "hidden": [104], "limit": 1})) == [101]
    shown = run(options={"hide_short": False, "groups": False})
    assert ids(shown) == [103, 106, 104, 101], shown
    for row, code, person in zip(shown, ("12345", "234567"), ("p13", "p15")):
        label = f"서비스 문자 ({code})"
        assert row["short"] and row["name"] == label and row["people"] == [{"id": person, "name": label}], row
    assert run(options={"limit": 0}) == []
    assert run("0") == {"error": "usage"}
    assert run(raw="{") == {"error": "usage"}
    assert run(options={"hidden": ["104"]}) == {"error": "usage"}
    assert run(options={"limit": -1}) == {"error": "usage"}
    assert run(database=root / "missing.db") == {"error": "missing"}
    assert hashlib.sha256(db.read_bytes()).digest() == original

    wal_db = root / "wal.db"
    with closing(sqlite3.connect(db)) as source:
        sql = "\n".join(source.iterdump())
    subprocess.run(
        [sys.executable, "-c",
         "import os, sqlite3, sys\n"
         "db = sqlite3.connect(sys.argv[1])\n"
         "db.execute('PRAGMA journal_mode=wal')\n"
         "db.execute('PRAGMA wal_autocheckpoint=0')\n"
         "db.executescript(sys.stdin.read())\n"
         "os._exit(0)\n", wal_db],
        input=sql, text=True, check=True, timeout=10,
    )
    wal = root / "wal.db-wal"
    shm = root / "wal.db-shm"
    shm.unlink()
    wal_original = (wal_db.read_bytes(), wal.read_bytes())
    assert run(database=wal_db) == rows
    assert not shm.exists() and (wal_db.read_bytes(), wal.read_bytes()) == wal_original

    legacy = root / "legacy.db"
    make_fixture(legacy, legacy=True, now=now)
    rows = run(database=legacy)
    assert ids(rows) == [104, 102, 101, 107, 110], rows
    assert ids(run(options={"groups": False}, database=legacy)) == [104, 101, 110]
    assert all(row["preview"] == "" and row["unread"] == 0 and row["service"] == "iMessage" for row in rows), rows
    with closing(sqlite3.connect(legacy)) as connection, connection:
        connection.execute("ALTER TABLE message ADD COLUMN is_read INTEGER DEFAULT 0")
    assert run(database=legacy) == rows


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        verify(build_cli(root), root)
