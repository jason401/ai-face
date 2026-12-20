#!/usr/bin/env python3
"""Read-only check of Mail reading against the real Mail app, before shipping a Mail change.

Runs the staged app (default: ./AI Face.update.app, after `zsh tools/build_app.sh --stage`) the way the
installed app would: started by macOS with `open -n`, so the Apple events count as AI Face's and use its
Mail permission (started from a terminal they would count as the terminal's). Same signature and bundle id
as the installed app, so no new permission prompt. Only reads: lists, mailboxes, one message per mailbox.
Never writes, moves, deletes or marks anything. Exit 1 when any step fails.

    python3 tools/tests/mail_live.py [path/to/AI Face.app]
"""
import json
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / 'AI Face.update.app'


def mail(*args):
    with tempfile.TemporaryDirectory() as tmp:
        out, err = Path(tmp) / 'out.json', Path(tmp) / 'err.txt'
        start = time.time()
        subprocess.run(['open', '-n', '-W', '--stdout', str(out), '--stderr', str(err), str(APP),
                        '--args', '--mail', *args], check=True, timeout=300)
        took = time.time() - start
        text = out.read_text(errors='replace')
    try:
        return json.loads(text), took
    except ValueError:
        return {'error': 'output', 'message': text[:300]}, took


def main():
    if not APP.exists():
        sys.exit(f'{APP} not found: run zsh tools/build_app.sh --stage first')
    failed = []

    def step(label, *args):
        result, took = mail(*args)
        bad = isinstance(result, dict) and result.get('error')
        print(f"{'FAIL' if bad else 'ok  '} {label} ({took:.0f} s)" + (f": {result}" if bad else ''))
        if bad:
            failed.append(label)
        return None if bad else result

    status = step('status', 'status')
    if not status or status.get('status') not in ('allowed', 'notRunning'):
        sys.exit(f'Mail permission: {status}: allow AI Face in its settings first')
    step('accounts', 'accounts')
    # 60 days: what the server reads (mail_access.MAX_DAYS), so also its time.
    inbox = step('inbox list, 60 days', 'messages', '60')
    others = step('other mailboxes, 60 days', 'messages', '60', '--others')
    boxes = step('mailboxes', 'mailboxes')
    if boxes:
        refused = [f"{b['account']} / {b['box']}" for b in boxes if b['count'] < 0]
        print(f'     {len(boxes)} mailboxes' + (f"; not mail, skipped: {', '.join(refused)}" if refused else ''))
        full = {(b['account'], b['box']) for b in boxes if b['count'] > 0}
        if others is not None and not others['messages'] and len(full) > 3:
            print('FAIL other mailboxes: no message at all although mailboxes hold mail')
            failed.append('other mailboxes empty')
    if inbox and inbox['messages']:
        m = inbox['messages'][0]
        step(f"read inbox message [{m['account']}]", 'read', m['account'], str(m['id']))
    if others:
        per_box = {}
        for m in others['messages']:
            per_box.setdefault((m['account'], m['box']), []).append(m)
        for (account, box), found in sorted(per_box.items()):
            print(f"     {account} / {box} ({found[0]['kind']}): {len(found)}")
        for (account, box), found in sorted(per_box.items()):
            step(f'read [{account}] {box}', 'read', account, str(found[0]['id']), box)
    print('FAILED: ' + ', '.join(failed) if failed else 'all ok')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
