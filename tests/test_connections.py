"""Connected apps (core/aiface/connections.py) and the server's key check (server.ai_caller, the /api AI actions)."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tests'))
import isolate  # noqa: E402,F401  (temporary HOME for the whole test run)
sys.path.insert(0, str(ROOT / 'core'))
from aiface import connections, server  # noqa: E402


class ConnectionTests(unittest.TestCase):
    def setUp(self):
        connections.path().unlink(missing_ok=True)
        self.addCleanup(connections.path().unlink, True)

    def test_keys_are_hashed_revocable_and_per_app(self):
        record, key = connections.create('codex')
        self.assertEqual((record['name'], record['agent']), ('Codex', 'gpt'))
        self.assertNotIn(key, connections.path().read_text())
        self.assertEqual(connections.path().stat().st_mode & 0o777, 0o600)
        self.assertEqual(connections.find(key)['id'], record['id'])
        again, key2 = connections.create('codex')                  # Connect again: the old key stops
        self.assertIsNone(connections.find(key))
        self.assertEqual(connections.find(key2)['id'], again['id'])
        other1, k1 = connections.create('other', name='Cursor')
        other2, k2 = connections.create('other', name='Zed')       # several other apps side by side
        self.assertEqual(len(connections.load()), 3)
        connections.remove(cid=other1['id'])
        self.assertIsNone(connections.find(k1))
        self.assertIsNotNone(connections.find(k2))
        self.assertIsNone(connections.find(''))
        self.assertNotIn('hash', connections.public(again))

    def test_color_keys_follow_built_in_apps_and_manual_connections(self):
        for target in connections.APPS:
            record, key = connections.create(target)
            self.assertEqual(connections.caller(key).app_color_key, target)
            connections.remove(app=target)
            new_record, new_key = connections.create(target)
            self.assertNotEqual(record['id'], new_record['id'])
            self.assertEqual(connections.caller(new_key).app_color_key, target)

        for _ in range(2):
            record, key = connections.create('other', name='Same name')
            self.assertEqual(connections.caller(key).app_color_key, record['id'])
        self.assertIsNone(connections.Caller(agent='claude').app_color_key)

    def test_caller_by_key_and_old_path(self):
        record, key = connections.create('claude_code', limits=['mail'], kept=True)
        with self.assertRaises(connections.Refused):
            connections.caller('wrong-key')
        # The app has not used its key yet: a server without a key keeps the old per-AI limits.
        with patch.object(connections, 'old_limits', return_value={'mail'}):
            old = connections.caller(None, 'codex')
        self.assertEqual((old.agent, old.id), ('gpt', 'gpt'))
        with self.assertRaises(PermissionError):
            old.require('mail')
        with self.assertRaises(PermissionError):
            old.require('whatsapp')                                # new features only with a key
        who = connections.caller(key, 'gpt')                       # the claim does not matter
        self.assertEqual((who.agent, who.name, who.id), ('claude', 'Claude Code', record['id']))
        with self.assertRaises(PermissionError):
            who.require('mail')                                    # its old limit, kept by AI Face
        who.require('whatsapp')
        self.assertTrue(connections.load()[0]['used'] > 0)
        with self.assertRaises(connections.Refused):               # every connection used its key now
            connections.caller(None, 'claude')
        connections.update(record['id'], limits_kept=False)
        connections.caller(key).require('mail')
        connections.remove(app='claude_code')
        with self.assertRaises(connections.Refused):
            who.still()                                            # e.g. while a confirmation waited

    def test_old_limits_from_the_old_switches(self):
        self.assertEqual(connections.old_limits('claude', {}), {'calendar_write'})
        self.assertEqual(connections.old_limits('gpt', {}), {'calendar', 'calendar_write', 'mail', 'messages', 'kakao',
                                                             'folders', 'transcripts'})
        data = {'mail': {'apps': {'gpt': True}}, 'calendar': {'write_apps': {'gpt': True}},
                'awake': {'apps': {'gpt': False}}, 'kakao': {'apps': {'gpt': True}}}
        self.assertEqual(connections.old_limits('gpt', data), {'calendar', 'messages', 'folders', 'transcripts', 'awake'})
        viewing = dict(data, mirror={'role': 'view'}, kakao={'apps': {'gpt': False}})
        self.assertNotIn('kakao', connections.old_limits('gpt', viewing))   # the sharing Mac decides

    def test_ai_caller_and_mirror_calls(self):
        _, key = connections.create('codex')
        self.assertEqual(server.ai_caller({'X-AIFace-Key': key}, 'claude', 'mail').agent, 'gpt')
        with self.assertRaises(PermissionError):
            server.ai_caller({'X-AIFace-Key': 'gone'}, 'claude', 'mail')
        # A KakaoTalk call the viewing Mac forwarded (it checked its own caller); only for KakaoTalk routes.
        self.assertEqual(server.ai_caller({'X-AIFace-Mirror': '1'}, 'claude', 'kakao', mirror_ok=True).agent, 'claude')
        with self.assertRaises(PermissionError):
            server.ai_caller({'X-AIFace-Mirror': '1', 'X-AIFace-Key': 'gone'}, 'claude', 'kakao', mirror_ok=True)
        connections.caller(key)                                    # used: the old path closes
        with self.assertRaises(PermissionError):
            server.ai_caller({'X-AIFace-Mirror': '1'}, 'claude', 'mail')


class ServerTests(unittest.TestCase):
    """The app's server as a process: routes refuse removed keys, the ring comes from the key, and an AI
    cannot use the app's own actions (settings, connect)."""

    def test_routes_and_actions(self):
        import hashlib
        with tempfile.TemporaryDirectory() as home:
            data = Path(home) / 'Library/Application Support/AI Face'
            data.mkdir(parents=True)
            (data / 'settings.json').write_text(json.dumps({'weather': {'enabled': False}}))
            key = 'k-test-123456789'
            record = {'id': 'kabc', 'app': 'other', 'name': 'Zed', 'agent': 'illuminati', 'used': 0,
                      'hash': hashlib.sha256(key.encode()).hexdigest(), 'limits': ['folders'], 'limits_kept': True}
            (data / 'connections.json').write_text(json.dumps({'connections': [record]}))
            env = dict(os.environ, HOME=home, AIFACE_TEST_HOME=home, AIFACE_LANG='en')
            app = subprocess.Popen([sys.executable, str(ROOT / 'core' / 'run_server.py')], env=env,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            self.addCleanup(lambda: (app.terminate(), app.wait(10), app.stdout.close(), app.stderr.close()))
            base = app.stdout.readline().strip()
            token = app.stdout.readline().strip()

            def req(path, body=None, key=None):
                r = urllib.request.Request(base + path, method='GET' if body is None else 'POST',
                                           data=None if body is None else json.dumps(body).encode())
                r.add_header('X-ESP-Token', token)
                r.add_header('Content-Type', 'application/json')
                if key:
                    r.add_header('X-AIFace-Key', key)
                try:
                    with urllib.request.urlopen(r, timeout=20) as resp:
                        return resp.status, json.loads(resp.read())
                except urllib.error.HTTPError as e:
                    return e.code, json.loads(e.read())

            code, body = req('/folders/list?agent=claude', key=key)
            self.assertEqual(code, 403)                                         # its old limit
            self.assertIn('old limit', body['message'])
            code, _ = req('/api', {'action': 'emotion', 'id': 'happy', 'agent': 'claude',
                                  'app_color_key': 'claude_code'}, key=key)
            self.assertEqual(code, 200)
            view = req('/view')[1]
            self.assertEqual((view['owner'], view['app_color_key']), ('other', record['id']))
            code, _ = req('/api', {'action': 'messages_settings', 'changes': {'on': False}}, key=key)
            self.assertEqual(code, 403)                                         # not an AI action
            code, _ = req('/api', {'action': 'awake', 'minutes': 60}, key=key)
            self.assertEqual(code, 403)
            code, body = req('/api', {'action': 'mcp_other', 'name': 'Cursor'})  # the app itself (no key)
            self.assertEqual(code, 200)
            other_key = body['entry']['mcpServers']['ai-face']['env']['AIFACE_KEY']
            code, body = req('/mcp')
            self.assertEqual(code, 200)
            apps = {c['name']: c['id'] for c in body['connections']}
            self.assertEqual(set(apps), {'Zed', 'Cursor'})
            code, used = req('/mcp/usage')
            self.assertEqual(code, 200)
            self.assertGreater(used[apps['Zed']], 0)
            self.assertEqual(used[apps['Cursor']], 0)
            with self.assertRaises(urllib.error.HTTPError) as denied:
                urllib.request.urlopen(base + '/mcp/usage')
            self.assertEqual(denied.exception.code, 403)
            denied.exception.close()
            req('/api', {'action': 'mcp_lift', 'id': 'kabc'})
            self.assertEqual(req('/folders/list?agent=claude', key=key)[0], 200)
            req('/api', {'action': 'mcp_forget', 'id': 'kabc'})
            code, body = req('/api', {'action': 'emotion', 'id': 'happy', 'agent': 'claude'}, key=key)
            self.assertEqual(code, 403)                                         # disconnected
            self.assertEqual(req('/folders/list', key=key)[0], 403)
            # Cursor has not used its key, but it was made for pasting: no old path for it.
            self.assertEqual(req('/api', {'action': 'emotion', 'id': 'happy', 'agent': 'gpt'})[0], 403)
            self.assertEqual(req('/whatsapp/chats', key=other_key)[0], 403)      # WhatsApp is off by default
            mail = {'op': 'send', 'to': ['p@example.org'], 'subject': 's', 'body': 'b'}
            code, body = req('/mail/write', mail, key=other_key)
            self.assertEqual(code, 403)                                         # mail writing is off by default
            self.assertIn('not allowed AIs to send', body['message'])
            self.assertEqual(req('/mail/write', dict(mail, op='compose'))[0], 403)   # never without a key
            self.assertIn('mail_pending', req('/view')[1])                      # the app (token) sees waiting mail
            with urllib.request.urlopen(base + '/view', timeout=5) as resp:
                self.assertNotIn('mail_pending', json.loads(resp.read()))       # anyone else does not
            self.assertEqual(req('/api', {'action': 'emotion', 'id': 'happy'}, key=other_key)[0], 200)
            self.assertEqual(req('/view')[1]['app_color_key'], apps['Cursor'])
            self.assertEqual(req('/api', {'action': 'emotion', 'id': 'happy'})[0], 200)   # the app's own buttons
            view = req('/view')[1]
            self.assertEqual((view['owner'], view['app_color_key']), ('user', None))
            code, body = req('/api', {'action': 'mcp_install', 'target': 'illuminati'})
            self.assertEqual(code, 200)
            self.assertIn('Registered.', body['message'])
            code, body = req('/api', {'action': 'mcp_remove', 'target': 'illuminati'})
            self.assertEqual(code, 200)
            self.assertIn('next request', body['message'])


if __name__ == '__main__':
    unittest.main()
