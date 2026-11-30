"""Generate a synthetic chat.db for an AIFACE_TESTS build."""
import argparse
import sqlite3
import time
import unicodedata
from contextlib import closing
from pathlib import Path

APPLE_EPOCH = 978_307_200
PHONE = "+16505550123"
OTHER_PHONE = "+14085550456"
EMAIL = "fixture.person@example.test"
QUOTED_EMAIL = '"fixture contact"@[192.0.2.1]'
SHORT = "12345"
OTHER_SHORT = "234567"
GUIDS = {
    101: f"SMS;-;{PHONE}",
    102: "any;+;chat-private-group",
    103: f"SMS;-;{SHORT}",
    104: "opaque-private-chat-key",
    105: f"iMessage;-;{OTHER_PHONE}",
}
ATTACHMENT_PATH = "/Users/synthetic/Library/Messages/Attachments/private/payload.jpg"
EDIT_GUID = "opaque-private-message-key"
FALLBACK_TEXT = "typedstream 대체 경로 👩‍🔬 " * 8
LONG_SEARCH_TEXT = "가" * 200 + "목표단어" + "나" * 200


def make_fixture(path, *, legacy=False, now=None):
    """Create a new database and return the Unix time used to generate dates."""
    now = int(time.time()) if now is None else now
    apple_now = now - APPLE_EPOCH
    path.open("xb").close()
    with closing(sqlite3.connect(path)) as db, db:
        chat_columns = "" if legacy else ", guid TEXT, style INTEGER, display_name TEXT, service_name TEXT"
        message_columns = "" if legacy else ", text TEXT, service TEXT, is_from_me INTEGER, is_read INTEGER"
        db.executescript(f"""
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY{chat_columns});
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY, date INTEGER{message_columns});
            CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER, UNIQUE (chat_id, handle_id));
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, UNIQUE (chat_id, message_id));
            CREATE INDEX message_date ON message (date);
            CREATE INDEX chat_message_lookup ON chat_message_join (message_id, chat_id);
        """)
        db.executemany("INSERT INTO handle VALUES (?, ?)", enumerate(
            (PHONE, EMAIL, SHORT, OTHER_PHONE, OTHER_SHORT), start=11))

        # Chat 108 has a group style with a single handle. Chat 107 falls back to its roster.
        for chat, style, name, service, people in (
            (101, 45, f"  연락처 {PHONE}  ", "iMessage", [11]),
            (102, 43, "실험 그룹", "iMessage", [12, 11]),
            (103, 45, "서비스 이름", "SMS", [13]),
            (104, None, "", "SMS", [12]),
            (105, 45, None, "iMessage", [14]),
            (106, 45, None, "SMS", [15]),
            (107, None, None, None, [13, 14]),
            (108, 43, None, "iMessage", [13]),
            (109, 45, None, "SMS", [11]),
            (110, 43, None, "iMessage", []),
        ):
            if legacy:
                db.execute("INSERT INTO chat VALUES (?)", (chat,))
            else:
                db.execute("INSERT INTO chat VALUES (?, ?, ?, ?, ?)",
                           (chat, GUIDS.get(chat), style, name, service))
            db.executemany("INSERT INTO chat_handle_join VALUES (?, ?)", ((chat, handle) for handle in people))

        for row, (chat, age, nanos, text, service, sent, read) in enumerate((
            (101, 8 * 86_400, 0, "기간 밖 안 읽은 문자", "SMS", 0, 0),
            (101, 320, 5, "더 오래된 나노초 문자", "SMS", 1, 0),
            (101, 300, None, "최신 초 단위 문자", "SMS", 0, 0),
            (101, 310, None, "읽은 문자", "SMS", 0, 1),
            (102, 200, 600_000_012, None, None, 0, 1),
            (103, 20, 0, "서비스 문자 5자리", "SMS", 0, 0),
            (104, 200, 600_000_013, f"{EMAIL} · {QUOTED_EMAIL} · +1 (408) 555-0456 · {GUIDS[104]} · 방{GUIDS[102]}",
             "rcs", 0, 0),
            (105, 9 * 86_400, None, "기간 밖 대화", "iMessage", 0, 0),
            (106, 30, None, "서비스 문자 6자리", "SMS", 0, 0),
            (107, 500, None, "그룹 단축번호", None, 0, None),
            (108, 600, None, None, None, 0, 1),
            (109, -86_400, None, "미래 날짜", "SMS", 0, 0),
            (110, 700, None, None, None, 0, 1),
        ), start=1):
            date = apple_now - age
            if nanos is not None:
                date = date * 1_000_000_000 + nanos
            if legacy:
                db.execute("INSERT INTO message VALUES (?, ?)", (row, date))
            else:
                db.execute("INSERT INTO message VALUES (?, ?, ?, ?, ?, ?)", (row, date, text, service, sent, read))
            db.execute("INSERT INTO chat_message_join VALUES (?, ?)", (chat, row))
    return now


