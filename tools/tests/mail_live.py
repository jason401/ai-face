#!/usr/bin/env python3
"""Check of Mail reading (and, with --compose, drafts) against the real Mail app, before shipping a Mail change.

Runs the staged app (default: ./AI Face.update.app, after `zsh tools/build_app.sh --stage`) the way the
installed app would: started by macOS with `open -n`, so the Apple events count as AI Face's and use its
Mail permission (started from a terminal they would count as the terminal's). Same signature and bundle id
as the installed app, so no new permission prompt. Exit 1 when any step fails.

1. The app's commands: lists, mailbox ids, the covering full read, one message per mailbox. Checks the
   content too: recipients and dates of sent mail and drafts, Gmail labels and archived Gmail mail.
2. The real server code (core/aiface/mail_access.py) on top of it, with a temporary settings file (the
   user's hidden accounts, all mailboxes on): sent, drafts, all, archive, a label, mail_read.
3. --compose: four dry-run drafts (each account allowed to send x new / reply) to probe@example.invalid:
   Mail builds them, they are read back and closed unsaved (`--mail check`). Needs a one-use ticket in AI
   Face's data folder (mail-tickets), like every write; nothing is sent. On Exchange accounts Mail keeps a
   copy in Drafts anyway (said at the end, to be deleted by hand).

Reading never writes, moves, deletes or marks anything.

    python3 tools/tests/mail_live.py [--compose] [path/to/AI Face.app]
"""
import hashlib
import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'core'))
from aiface import mail_access, moods  # noqa: E402

ARGS = [a for a in sys.argv[1:] if not a.startswith('--')]
COMPOSE = '--compose' in sys.argv
APP = Path(ARGS[0]) if ARGS else ROOT / 'AI Face.update.app'
DATA = Path.home() / 'Library/Application Support/AI Face'
PROBE = 'probe@example.invalid'


def mail(*args, data=None):
    with tempfile.TemporaryDirectory() as tmp:
        out, err, inp = Path(tmp) / 'out.json', Path(tmp) / 'err.txt', Path(tmp) / 'in.json'
        inp.write_text(json.dumps(data) if data is not None else '')
        start = time.time()
        subprocess.run(['open', '-n', '-W', '--stdin', str(inp), '--stdout', str(out), '--stderr', str(err),
                        str(APP), '--args', '--mail', *args], check=True, timeout=300)
        took = time.time() - start
        text = out.read_text(errors='replace')
    try:
        return json.loads(text), took
    except ValueError:
        return {'error': 'output', 'message': text[:300]}, took


def wrapper(tmp):
    """An executable that runs the staged app through `open -n` (AI Face's Mail permission) and passes
    stdin / stdout like the app binary does for mail_access._run."""
    exe = Path(tmp) / 'AIFace'
    exe.write_text('#!/bin/zsh\nd=$(mktemp -d)\ncat > "$d/in"\n'
                   f'open -n -W --stdin "$d/in" --stdout "$d/out" --stderr "$d/err" {shlex.quote(str(APP))} '
                   '--args "$@"\ncat "$d/out"\nrm -rf "$d"\n')
    exe.chmod(0o755)
    return exe


