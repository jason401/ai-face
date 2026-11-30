"""Time --messages search over a synthetic 60-day chat.db with an AIFACE_TESTS build.

Usage: python3 bench_search.py [--per-day N] [--runs N]
Only synthetic data is read. The real Messages database is never opened.
"""
import argparse
import json
import os
import random
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from make_fixture import APPLE_EPOCH  # noqa: E402
from verify import build_cli  # noqa: E402

WORDS = ["회의", "점심", "내일", "사진", "논문", "실험", "meeting", "lunch", "paper", "tomorrow", "ok", "ㅋㅋ"]


def make_bench(path, archive, per_day, days=60, chats=80, seed=1):
    rng = random.Random(seed)
    templates = [" ".join(rng.choice(WORDS) for _ in range(rng.randint(3, 25))) for _ in range(200)]
    archives = [archive(body) for body in templates]
    apple_now = int(time.time()) - APPLE_EPOCH
    with closing(sqlite3.connect(path)) as db, db:
        db.executescript("""
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, style INTEGER, display_name TEXT,
                               service_name TEXT);
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY, date INTEGER, text TEXT, attributedBody BLOB,
                                  service TEXT, is_from_me INTEGER, is_read INTEGER, handle_id INTEGER,
                                  associated_message_type INTEGER, item_type INTEGER, date_retracted INTEGER,
                                  date_edited INTEGER, guid TEXT);
            CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER, UNIQUE (chat_id, handle_id));
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, UNIQUE (chat_id, message_id));
            CREATE INDEX message_date ON message (date);
            CREATE INDEX chat_message_lookup ON chat_message_join (message_id, chat_id);
        """)
        db.executemany("INSERT INTO handle VALUES (?, ?)",
                       ((i, f"+1650555{i:04d}") for i in range(1, chats + 1)))
        db.executemany("INSERT INTO chat VALUES (?, ?, 45, NULL, 'iMessage')",
                       ((i, f"iMessage;-;+1650555{i:04d}") for i in range(1, chats + 1)))
        db.executemany("INSERT INTO chat_handle_join VALUES (?, ?)", ((i, i) for i in range(1, chats + 1)))
        rows = []
        total = per_day * days
        for row in range(1, total + 1):
            chat = rng.randint(1, chats)
            index = rng.randrange(len(templates))
            stored_text = rng.random() < 0.5  # half attributedBody only, as on recent macOS
            date = (apple_now - rng.randint(60, days * 86_400 - 60)) * 1_000_000_000
            rows.append((row, date, templates[index] if stored_text else None, archives[index],
                         "iMessage", rng.random() < 0.4, 1, None if rng.random() < 0.4 else chat))
        db.executemany("""
            INSERT INTO message (ROWID, date, text, attributedBody, service, is_from_me, is_read, handle_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """, rows)
        db.executemany("INSERT INTO chat_message_join VALUES (?, ?)",
                       ((row[7] or rng.randint(1, chats), row[0]) for row in rows))
    return total


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--per-day", type=int, default=1_000)
    parser.add_argument("--runs", type=int, default=5)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        binary = build_cli(root)
        db = root / "bench.db"
        env = {**os.environ, "AIFACE_MESSAGES_DB": str(db), "AIFACE_MESSAGES_CONTACTS": "", "TMPDIR": str(root)}

        def archive(body):
            return subprocess.run([binary, "--fixture-archive"], input=body.encode(), capture_output=True,
                                  check=True, env=env).stdout

        total = make_bench(db, archive, args.per_day)
        print(f"{total} messages over 60 days, half attributedBody only")
        for query in ("논문 실험", "paper tomorrow", "없는검색어", "zzqx"):
            times, result = [], None
            for _ in range(args.runs):
                start = time.perf_counter()
                out = subprocess.run([binary, "--messages", "search", "60"], input=json.dumps({"q": query}),
                                     capture_output=True, text=True, check=True, env=env).stdout
                times.append((time.perf_counter() - start) * 1000)
                result = json.loads(out)
            print(f"q={query!r}: {len(result['results'])} hits, more={result['more']}, "
                  f"median {statistics.median(times):.0f} ms (min {min(times):.0f}, max {max(times):.0f})")


if __name__ == "__main__":
    main()