def make_read_fixture(path, archive):
    """Add full message rows and return the clock and a body with a broken archive trailer."""
    now = make_fixture(path)
    apple_now = now - APPLE_EPOCH
    fallback = archive(FALLBACK_TEXT)
    end = fallback.index(FALLBACK_TEXT.encode()) + len(FALLBACK_TEXT.encode()) + 1
    fallback = fallback[:end]  # backing NSString intact, attributed string has no attributes or end tag

    with closing(sqlite3.connect(path)) as db, db:
        db.executescript("""
            ALTER TABLE message ADD COLUMN attributedBody BLOB;
            ALTER TABLE message ADD COLUMN associated_message_type INTEGER;
            ALTER TABLE message ADD COLUMN item_type INTEGER;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER;
            ALTER TABLE message ADD COLUMN date_edited INTEGER;
            ALTER TABLE message ADD COLUMN handle_id INTEGER;
            ALTER TABLE message ADD COLUMN guid TEXT;
            CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, transfer_name TEXT, mime_type TEXT, filename TEXT);
            CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
        """)
        db.executemany("INSERT INTO chat (ROWID, guid, style, service_name) VALUES (?, ?, ?, ?)", (
            (201, "opaque-read-chat-key", 43, "iMessage"),
            (202, None, 45, "SMS"),
            (203, None, 43, "iMessage"),
            (204, None, 45, "SMS"),
        ))
        db.executemany("INSERT INTO chat_handle_join VALUES (?, ?)", [(201, 11), (201, 12)])
        db.execute("UPDATE chat SET style = NULL WHERE ROWID = 106")  # use the single-handle fallback
        db.executemany("""
            UPDATE message SET handle_id = ? WHERE ROWID IN (
                SELECT message_id FROM chat_message_join WHERE chat_id = ?
            )
        """, [(13, 103), (15, 106), (13, 107), (13, 108)])
        rows = [
            # id, date, text, archive, reaction, event, retract, edit, sender, self, service, GUID
            (2011, apple_now - 90, "원문", b"ignored", 0, 0, 0, 0, 11, 1, "SMS", None),
            (2018, (apple_now - 80) * 10**9 + 500_000_000, None, archive("안녕 👋\ufffc 세상"),
             0, 0, 0, 0, 12, 0, "rcs", None),
            (2014, apple_now - 70, None, fallback, 0, 0, 0, 0, 11, 0, None, None),
            (2020, apple_now - 65, "reaction quoted text", None, 2000, 0, 0, 0, 12, 0, None, None),
            (2012, apple_now - 60, None, b"broken NSString", 0, 0, 0, 0, 11, 0, None, None),
            (2013, apple_now - 60, "", archive("빈 text에서 복구한 본문"),
             0, 0, 0, 0, 99, 0, None, None),
            (2015, apple_now - 50, "private unsent content", None, 0, 0, apple_now, 0, 12, 0, None, None),
            (2016, apple_now - 40, "private group event", None, 0, 1, 0, 0, 12, 0, None, None),
            (2017, apple_now - 30, None, archive("\ufffc"), 0, 0, 0, 0, 12, 0, None, None),
            (2019, (apple_now - 20) * 10**9, None,
             archive(f"수정 🧪 {PHONE} {EMAIL} opaque-read-chat-key {EDIT_GUID}"), 0, 0, 0, apple_now, 12, 0, None, EDIT_GUID),
            (2021, apple_now - 10, "reaction removal text", None, 3000, 0, 0, 0, 12, 0, None, None),
            (2022, apple_now - 5, "custom reaction text", None, 3006, 0, 0, 0, 12, 0, None, None),
            (2039, apple_now - 120, "", None, 0, 0, 0, 0, None, 0, None, None),
            (2040, apple_now - 100, "", archive("🧪" * 8_001), 0, 0, 0, 0, None, 0, None, None),
        ]
        db.executemany("""
            INSERT INTO message (ROWID, date, text, attributedBody, associated_message_type,
                                 item_type, date_retracted, date_edited, handle_id, is_from_me, service, guid)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, rows)
        db.executemany("INSERT INTO chat_message_join VALUES (?, ?)",
                       ((204 if row[0] in (2039, 2040) else 201, row[0]) for row in rows))
        db.executemany("INSERT INTO attachment VALUES (?, ?, ?, ?)", [
            (1, "/test-only/private-directory/사진.jpg", "image/jpeg", ATTACHMENT_PATH),
            (2, None, None, ATTACHMENT_PATH),
            (3, "unsent.pdf", "application/pdf", ATTACHMENT_PATH),
        ])
        db.executemany("INSERT INTO message_attachment_join VALUES (?, ?)", [(2017, 1), (2017, 2), (2015, 3)])
        db.executemany("INSERT INTO message (ROWID, date, text) VALUES (?, ?, 'bulk')",
                       ((3000 + i, apple_now - 600 + i) for i in range(205)))
        db.executemany("INSERT INTO chat_message_join VALUES (202, ?)", ((3000 + i,) for i in range(205)))
    return now, fallback


def make_search_fixture(path, archive):
    """Add search rows on top of the read fixture and return its clock."""
    now, _ = make_read_fixture(path, archive)
    apple_now = now - APPLE_EPOCH
    rows = [
        # id, chat, age, text, archive, sender
        (4001, 201, 15, None, archive(LONG_SEARCH_TEXT), 12),
        (4002, 201, 14, unicodedata.normalize("NFD", "한글 검색 NFD 문장"), None, 11),
        (4003, 201, 13, "경로 C:\\temp_100% 끝", None, 11),
        (4004, 204, 12, "참여 없이 보낸 메시지", None, 14),  # chat 204 has no roster
        (4005, 101, 2 * 86_400 - 60, "경계 안쪽", None, None),
        (4006, 101, 2 * 86_400 + 60, "경계 바깥쪽", None, None),
        (4007, 201, 11, None, archive("Mixed CASE Archive"), 12),
        (4008, 201, 9, "Ascii Only\nText", b"ignored", 12),
        (4009, 201, 8, "spl\ufffcit word", None, 12),  # ASCII text with U+FFFC inside the query
        (4010, 201, 7, "주소 이메일@example.test", None, 12),  # the query only inside a redacted address
        (4011, 201, 6, "보낸 이메일@example.test 다시 이메일로", None, 12),
        (4012, 201, 5, "라" * 9_000 + " 끝단어", None, 12),  # past the 8,000 characters read shows
    ]
    with closing(sqlite3.connect(path)) as db, db:
        db.executemany("""
            INSERT INTO message (ROWID, date, text, attributedBody, handle_id, is_from_me)
            VALUES (?, ?, ?, ?, ?, 0)
        """, ((row, apple_now - age, text, body, sender) for row, _, age, text, body, sender in rows))
        db.executemany("INSERT INTO chat_message_join VALUES (?, ?)", ((chat, row) for row, chat, *_ in rows))
    return now


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path)
    parser.add_argument("--legacy", action="store_true", help="omit optional chat and message columns")
    args = parser.parse_args()
    make_fixture(args.database, legacy=args.legacy)
