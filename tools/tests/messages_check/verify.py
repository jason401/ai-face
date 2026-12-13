"""Exercise --messages against temporary databases with an AIFACE_TESTS binary."""
import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unicodedata
from contextlib import closing
from pathlib import Path

if __package__:
    from .make_fixture import (ATTACHMENT_PATH, EDIT_GUID, EMAIL, FALLBACK_TEXT, GUIDS, OTHER_PHONE, PHONE,
                               QUOTED_EMAIL, make_fixture, make_read_fixture, make_search_fixture)
else:
    from make_fixture import (ATTACHMENT_PATH, EDIT_GUID, EMAIL, FALLBACK_TEXT, GUIDS, OTHER_PHONE, PHONE,
                              QUOTED_EMAIL, make_fixture, make_read_fixture, make_search_fixture)

ROOT = Path(__file__).resolve().parents[3]
CONTACTS = Path(__file__).with_name("contacts.json")


def build_cli(root):
    main = root / "main.swift"
    main.write_text(
        'import Darwin\n'
        'import Foundation\n'
        'if CommandLine.arguments.count == 2 {\n'
        '    switch CommandLine.arguments[1] {\n'
        '    case "--fixture-archive":\n'
        '        let body = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)\n'
        '        FileHandle.standardOutput.write(NSArchiver.archivedData(withRootObject: NSAttributedString(string: body)))\n'
        '        exit(0)\n'
        '    case "--fixture-fallback", "--fixture-native":\n'
        '        let input = FileHandle.standardInput.readDataToEndOfFile()\n'
        '        let body = CommandLine.arguments[1] == "--fixture-fallback"\n'
        '            ? MessagesAccess.fixtureTypedstreamBody(input) : AIFaceUnarchiveMessageBody(input)\n'
        '        FileHandle.standardOutput.write(try JSONEncoder().encode(body))\n'
        '        exit(0)\n'
        '    case "--fixture-redact":\n'
        '        let texts = try JSONDecoder().decode([String].self, from: FileHandle.standardInput.readDataToEndOfFile())\n'
        '        FileHandle.standardOutput.write(try JSONEncoder().encode(texts.map(MessagesAccess.fixtureRedacted)))\n'
        '        exit(0)\n'
        '    default: break\n'
        '    }\n'
        '}\n'
        'if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--fixture-person" {\n'
        '    let people = try MessagesAccess.fixturePeople()\n'
        '    let id = CommandLine.arguments[2]\n'
        '    let encoder = JSONEncoder()\n'
        '    let data = try id == "me" ? encoder.encode(people.person(handle: 11, isFromMe: true))\n'
        '        : encoder.encode(people.handles(for: id))\n'
        '    print(String(decoding: data, as: UTF8.self))\n'
        '    exit(0)\n'
        '}\n'
        'guard CommandLine.arguments.dropFirst().first == "--messages" else { exit(1) }\n'
        'exit(MessagesCLI.run(Array(CommandLine.arguments.dropFirst(2))))\n',
        encoding="utf-8",
    )
    binary = root / "messages-check"
    bridge = root / "MessagesArchive.o"
    build = subprocess.run([
        "xcrun", "clang", "-fobjc-arc", "-c", ROOT / "app/macos/MessagesArchive.m", "-o", bridge,
    ], capture_output=True, text=True, timeout=120)
    if build.returncode:
        raise RuntimeError(build.stderr)
    build = subprocess.run([
        "xcrun", "swiftc", "-swift-version", "5", "-D", "AIFACE_TESTS",
        "-import-objc-header", ROOT / "app/macos/MessagesArchive.h", bridge,
        "-o", binary, ROOT / "app/macos/Messages.swift", ROOT / "app/macos/SQLiteCopy.swift", main,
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
    private_strings = [
        PHONE, OTHER_PHONE, "+1 (408) 555-0456", EMAIL, QUOTED_EMAIL, *GUIDS.values(),
        "+61255500200", "+821234567890", "+441234567890", "1234567890", "777-7777", "1777-7777",
        "+16505555555", "visible.person@example.test", "+1 (650) 555-9999",
    ]
    fixture = json.loads(CONTACTS.read_text(encoding="utf-8"))
    for card in fixture["cards"]:
        private_strings.extend(phone for phone in card["phones"] if not phone.isdecimal() or len(phone) > 6)
        private_strings.extend(card["emails"])
    forbidden.write_text("\n".join(private_strings) + "\n", encoding="utf-8")

    def run(days="7", options=None, database=db, *, raw=None, contacts=""):
        if raw is None:
            raw = "" if options is None else json.dumps(options)
        result = subprocess.run(
            [binary, "--messages", "chats", days], input=raw, capture_output=True, text=True,
            env={**os.environ, "AIFACE_MESSAGES_DB": str(database),
                 "AIFACE_MESSAGES_CONTACTS": str(contacts), "TMPDIR": str(tmp)},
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

    directory_db = root / "directory.db"
    make_fixture(directory_db, now=now)
    with closing(sqlite3.connect(directory_db)) as connection, connection:
        extra_handles = {
            3: "+61255500200",  # canonical ID, even without a chat
            16: "+821234567890",
            17: "+441234567890",  # same final 10 digits, different explicit country code
            18: "1234567890",
            19: "777-7777",
            20: "1777-7777",  # both shorter than ten digits, so no suffix match
            21: "private.name@name.test",
            22: "literal.suffix@name.test",
            23: "blank@name.test",
            24: "+16505555555",
        }
        connection.executemany("INSERT INTO handle VALUES (?, ?)", extra_handles.items())
        for handle in extra_handles.keys() - {3}:
            chat = 200 + handle
            connection.execute("INSERT INTO chat (ROWID, style) VALUES (?, 45)", (chat,))
            connection.execute("INSERT INTO chat_handle_join VALUES (?, ?)", (chat, handle))
            connection.execute("INSERT INTO message (ROWID, date) VALUES (?, ?)", (chat, now - 978_307_200 - 800))
            connection.execute("INSERT INTO chat_message_join VALUES (?, ?)", (chat, chat))

    def with_contacts(options=None, *, contacts=CONTACTS, days="7"):
        return run(days, options, database=directory_db, contacts=contacts)

    def person(row, name):
        return {"id": f"p{row}", "name": name}

    mapped = {row["chat"]: row for row in with_contacts(days="10")}
    for chat in (101, 102, 104, 105, 219):
        assert mapped[chat]["people"] == [person(3, "김민수")], mapped[chat]
    assert mapped[101]["name"] == "연락처 [전화번호]", mapped[101]
    assert mapped[104]["name"] == mapped[105]["name"] == "김민수"
    assert mapped[102]["name"] == "실험 그룹"
    assert mapped[107]["people"] == [person(13, "모르는 번호 (…2345)"), person(3, "김민수")]
    assert mapped[108]["people"] == [person(13, "모르는 번호 (…2345)")]
    assert mapped[216]["people"] == mapped[218]["people"] == [person(16, "김민수 (2)")]
    assert mapped[217]["people"] == [person(17, "모르는 번호 (…7890)")]
    assert mapped[220]["people"] == [person(20, "모르는 번호 (…7777)")]
    assert mapped[221]["name"] == "Lab [이메일] [전화번호]"
    assert mapped[222]["name"] == "김민수 (2) (2)"
    assert mapped[223]["name"] == "이름 없는 연락처"
    assert mapped[224]["people"] == [person(3, "김민수")]
    assert ids(with_contacts({"query": "민수", "limit": 2})) == [104, 102]
    assert ids(with_contacts({"query": "  실험  ", "limit": 1})) == [102]
    assert ids(with_contacts({"query": "민수 (2)", "limit": 3})) == [222, 218, 216]
    assert with_contacts({"query": "민수", "limit": 0}) == []
    assert ids(with_contacts({"query": "  lAB ", "limit": 1})) == [221]
    assert ids(with_contacts({"query": "민수", "hidden": [104], "groups": False, "limit": 1})) == [101]
    assert ids(with_contacts({"query": "   "})) == ids(with_contacts())
    assert with_contacts({"query": "visible.person@example.test"}) == []
    assert with_contacts({"query": "없는 검색어"}) == []
    assert with_contacts({"query": 1}) == {"error": "usage"}
    assert with_contacts({"query": "서비스 문자"}) == []
    shown = with_contacts({"query": "서비스 문자", "hide_short": False})
    assert ids(shown) == [103, 106]
    assert shown[0]["people"] == [person(13, "서비스 문자 (12345)")]

    overridden = root / "disabled-contacts.json"
    for status in ("denied", "not_determined"):
        overridden.write_text(json.dumps({**fixture, "status": status}), encoding="utf-8")
        unmapped = {row["chat"]: row for row in with_contacts(contacts=overridden)}
        assert unmapped[101]["people"] == [person(11, "모르는 번호 (…0123)")]
        assert unmapped[104]["people"] == [person(12, "모르는 이메일 (…@example.test)")]
        assert len(unmapped[102]["people"]) == 2
        assert with_contacts({"query": "김민수"}, contacts=overridden) == []

    def resolve(person_id):
        result = subprocess.run(
            [binary, "--fixture-person", person_id], capture_output=True, text=True, check=True, timeout=10,
            env={**os.environ, "AIFACE_MESSAGES_DB": str(directory_db),
                 "AIFACE_MESSAGES_CONTACTS": str(CONTACTS), "TMPDIR": str(tmp)},
        )
        assert result.stderr == "", result.stderr
        return json.loads(result.stdout)

    assert resolve("p3") == [3, 11, 12, 14, 19, 24]
    assert resolve("p16") == [16, 18]
    assert resolve("p17") == [17]
    assert resolve("p11") is None
    assert resolve("me") == {"id": "me", "name": "나"}


def verify_read(binary, root):
    db = root / "read.db"
    tmp = root / "tmp"
    tmp.mkdir()
    env = {**os.environ, "AIFACE_MESSAGES_DB": str(db),
           "AIFACE_MESSAGES_CONTACTS": str(CONTACTS), "TMPDIR": str(tmp)}

    def invoke(args, raw=b"", overrides=None):
        result = subprocess.run([binary, *args], input=raw, capture_output=True, check=True,
                                env={**env, **(overrides or {})}, timeout=10)
        assert result.stderr == b"", result.stderr
        assert list(tmp.iterdir()) == [], list(tmp.iterdir())
        return result.stdout

    def archive(body):
        return invoke(["--fixture-archive"], body.encode("utf-8"))

    now, truncated = make_read_fixture(db, archive)
    original = db.read_bytes()
    forbidden = [
        PHONE, EMAIL, ATTACHMENT_PATH, "/test-only/private-directory/", EDIT_GUID, "opaque-read-chat-key",
        "reaction quoted text", "reaction removal text", "custom reaction text",
        "private unsent content", "private group event", "unsent.pdf", "\ufffc",
    ]

    def strings(value):
        if isinstance(value, str):
            yield value
        elif isinstance(value, list):
            for item in value:
                yield from strings(item)
        elif isinstance(value, dict):
            yield from strings(list(value.values()))

    def cli(*args, raw=b"", overrides=None):
        result = json.loads(invoke(["--messages", *args], raw, overrides))
        for value in strings(result):
            assert not any(private in value for private in forbidden), value
        return result

    def read(*args, chat="201", **kwargs):
        return cli("read", chat, *args, **kwargs)

    edited = "[edited] 수정 🧪 [전화번호] [이메일] [대화 ID] [메시지 ID]"
    attachment = "[attachment: 사진.jpg (image/jpeg), not opened]\n[attachment: unknown (unknown), not opened]"

    def message(id, age, text, *, sender="김민수", person="p11", service="iMessage"):
        return dict(id=id, time=now - age, **{"from": sender}, person=person, text=text, service=service)

    expected = [
        message(2011, 90, "원문", sender="나", person=None, service="SMS"),
        message(2018, 79.5, "안녕 👋 세상", service="RCS"),
        message(2014, 70, FALLBACK_TEXT),
        message(2012, 60, "(text could not be decoded)"),
        message(2013, 60, "빈 text에서 복구한 본문", sender="알 수 없는 발신자", person=None),
        message(2015, 50, "[unsent]"),
        message(2016, 40, "[group event]"),
        message(2017, 30, attachment),
        message(2019, 20, edited),
    ]
    assert read() == {"messages": expected, "undecoded": 1}
    assert read("--limit", "3") == {"messages": expected[6:], "older": 2016, "undecoded": 0}
    assert read("--before", "2016", "--limit", "3") == {"messages": expected[3:6], "older": 2012, "undecoded": 1}
    assert read("--limit", "3", "--before", "2012") == {"messages": expected[:3], "undecoded": 0}
    assert read("--before", "2013") == {"messages": expected[:4], "undecoded": 1}
    assert read("--before", "2011") == {"messages": [], "undecoded": 0}
    assert read("--include-tapbacks") == {
        "messages": [*expected[:3], message(2020, 65, "[reacted ❤️]"), *expected[3:],
                     message(2021, 10, "[removed reaction ❤️]"), message(2022, 5, "[removed reaction]")],
        "undecoded": 1,
    }
    assert read("--limit", "1", "--include-tapbacks") == {
        "messages": [message(2022, 5, "[removed reaction]")], "older": 2022, "undecoded": 0,
    }
    unknown = read(overrides={"AIFACE_MESSAGES_CONTACTS": ""})["messages"]
    assert (unknown[1]["from"], unknown[1]["person"]) == ("모르는 이메일 (…@example.test)", "p12")
    assert (unknown[2]["from"], unknown[2]["person"]) == ("모르는 번호 (…0123)", "p11")
    assert read(chat="203") == {"messages": [], "undecoded": 0}
    assert read(chat="800") == read("--before", "3000") == read(raw=b'{"hidden":[201]}') == {"error": "not_found"}
    assert read(raw=b'{"hidden":[202]}') == {"messages": expected, "undecoded": 1}
    assert read(raw=b'{"hidden":[201]}', overrides={"AIFACE_MESSAGES_DB": ""}) == {"error": "not_found"}
    assert read(raw=b'{"hidden":["201"]}') == read(raw=b"{") == {"error": "usage"}
    for args in (("--limit", "0"), ("--limit", "-1"), ("--before",), ("--before", "0"), ("extra",),
                 ("--limit", "3", "--limit", "3"), ("--include-tapbacks", "--include-tapbacks")):
        assert read(*args) == {"error": "usage"}, args
    assert read(chat="iMessage;-;private") == {"error": "usage"}

    bulk = read(chat="202")
    assert bulk["older"] == 3155 and [row["id"] for row in bulk["messages"]] == list(range(3155, 3205))
    bulk = read("--limit", "250", chat="202")
    assert bulk["older"] == 3005 and [row["id"] for row in bulk["messages"]] == list(range(3005, 3205))
    older = read("--before", str(bulk["older"]), chat="202")
    assert "older" not in older and [row["id"] for row in older["messages"]] == list(range(3000, 3005))
    blank_and_long = read(chat="204")
    assert blank_and_long["undecoded"] == 0
    assert [row["text"] for row in blank_and_long["messages"]] == ["", "🧪" * 8_000]
    previews = {row["chat"]: row for row in cli("chats", "7")}
    assert (previews[201]["preview"], previews[201]["last"]) == (edited, now - 5)
    assert previews[204]["preview"] == "🧪" * 8_000
    show_short = b'{"hide_short":false}'
    listed = {row["chat"]: row for row in cli("chats", "7", raw=show_short)}
    for chat, hidden_label in ((103, "모르는 번호 (…2345)"), (106, "모르는 번호 (…4567)")):
        sender = read(chat=str(chat), raw=show_short)["messages"][0]
        assert (sender["from"], sender["person"]) == (listed[chat]["name"], listed[chat]["people"][0]["id"])
        assert read(chat=str(chat))["messages"][0]["from"] == hidden_label
    for chat in (107, 108):
        assert read(chat=str(chat), raw=show_short)["messages"][0]["from"] == "모르는 번호 (…2345)"
    # The chat list's choices also close a chat to read by ID.
    assert read(raw=b'{"groups":false}') == {"error": "not_found"}
    assert read(raw=b'{"groups":true}') == {"messages": expected, "undecoded": 1}
    assert read(chat="202", raw=b'{"groups":false}') == read(chat="202")
    for chat in (103, 106):
        assert read(chat=str(chat), raw=b'{"hide_short":true}') == {"error": "not_found"}
    assert read(chat="108", raw=b'{"hide_short":true}')["messages"]

    legacy = root / "legacy.db"
    make_fixture(legacy, legacy=True, now=now)
    legacy_page = read("--limit", "1", chat="101", overrides={"AIFACE_MESSAGES_DB": str(legacy)})
    assert legacy_page == {
        "messages": [message(3, 300, "", sender="알 수 없는 발신자", person=None)], "older": 3, "undecoded": 0,
    }

    def decode(mode, data):
        return json.loads(invoke([mode], data))

    assert decode("--fixture-native", truncated) is None
    assert decode("--fixture-fallback", truncated) == FALLBACK_TEXT
    for body in ("", "한글과 👩‍🔬", "a" * 127, "a" * 128, "a" * 65_535, "a" * 65_536):
        data = archive(body)
        assert decode("--fixture-fallback", data) == body
    # Encoders can use an unsigned literal outside the reserved tag range 0x80–0x91.
    compact_body = "a" * 146
    compact_archive = archive(compact_body).replace(b"\x2b\x81\x92\x00" + b"a" * 146,
                                                     b"\x2b\x92" + b"a" * 146, 1)
    assert decode("--fixture-fallback", compact_archive) == compact_body
    assert decode("--fixture-fallback", truncated[:-1]) is None
    assert decode("--fixture-fallback", truncated.replace("대".encode(), b"\xff\xff\xff", 1)) is None
    assert decode("--fixture-fallback", b"broken NSString") is None
    assert db.read_bytes() == original


def verify_search(binary, root):
    db = root / "search.db"
    tmp = root / "tmp"
    tmp.mkdir()
    env = {**os.environ, "AIFACE_MESSAGES_DB": str(db),
           "AIFACE_MESSAGES_CONTACTS": str(CONTACTS), "TMPDIR": str(tmp)}

    def invoke(args, raw=b"", overrides=None):
        result = subprocess.run([binary, *args], input=raw, capture_output=True, check=True,
                                env={**env, **(overrides or {})}, timeout=10)
        assert result.stderr == b"", result.stderr
        assert list(tmp.iterdir()) == [], list(tmp.iterdir())
        return result.stdout

    now = make_search_fixture(db, lambda body: invoke(["--fixture-archive"], body.encode("utf-8")))
    original = db.read_bytes()
    forbidden = [
        PHONE, OTHER_PHONE, EMAIL, QUOTED_EMAIL, *GUIDS.values(), ATTACHMENT_PATH, EDIT_GUID,
        "opaque-read-chat-key", "reaction quoted text", "private unsent content", "private group event",
        "\ufffc", "12345", "234567",
    ]

    def search(query=None, days="7", *, raw=None, overrides=None, allow_short=False, **options):
        if raw is None:
            raw = json.dumps({**({} if query is None else {"q": query}), **options}).encode()
        result = json.loads(invoke(["--messages", "search", days], raw, overrides))
        text = json.dumps(result, ensure_ascii=False)
        for private in forbidden[:-2] if allow_short else forbidden:
            assert private not in text, (private, text)
        return result

    def ids(result):
        return [hit["id"] for hit in result["results"]]

    # A word that exists only in attributedBody, with the sender and chat labels resolved in Swift.
    assert search("복구한") == {"results": [{
        "chat": 201, "chat_name": "김민수", "id": 2013, "time": now - 60, "from": "알 수 없는 발신자",
        "person": None, "snippet": "빈 text에서 복구한 본문",
    }], "more": False, "undecoded": 1}
    assert ids(search("TEXT에서")) == [2013]
    assert ids(search("세상")) == [2018]  # U+FFFC removed before matching
    assert ids(search("TYPEDSTREAM 대체")) == [2014]  # typedstream fallback decoder
    assert ids(search("mixed case")) == [4007]  # ASCII query: the LIKE prefilter keeps rows without text
    assert ids(search("ascii only")) == [4008]  # text wins over attributedBody
    assert search("ascii only")["results"][0]["snippet"] == "Ascii Only Text"
    assert ids(search(":\\temp_100%")) == [4003]  # LIKE wildcards and the escape character are literal
    assert search("%%")["results"] == search("__")["results"] == []
    nfd = search("검색 nfd")
    assert ids(nfd) == [4002] and unicodedata.normalize("NFC", nfd["results"][0]["snippet"]) == "한글 검색 NFD 문장"
    edited = search("수정 🧪")["results"]
    assert [hit["snippet"] for hit in edited] == ["[edited] 수정 🧪 [전화번호] [이메일] [대화 ID] [메시지 ID]"], edited
    long = search("목표단어")["results"][0]["snippet"]
    assert long == "…" + "가" * 78 + "목표단어" + "나" * 78 + "…", long
    # A wider window on request (Python hides codes in it before cutting), at most 2,000 characters.
    wide = search("목표단어", width=300)["results"][0]["snippet"]
    assert wide == "…" + "가" * 148 + "목표단어" + "나" * 148 + "…", wide
    whole = search("목표단어", width=5000)["results"][0]["snippet"]
    assert whole == "가" * 200 + "목표단어" + "나" * 200, whole
    assert search("목표단어", width=10)["results"][0]["snippet"] == long
    assert ids(search("split word")) == [4009]  # the LIKE prefilter drops U+FFFC as the decoder does
    # A placeholder never matches, even when the hidden value contained the query.
    assert [hit["snippet"] for hit in search("이메일")["results"]] == ["보낸 [이메일] 다시 이메일로"]
    assert ids(search("메일")) == [4011]
    assert search("[이메일]")["results"] == search("전화번호")["results"] == []
    tail = search("끝단어")["results"]
    assert [hit["id"] for hit in tail] == [4012] and tail[0]["snippet"] == "…" + "라" * 156 + " 끝단어", tail

    # Reactions, unsent messages, group events, attachments and redacted values never match.
    for query in ("quoted", "unsent", "private", "group event", "payload", "사진.jpg", "555", "example.test",
                  "opaque", "SMS;-;"):
        assert search(query)["results"] == [], query

    # Hidden chats, chat filter, groups and short codes.
    assert search("복구한", hidden=[201])["results"] == []
    assert search("복구한", chat=201, hidden=[201]) == {"error": "not_found"}
    assert search("복구한", chat=999) == {"error": "not_found"}
    assert search("복구한", chat=202)["results"] == []
    assert ids(search("복구한", chat=201)) == [2013]
    assert search("복구한", groups=False)["results"] == []
    assert ids(search("문자")) == [3, 4, 2]
    assert ids(search("문자", groups=False)) == [3, 4, 2]
    shown = search("문자", hide_short=False, allow_short=True)["results"]
    assert [hit["id"] for hit in shown] == [6, 9, 3, 4, 2], shown
    assert [(hit["chat_name"], hit["from"], hit["person"]) for hit in shown[:2]] == [
        ("서비스 문자 (12345)", "서비스 문자 (12345)", "p13"), ("서비스 문자 (234567)", "서비스 문자 (234567)", "p15"),
    ]
    assert [(hit["chat_name"], hit["from"]) for hit in shown[2:]] == [
        ("연락처 [전화번호]", "알 수 없는 발신자"), ("연락처 [전화번호]", "알 수 없는 발신자"), ("연락처 [전화번호]", "나"),
    ]

    # Period boundaries: the window ends now and starts exactly days * 24 h ago.
    assert ids(search("경계", "2")) == [4005]
    assert ids(search("경계", "3")) == [4005, 4006]
    assert ids(search("기간 밖")) == []
    assert ids(search("기간 밖", "10")) == [1, 8]
    assert search("미래", "60")["results"] == []

    # A person is an ID, a name resolved in Swift, or "me". Sent and joined chats both count.
    for person in ("p11", "민수", " 김민수 "):
        assert ids(search("문자", person=person)) == [3, 4, 2], person
        assert ids(search("참여 없이", person=person)) == [4004], person
        assert ids(search("단축", person=person)) == [10], person
    assert ids(search("문자", person="me")) == [2]
    assert ids(search("단축", person="p13")) == [10]
    assert search("참여 없이", person="p13")["results"] == []
    assert ids(search("참여 없이")) == [4004]
    for person in ("엄마", "p12", "p999", "0123", "example"):
        assert search("문자", person=person) == {"error": "not_found"}, person
    no_contacts = {"AIFACE_MESSAGES_CONTACTS": ""}
    assert search("문자", person="민수", overrides=no_contacts) == {"error": "not_found"}
    assert ids(search("문자", person="p11", overrides=no_contacts)) == [3, 4, 2]
    assert search("복구한", overrides=no_contacts)["results"][0]["chat_name"] == (
        "모르는 번호 (…0123), 모르는 이메일 (…@example.test)")

    # Limits.
    bulk = search("BULK")
    assert len(bulk["results"]) == 200 and bulk["more"] is True
    assert ids(bulk) == list(range(3204, 3004, -1))
    assert search("bulk", limit=300)["results"] == bulk["results"]
    assert search("bulk", limit=5) == {**search("bulk", limit=5), "more": True}
    assert ids(search("bulk", limit=5)) == [3204, 3203, 3202, 3201, 3200]
    assert search("bulk", limit=0) == {"results": [], "more": False, "undecoded": 0}

    # The query is never accepted from argv.
    valid = json.dumps({"q": "복구한"}).encode()
    for args, raw in ((["search", "7", "복구한"], valid), (["search"], valid), (["search", "0"], valid),
                      (["search", "61"], valid), (["search", "seven"], valid), (["search", "7"], b""),
                      (["search", "7"], b"{")):
        assert json.loads(invoke(["--messages", *args], raw)) == {"error": "usage"}, args
    for options in ({}, {"q": "복"}, {"q": "  복  "}, {"q": 12}, {"q": "가" * 201}, {"q": "문자", "limit": -1},
                    {"q": "문자", "chat": 0}, {"q": "문자", "chat": "201"}, {"q": "문자", "person": "  "},
                    {"q": "문자", "hidden": ["201"]}, {"q": "문자", "person": 11}):
        assert search(raw=json.dumps(options).encode()) == {"error": "usage"}, options
    assert ids(search(raw=json.dumps({"q": "문자", "chat": None, "person": None}).encode())) == [3, 4, 2]
    longest = search("가" * 200, "60")["results"]
    assert [(hit["id"], hit["snippet"]) for hit in longest] == [(4001, "가" * 160 + "…")], longest
    assert ids(search("문자", "60")) == [3, 4, 2, 1]

    legacy = root / "legacy.db"
    make_fixture(legacy, legacy=True, now=now)
    assert search("문자", overrides={"AIFACE_MESSAGES_DB": str(legacy)}) == {
        "results": [], "more": False, "undecoded": 0}
    assert search("문자", overrides={"AIFACE_MESSAGES_DB": str(root / "missing.db")}) == {"error": "missing"}
    assert db.read_bytes() == original


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        binary = build_cli(root)
        verify(binary, root)
        read_root = root / "read"
        read_root.mkdir()
        verify_read(binary, read_root)
        search_root = root / "search"
        search_root.mkdir()
        verify_search(binary, search_root)