def main():
    if not APP.exists():
        sys.exit(f'{APP} not found: run zsh tools/build_app.sh --stage first')
    failed = []

    def fail(label, why=''):
        print(f'FAIL {label}' + (f': {why}' if why else ''))
        failed.append(label)

    def step(label, *args, data=None):
        result, took = mail(*args, data=data)
        bad = isinstance(result, dict) and result.get('error')
        print(f"{'FAIL' if bad else 'ok  '} {label} ({took:.1f} s)" + (f": {result}" if bad else ''))
        if bad:
            failed.append(label)
        return (None if bad else result), took

    status, _ = step('status', 'status')
    if not status or status.get('status') not in ('allowed', 'notRunning'):
        sys.exit(f'Mail permission: {status}: allow AI Face in its settings first')
    try:
        hidden = mail_access.settings()['hidden']   # the user's choice, read only
    except Exception:
        hidden = []
    accounts, _ = step('accounts', 'accounts')
    # 60 days: what the server reads (mail_access.MAX_DAYS), so also its time.
    inbox, _ = step('inbox list, 60 days', 'messages', '60', data=hidden)

    # ----- 1. the other mailboxes, as the server reads them -----
    listed, t_ids = step('every mailbox: ids only', 'boxids', data=hidden)
    boxes = listed['boxes'] if listed else []
    for b in boxes:
        b['ids'] = [i for i in b['ids'] if isinstance(i, int)]
        b['kind'] = b['kind'] if b['kind'] in mail_access.KIND_ORDER else 'other'
    refused = [f"{b['account']}/{b['box']}" for b in boxes if b['error']]
    print(f"     {len(boxes)} mailboxes, {sum(len(b['ids']) for b in boxes)} ids"
          + (f"; refused: {', '.join(refused)}" if refused else ''))
    bad_refused = [f"{b['account']}/{b['box']} ({b['error']})" for b in boxes if b['error']
                   and not (mail_access._leaf(b['box']) in mail_access.NON_MAIL and b['error'] == '-1728')]
    if bad_refused:
        fail('mailboxes that are mail refused their ids', ', '.join(bad_refused))
    plan = mail_access._plan(boxes)
    print(f"     read in full: {', '.join(b['account'] + '/' + b['box'] for b in plan)}")
    others, t_full = step('covering full read, 60 days', 'messages', '60', '--others',
                          data=dict(hidden=hidden, boxes=plan))
    merged = []
    if others is not None:
        if others.get('failed'):
            fail('full read of a mailbox', ', '.join(others['failed']))
        seen = set()
        for m in others['messages']:
            k = (m['account'], m['box'], m['id'])
            if k in seen:
                fail('one message twice in one mailbox', str(k))
            seen.add(k)
        merged = mail_access._merge(boxes, others['messages'])
        print(f'     {len(merged)} messages after merging (ids + full read: {t_ids + t_full:.1f} s)')
        by_kind = {}
        for m in merged:
            by_kind.setdefault((m['account'], m['kind']), []).append(m)
        for (account, kind), found in sorted(by_kind.items()):
            print(f'     {account} {kind}: {len(found)}')
        for m in merged:
            if not m.get('date'):
                fail('message without a date', f"{m['account']} {m['box']} {m['subject'][:40]}")
            if m['kind'] == 'sent' and not m.get('to'):
                fail('sent mail without recipients', f"{m['account']} {m['box']} {m['subject'][:40]}")
        empty_drafts = [m for m in merged if m['kind'] == 'drafts' and not m.get('to')]
        if empty_drafts:
            print(f'     note: {len(empty_drafts)} draft(s) without recipients yet')
        gmail = {b['account'] for b in boxes if mail_access._is_copy(b['box'])
                 and mail_access._leaf(b['box']) in mail_access.ALL_MAIL_NAMES}
        for account in sorted(gmail):
            archived = [m for m in merged if m['account'] == account and m['kind'] == 'archive']
            print(f'     {account}: {len(archived)} archived (only in All Mail or labels) in 60 days')
            # every Gmail folder's ids should be inside All Mail, except Spam and Trash
            all_mail = {i for b in boxes if b['account'] == account and mail_access._is_copy(b['box'])
                        and mail_access._leaf(b['box']) in mail_access.ALL_MAIL_NAMES for i in b['ids']}
            outside = [b['box'] for b in boxes if b['account'] == account and b['kind'] not in ('junk', 'trash')
                       and set(b['ids']) - all_mail]
            if outside:
                print(f"     note: {account} mailboxes with mail not in All Mail: {', '.join(outside)}")
        multi = [m for m in merged if len([b for b in m['boxes'] if not mail_access._is_copy(b)]) >= 2]
        print(f'     {len(multi)} message(s) in 2+ mailboxes (labels), e.g. '
              + '; '.join(f"{m['kind']} {' · '.join(m['boxes'])}" for m in multi[:3]))
        for m in multi:
            if set(m['boxes']) != {b['box'] for b in boxes if b['account'] == m['account'] and m['id'] in b['ids']}:
                fail('a label lost in merging', f"{m['account']} {m['id']}")
    if inbox and inbox['messages']:
        m = inbox['messages'][0]
        step(f"read inbox message [{m['account']}]", 'read', m['account'], str(m['id']))
    per_box = {}
    for m in merged:
        per_box.setdefault((m['account'], m['box']), m)
    for (account, box), m in sorted(per_box.items()):
        step(f'read [{account}] {box} ({m["kind"]})', 'read', account, str(m['id']), box)
    if merged:
        m = merged[0]
        step(f"read [{m['account']}] by id in any mailbox", 'read', m['account'], str(m['id']), '*')

    # ----- 2. the real server code on top of the staged app -----
    with tempfile.TemporaryDirectory() as tmp:
        settings = Path(tmp) / 'settings.json'
        settings.write_text(json.dumps({'mail': {'on': True, 'all_mailboxes': True, 'hidden': hidden}}))
        with patch.object(mail_access, 'binary', return_value=wrapper(tmp)), \
                patch.object(moods, 'SETTINGS', settings):
            labels = sorted({b for m in merged for b in m.get('labels') or []})
            asks = ['sent', 'drafts', 'all', 'archive'] + labels[:2]
            for name in asks:
                start = time.time()
                try:
                    text = mail_access.messages('claude', days=60, limit=50, mailbox=name)
                except Exception as exc:
                    fail(f'mail_messages mailbox={name}', repr(exc))
                    continue
                head = text.splitlines()[0]
                print(f"ok   mail_messages mailbox={name} ({time.time() - start:.1f} s): {head}")
                if 'could not read' in head:
                    fail(f'mail_messages mailbox={name}', head)
                if name == 'sent' and ' to: ?:' in text:
                    fail('sent line without recipients')
                ids = [line.split()[1] for line in text.splitlines()[1:] if line.startswith('- #')]
                if len(ids) != len(set(ids)):
                    fail(f'mailbox={name}: one id on two lines')
                if ids and name in ('sent', 'archive') + tuple(labels[:1]):
                    try:
                        body = mail_access.read('claude', ids[0])
                        print(f"ok   mail_read {ids[0]} ({name}): {body.splitlines()[0][:60]} / "
                              f"{[x for x in body.splitlines() if x.startswith('Mailbox:')][0]}")
                    except Exception as exc:
                        fail(f'mail_read from {name}', repr(exc))
            try:
                print('ok   unknown mailbox: ' + mail_access.messages('claude', mailbox='no such box xyz')[:100])
            except Exception as exc:
                fail('unknown mailbox name', repr(exc))

    # ----- 3. dry-run drafts (--compose) -----
    if COMPOSE:
        conf = json.loads((DATA / 'settings.json').read_text()).get('mail', {})
        writers = [a for a in conf.get('send_accounts') or [] if a not in hidden
                   and any(x.get('name') == a for x in accounts or [])]
        drafts_before = {(b['account'], b['box']): set(b['ids']) for b in boxes if b['kind'] == 'drafts'}
        tickets = DATA / 'mail-tickets'
        for account in writers:
            mine = [dict(m, box='') for m in (inbox or {}).get('messages', []) if m['account'] == account]
            for reply in [None] + mine[:1]:
                body = 'AI Face 점검용 초안입니다 (보내지 않음).\nDry-run draft, never sent. 한글 OK'
                payload = dict(account=account, to=[PROBE], cc=[], subject='AI Face check (not sent)', body=body)
                if reply:
                    payload['reply'] = dict(account=account, box=reply['box'], id=reply['id'])
                data = json.dumps(payload)
                tickets.mkdir(parents=True, exist_ok=True)
                ticket = tickets / hashlib.sha256(data.encode()).hexdigest()
                ticket.write_text('check')
                label = f"dry-run {'reply' if reply else 'new'} draft from {account}"
                try:
                    result, took = mail('check', data=payload)
                finally:
                    if ticket.exists():
                        ticket.unlink()
                ok = isinstance(result, dict) and result.get('ok') and result.get('same')
                print(f"{'ok  ' if ok else 'FAIL'} {label} ({took:.1f} s): {result}")
                if not ok:
                    failed.append(label)
                elif not result.get('body_same'):
                    print(f'     note: Mail changed the text (signature or quoted original): a send would stop')
        time.sleep(10)
        after, _ = mail('boxids', data=hidden)
        for b in (after.get('boxes') or []) if isinstance(after, dict) else []:
            k = (b['account'], b['box'])
            if k in drafts_before and set(b['ids']) - drafts_before[k]:
                # Known (real Mail 2026-12-19): on Exchange, Mail saves a new message to the server's Drafts
                # at once and keeps that copy however the message is closed or deleted by script.
                print(f"NOTE Mail kept a copy of the dry-run draft in {k[0]}/{k[1]} (ids "
                      f"{sorted(set(b['ids']) - drafts_before[k])}, subject \"AI Face check (not sent)\"): delete it in Mail")
    print('FAILED: ' + ', '.join(failed) if failed else 'all ok')
    return 1 if failed else 0


if __name__ == '__main__':
    os.environ.setdefault('PYTHONDONTWRITEBYTECODE', '1')
    sys.exit(main())
