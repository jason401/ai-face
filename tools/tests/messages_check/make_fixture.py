"""Generate a synthetic chat.db for an AIFACE_TESTS build."""
import argparse
import sqlite3
import time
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


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=Path)
    parser.add_argument("--legacy", action="store_true", help="omit optional chat and message columns")
    args = parser.parse_args()
    make_fixture(args.database, legacy=args.legacy)
