import json
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tests'))
import isolate  # noqa: E402,F401  (temporary HOME for the whole test run)
sys.path.insert(0, str(ROOT / 'core'))
from aiface import connections, integrations, paths, server  # noqa: E402


class IntegrationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        home = Path(self.tmp.name)
        data = home / 'Library' / 'Application Support' / 'AI Face'
        for p in [patch.object(Path, 'home', return_value=home), patch.object(paths, 'DATA', data),
                  patch.object(paths, 'LEGACY_DATA', home / 'Library' / 'Application Support' / 'ESP32Face')]:
            p.start()
            self.addCleanup(p.stop)
        self.home = home

    def tearDown(self):
        self.tmp.cleanup()

    def test_claude_keeps_other_servers(self):
        cfg = integrations.claude_config()
        cfg.parent.mkdir(parents=True)
        cfg.write_text(json.dumps({'mcpServers': {'other': {'command': 'x'}}, 'theme': 'dark'}))
        self.assertEqual(integrations.claude_status(), 'off')
        integrations.install('claude')
        data = json.loads(cfg.read_text())
        self.assertEqual(data['theme'], 'dark')
        self.assertIn('other', data['mcpServers'])
        entry = data['mcpServers']['ai-face']
        self.assertEqual(entry['env']['AIFACE_AGENT'], 'claude')
        record = connections.find(entry['env']['AIFACE_KEY'])          # its own key, only a hash kept
        self.assertEqual((record['app'], record['agent'], record['limits']), ('claude', 'claude', []))
        self.assertNotIn(entry['env']['AIFACE_KEY'], connections.path().read_text())
        self.assertEqual(entry['args'], [str(paths.DATA / 'ai_face_mcp.py')])
        self.assertEqual(integrations.claude_status(), 'on')
        # One standalone file: the same as core/ai_face_mcp.py, no copy of the package.
        self.assertEqual(integrations.server_path().read_text(), (ROOT / 'core' / 'ai_face_mcp.py').read_text())
        self.assertFalse((paths.DATA / 'aiface').exists())
        self.assertTrue(list(cfg.parent.glob('claude_desktop_config.json.backup-*')))
        integrations.remove('claude')
        self.assertEqual(json.loads(cfg.read_text())['mcpServers'], {'other': {'command': 'x'}})
        self.assertEqual(integrations.claude_status(), 'off')
        self.assertIsNone(connections.find(entry['env']['AIFACE_KEY']))  # refused from the next request on

    def old_settings(self, data):
        p = patch.object(connections.settings_store, 'load_settings', return_value=data)
        p.start()
        self.addCleanup(p.stop)

    def test_update_moves_codex_with_its_old_limits(self):
        """Connected before keys, GPT could not read mail etc.: after the update Codex's own file blocks
        those tools (read back), so AI Face lifts the limit there; other tools stay as they were."""
        integrations.install_server()
        cfg = integrations.codex_config()
        cfg.parent.mkdir(parents=True)
        cfg.write_text('[mcp_servers.ai-face]\ncommand = "/usr/bin/python3"\nargs = ["%s"]\n\n'
                       '[mcp_servers.ai-face.env]\nAIFACE_AGENT = "gpt"\n' % integrations.server_path())
        self.old_settings({'mail': {'apps': {'gpt': False}}, 'messages': {'apps': {'gpt': True}},
                           'awake': {'apps': {'gpt': False}}})
        self.assertEqual(integrations.codex_status(), 'other')               # no key yet
        integrations.refresh()
        self.assertEqual(integrations.codex_status(), 'on')
        text = cfg.read_text()
        record = connections.by_app('codex')
        self.assertEqual(set(record['limits']), {'calendar', 'calendar_write', 'mail', 'kakao', 'folders',
                                                 'transcripts', 'awake'})
        self.assertFalse(record['limits_kept'])                               # Codex enforces them now
        self.assertIn('"mail_read"', text)
        self.assertIn('"keep_awake"', text)
        self.assertNotIn('"messages_read"', text)                             # it was allowed
        self.assertNotIn('tools.calendar_add_event]', text)                   # blocked, not "approve"
        self.assertNotIn('tools.keep_awake]', text)
        self.assertTrue(connections.old_path_open())                          # until Codex restarts
        integrations.install('codex')                                         # Connect again: limits move along
        self.assertIn('"mail_read"', cfg.read_text())

    def test_update_keeps_old_limits_for_claude_desktop(self):
        integrations.install_server()
        cfg = integrations.claude_config()
        cfg.parent.mkdir(parents=True)
        cfg.write_text(json.dumps({'mcpServers': {'ai-face': {'command': '/usr/bin/python3',
                                   'args': [str(integrations.server_path())], 'env': {'AIFACE_AGENT': 'claude'}}}}))
        self.old_settings({'mail': {'apps': {'claude': False}}})
        integrations.refresh()
        record = connections.by_app('claude')
        self.assertEqual(set(record['limits']), {'mail', 'calendar_write'})   # writing was no AI by default
        self.assertTrue(record['limits_kept'])                                # Claude's rules: not in a file
        caller = connections.caller(json.loads(cfg.read_text())['mcpServers']['ai-face']['env']['AIFACE_KEY'])
        with self.assertRaises(PermissionError):
            caller.require('mail')
        caller.require('messages')
        integrations.lift_limits(record['id'])                                # the user lifts them
        self.assertFalse(connections.by_app('claude')['limits_kept'])
        integrations.install('claude')                                        # stays lifted on reconnect
        self.assertFalse(connections.by_app('claude')['limits_kept'])

    def test_connect_other_and_failed_connect_keeps_the_old_key(self):
        out = integrations.connect_other('Cursor')
        key = out['entry']['mcpServers']['ai-face']['env']['AIFACE_KEY']
        self.assertEqual(connections.find(key)['name'], 'Cursor')
        self.assertNotIn('hash', out['connection'])
        self.assertFalse(connections.old_path_open())                         # never pasted: no keyless door
        cfg = integrations.claude_config()
        cfg.parent.mkdir(parents=True)
        integrations.install('claude')
        first = json.loads(cfg.read_text())['mcpServers']['ai-face']['env']['AIFACE_KEY']
        with patch.object(integrations, 'claude_install', side_effect=ValueError('disk full')), \
                patch.dict(integrations.TARGETS, {'claude': (integrations.claude_status,
                                                             integrations.claude_install, integrations.claude_remove)}):
            integrations.TARGETS['claude'] = (integrations.claude_status, integrations.claude_install,
                                              integrations.claude_remove)
            with self.assertRaises(ValueError):
                integrations.install('claude')
        self.assertIsNotNone(connections.find(first))                         # the working key stays
        self.assertIsNotNone(connections.find(key))                           # other apps untouched

    def test_claude_code_rules_keep_the_users_own(self):
        cfg = integrations.claude_code_settings()
        cfg.parent.mkdir(parents=True)
        cfg.write_text(json.dumps({'permissions': {'allow': ['Bash(ls)', 'mcp__ai-face__set_expression'],
                                                   'deny': ['Read(.env)']}}))
        self.assertTrue(integrations.permissions_install(['mail']))
        perms = json.loads(cfg.read_text())['permissions']
        self.assertEqual(perms['allow'].count('mcp__ai-face__set_expression'), 1)
        self.assertIn('mcp__ai-face__mail_read', perms['deny'])
        self.assertIn('Read(.env)', perms['deny'])
        integrations.permissions_remove()
        self.assertEqual(json.loads(cfg.read_text())['permissions'],
                         {'allow': ['Bash(ls)', 'mcp__ai-face__set_expression'], 'deny': ['Read(.env)']})

    def test_claude_old_name_is_replaced(self):
        cfg = integrations.claude_config()
        cfg.parent.mkdir(parents=True)
        cfg.write_text(json.dumps({'mcpServers': {'esp32-face': {'command': 'p', 'args': ['/old/esp32_mcp.py']},
                                                  'other': {'command': 'x'}}}))
        self.assertEqual(integrations.claude_status(), 'other')
        integrations.refresh()
        servers = json.loads(cfg.read_text())['mcpServers']
        self.assertEqual(sorted(servers), ['ai-face', 'other'])
        self.assertEqual(integrations.claude_status(), 'on')

    def test_claude_bad_file(self):
        cfg = integrations.claude_config()
        cfg.parent.mkdir(parents=True)
        cfg.write_text('{broken')
        self.assertEqual(integrations.claude_status(), 'error')
        with self.assertRaises(ValueError):
            integrations.install('claude')
        self.assertEqual(cfg.read_text(), '{broken')

    def test_connections_of_apps_without_a_button_become_other_apps(self):
        # an earlier version had a Connect button for an app that is now connected like any other app
        _, key = connections.create('gone_app', limits=['mail'], kept=True, name='Old app', agent='claude')
        record = connections.find(key)
        items = connections.load()
        for c in items:
            if c['id'] == record['id']:
                c['agent'] = 'gone_kind'
        connections._save(items)
        _, gpt_key = connections.create('other', name='Zed', agent='gpt')   # the old default for other apps
        items = connections.load()
        for c in items:
            del c['pasted']                                                  # saved before 'pasted' existed
        connections._save(items)
        self.assertTrue(connections.old_path_open())
        integrations.refresh()
        moved, zed = connections.find(key), connections.find(gpt_key)
        self.assertEqual((moved['pasted'], zed['pasted']), (False, True))  # Zed's key was made to paste
        connections.touch(moved)
        self.assertFalse(connections.old_path_open())                       # unused Zed does not keep it open
        self.assertEqual((moved['app'], moved['agent'], moved['name']), ('other', 'other', 'Old app'))
        self.assertEqual((moved['limits'], moved['limits_kept']), (['mail'], True))   # same key and limits
        self.assertEqual((zed['app'], zed['agent']), ('other', 'other'))
        self.assertFalse(connections.adopt())                                # once
        self.assertNotIn('gone_app', integrations.status())
        with self.assertRaises(ValueError):
            integrations.install('gone_app')

    def test_keyless_request_of_an_unknown_kind_gets_no_old_permissions(self):
        connections.create('claude')                                         # unused key: old path open
        from aiface import moods
        moods.save_settings(mail=dict(on=True, apps=dict(gpt=True)))
        self.assertNotIn('mail', connections.caller(None, 'gpt').blocked)    # GPT was allowed mail
        for kind in ('gone_kind', '', None):
            who = connections.caller(None, kind)
            self.assertEqual(who.agent, 'other')
            self.assertIn('mail', who.blocked)

    def test_illuminati_like_claude_desktop(self):
        self.assertFalse(integrations.status()['illuminati_available'])     # not installed: no file made
        self.assertEqual(integrations.illuminati_status(), 'off')
        cfg = integrations.illuminati_config()
        cfg.parent.mkdir(parents=True)                                       # AI Illuminati made its folder
        self.assertTrue(integrations.status()['illuminati_available'])
        cfg.write_text(json.dumps({'mcpServers': {'notes': {'command': 'n'}}, 'v': 1}))
        integrations.install('illuminati')
        data = json.loads(cfg.read_text())
        entry = data['mcpServers']['ai-face']
        key = entry['env']['AIFACE_KEY']
        # the same entry as for Claude desktop: key only in env, no AI kind (any model answers in it)
        self.assertEqual(entry, {'command': '/usr/bin/python3', 'args': [str(integrations.server_path())],
                                 'env': {'AIFACE_KEY': key}})
        self.assertEqual((data['v'], data['mcpServers']['notes']), (1, {'command': 'n'}))
        record = connections.find(key)
        self.assertEqual((record['app'], record['agent'], record['name']), ('illuminati', 'other', 'AI Illuminati'))
        self.assertEqual(integrations.illuminati_status(), 'on')
        self.assertTrue(list(cfg.parent.glob('mcp.json.backup-*')))
        self.assertEqual([c['status'] for c in integrations.connected_apps()], ['on'])
        integrations.refresh()                                               # nothing to move
        self.assertEqual(json.loads(cfg.read_text())['mcpServers']['ai-face'], entry)
        integrations.remove('illuminati')
        self.assertEqual(json.loads(cfg.read_text()), {'mcpServers': {'notes': {'command': 'n'}}, 'v': 1})
        self.assertEqual(integrations.illuminati_status(), 'off')
        self.assertIsNone(connections.find(key))                             # refused from the next request on
        cfg.write_text('{broken')
        self.assertEqual(integrations.illuminati_status(), 'error')
        with self.assertRaises(ValueError):
            integrations.install('illuminati')
        self.assertEqual(cfg.read_text(), '{broken')
        self.assertEqual(connections.load(), [])                             # the failed Connect left no key

    def test_illuminati_entry_of_an_earlier_version_moves_with_its_limits(self):
        # an earlier AI Face: app 'illuminati', the gold ring kind, the key also as --key argument
        integrations.illuminati_data().mkdir(parents=True)
        record, key = connections.create('illuminati', limits=['mail'], kept=True)
        items = connections.load()
        items[0]['agent'] = 'illuminati'
        connections._save(items)
        integrations.install_server()
        old = {'command': '/usr/bin/python3', 'args': [str(integrations.server_path()), '--key', key],
               'env': {'AIFACE_AGENT': 'illuminati', 'AIFACE_KEY': key}}
        integrations.illuminati_config().write_text(json.dumps({'mcpServers': {'ai-face': old}}))
        self.assertEqual(integrations.illuminati_status(), 'other')          # older arguments
        integrations.refresh()
        entry = json.loads(integrations.illuminati_config().read_text())['mcpServers']['ai-face']
        self.assertEqual(entry['args'], [str(integrations.server_path())])
        self.assertIsNone(connections.find(key))                             # a new key replaced the old one
        moved = connections.find(entry['env']['AIFACE_KEY'])
        self.assertEqual((moved['app'], moved['agent']), ('illuminati', 'other'))
        self.assertEqual((moved['limits'], moved['limits_kept']), (['mail'], True))   # old limits carried over
        self.assertEqual(integrations.illuminati_status(), 'on')

    def test_key_of_another_app_put_into_a_button_app_becomes_its_connection(self):
        # "Connect another app…" for AI Illuminati, pasted into its mcp.json by hand
        integrations.illuminati_data().mkdir(parents=True)
        out = integrations.connect_other('AI Illuminati')
        old_key = out['entry']['mcpServers']['ai-face']['env']['AIFACE_KEY']
        items = connections.load()
        items[0].update(limits=['mail'], limits_kept=True)                   # kept old limits move along
        connections._save(items)
        integrations.illuminati_config().write_text(json.dumps(out['entry']))
        self.assertEqual(integrations.registered_key('illuminati'), old_key)
        self.assertEqual(integrations.illuminati_status(), 'other')
        integrations.refresh()
        self.assertIsNone(connections.find(old_key))                         # no second, forgotten key
        [record] = connections.load()
        self.assertEqual((record['app'], record['limits'], record['limits_kept']), ('illuminati', ['mail'], True))
        self.assertEqual(integrations.illuminati_status(), 'on')
        # a key of another app's own button is not taken over
        integrations.claude_config().parent.mkdir(parents=True)
        integrations.install('claude')
        claude_key = integrations.registered_key('claude')
        integrations.illuminati_config().write_text(json.dumps(
            {'mcpServers': {'ai-face': {'command': 'x', 'args': ['y'], 'env': {'AIFACE_KEY': claude_key}}}}))
        integrations.refresh()
        self.assertEqual(connections.find(claude_key)['app'], 'claude')
        self.assertIsNone(integrations.registered_key('codex'))

    def test_key_files_are_private_and_written_in_one_step(self):
        import os
        import stat
        for target in ('claude', 'codex', 'illuminati'):
            integrations.claude_config().parent.mkdir(parents=True, exist_ok=True)
            integrations.codex_config().parent.mkdir(parents=True, exist_ok=True)
            integrations.illuminati_data().mkdir(parents=True, exist_ok=True)
            integrations.install(target)
        integrations.install('claude')                                       # again: now with a backup
        for path in integrations.key_files():
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600, path)
        backups = [p for p in integrations.claude_config().parent.iterdir() if '.backup-' in p.name]
        self.assertTrue(backups)
        for b in backups:
            self.assertEqual(stat.S_IMODE(b.stat().st_mode), 0o600, b)
            self.assertEqual([p.name for p in path.parent.iterdir() if p.name.endswith('.tmp')], [], path)
        # an ordinary file keeps its mode; a new one gets 0644
        plain = self.home / 'plain.json'
        plain.write_text('{}')
        os.chmod(plain, 0o640)
        integrations._write(plain, '{"a": 1}')
        self.assertEqual((stat.S_IMODE(plain.stat().st_mode), plain.read_text()), (0o640, '{"a": 1}'))
        fresh = self.home / 'sub' / 'fresh.json'
        integrations._write(fresh, 'x')
        self.assertEqual(stat.S_IMODE(fresh.stat().st_mode), 0o644)
        # a failed write leaves the file and no temp file behind
        with patch.object(integrations.os, 'replace', side_effect=OSError('disk full')):
            with self.assertRaises(OSError):
                integrations._write(plain, 'broken', private=True)
        self.assertEqual(plain.read_text(), '{"a": 1}')
        self.assertEqual([p.name for p in self.home.iterdir() if p.name.endswith('.tmp')], [])
        # two writers at once never share a temp file: the result is one of the two, whole
        target = self.home / 'race.json'
        texts = [json.dumps({'w': i, 'pad': 'x' * 20000}) for i in range(8)]
        threads = [threading.Thread(target=integrations._write, args=(target, t, True)) for t in texts]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertIn(target.read_text(), texts)

    def test_old_key_files_made_private_on_start(self):
        import os
        import stat
        integrations.install('claude')
        cfg = integrations.claude_config()
        os.chmod(cfg, 0o644)                          # as written by an earlier version
        other = integrations.codex_config()
        other.parent.mkdir(parents=True, exist_ok=True)
        other.write_text('model = "x"\n')            # no AI Face key in it: left alone
        os.chmod(other, 0o644)
        integrations.refresh()
        self.assertEqual(stat.S_IMODE(cfg.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(other.stat().st_mode), 0o644)

    def test_codex_toml(self):
        cfg = integrations.codex_config()
        cfg.parent.mkdir(parents=True)
        cfg.write_text('model = "gpt-5"\n\n[mcp_servers.esp32-face]\ncommand = "/old"\nargs = ["/old.py"]\n\n'
                       '[mcp_servers.esp32-face.env]\nESP32_AGENT = "gpt"\n\n[mcp_servers.notion]\ncommand = "n"\n')
        self.assertTrue(integrations.codex_available())
        self.assertEqual(integrations.codex_status(), 'other')
        integrations.install('codex')
        text = cfg.read_text()
        self.assertEqual(integrations.codex_status(), 'on')
        self.assertEqual(text.count('[mcp_servers.ai-face]'), 1)
        self.assertIn('[mcp_servers.ai-face.env]\nAIFACE_AGENT = "gpt"\nAIFACE_KEY = "', text)
        self.assertIn('default_tools_approval_mode = "writes"', text)
        self.assertIn('[mcp_servers.ai-face.tools.set_expression]\napproval_mode = "approve"', text)
        self.assertIn('[mcp_servers.ai-face.tools.calendar_add_event]\napproval_mode = "approve"', text)
        self.assertIn('[mcp_servers.ai-face.tools.update_firmware]\napproval_mode = "prompt"', text)
        self.assertNotIn('disabled_tools', text)                     # a new connection: nothing blocked
        self.assertNotIn('esp32-face', text)
        self.assertNotIn('/old', text)
        self.assertIn('model = "gpt-5"', text)
        self.assertIn('[mcp_servers.notion]\ncommand = "n"', text)
        integrations.remove('codex')
        text = cfg.read_text()
        self.assertNotIn('ai-face', text)
        self.assertIn('[mcp_servers.notion]', text)
        self.assertEqual(integrations.codex_status(), 'off')

    def test_claude_code_hooks_keep_other_hooks(self):
        cfg = integrations.claude_code_settings()
        cfg.parent.mkdir(parents=True)
        mine = {'matcher': 'Bash', 'hooks': [{'type': 'command', 'command': 'echo mine'}]}
        cfg.write_text(json.dumps({'model': 'opus', 'hooks': {'PreToolUse': [mine]}}))
        self.assertEqual(integrations.hooks_status(), 'off')
        integrations.install('claude_code_awake')
        data = json.loads(cfg.read_text())
        self.assertEqual(data['model'], 'opus')
        self.assertEqual(data['hooks']['PreToolUse'][0], mine)
        self.assertEqual(set(data['hooks']), {'UserPromptSubmit', 'PreToolUse', 'Stop', 'SessionEnd'})
        self.assertIn("ai_face_awake.py' hook off", data['hooks']['Stop'][0]['hooks'][0]['command'])
        self.assertEqual(integrations.hooks_status(), 'on')
        self.assertTrue(integrations.helper_path().is_file())
        integrations.install('claude_code_awake')          # again: no duplicates
        self.assertEqual(len(json.loads(cfg.read_text())['hooks']['Stop']), 1)
        integrations.remove('claude_code_awake')
        self.assertEqual(json.loads(cfg.read_text()), {'model': 'opus', 'hooks': {'PreToolUse': [mine]}})
        self.assertEqual(integrations.hooks_status(), 'off')

    def test_status_and_unknown(self):
        s = integrations.status()
        self.assertEqual((s['claude'], s['codex'], s['codex_available']), ('off', 'off', False))
        with self.assertRaises(ValueError):
            integrations.install('word')

    def test_data_folder_migrates_and_old_files_go(self):
        old = paths.LEGACY_DATA
        (old / 'aiface').mkdir(parents=True)
        (old / 'aiface' / 'mcp_server.py').write_text('old')
        (old / 'esp32_mcp.py').write_text('old')
        (old / 'settings.json').write_text('{"saver": "clock"}')
        (old / 'Photo Library').mkdir()
        (old / 'Photo Library' / 'a.jpg').write_bytes(b'jpg')
        self.assertTrue(paths.migrate_data())
        self.assertFalse(old.exists())
        self.assertFalse(paths.migrate_data())   # only once
        integrations.refresh()   # nothing registered: old server files are still cleaned up
        self.assertEqual((paths.DATA / 'settings.json').read_text(), '{"saver": "clock"}')
        self.assertTrue((paths.DATA / 'Photo Library' / 'a.jpg').is_file())
        self.assertFalse((paths.DATA / 'aiface').exists())
        self.assertFalse((paths.DATA / 'esp32_mcp.py').exists())
        self.assertFalse(integrations.server_path().exists())

    def test_existing_new_folder_is_not_replaced(self):
        paths.LEGACY_DATA.mkdir(parents=True)
        paths.DATA.mkdir(parents=True)
        self.assertFalse(paths.migrate_data())
        self.assertTrue(paths.LEGACY_DATA.exists())


FAKE_CLAUDE = r"""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
cfg = Path(os.environ['FAKE_HOME']) / '.claude.json'
data = json.loads(cfg.read_text()) if cfg.exists() else {}
servers = data.setdefault('mcpServers', {})
a = sys.argv[1:]
with open(Path(os.environ['FAKE_HOME']) / 'calls.log', 'a') as log:
    log.write(' '.join(a) + '\n')
if a[:2] == ['mcp', 'remove']:
    if a[-1] not in servers:
        sys.exit(1)
    del servers[a[-1]]
elif a[:2] == ['mcp', 'add-json']:
    servers[a[-2]] = json.loads(a[-1])
else:   # e.g. `mcp add -e KEY=value name ...`: the real -e takes every word after it
    sys.exit(1)
cfg.write_text(json.dumps(data))
"""


class ClaudeCodeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        home = Path(self.tmp.name)
        data = home / 'Library' / 'Application Support' / 'AI Face'
        self.bin = home / 'bin'
        self.bin.mkdir()
        for p in [patch.object(Path, 'home', return_value=home), patch.object(paths, 'DATA', data),
                  patch.object(paths, 'LEGACY_DATA', home / 'Library' / 'Application Support' / 'ESP32Face'),
                  patch.object(integrations, 'CLAUDE_CODE_DIRS', [str(self.bin)]),
                  patch.dict('os.environ', {'FAKE_HOME': str(home), 'PATH': '/usr/bin:/bin'})]:
            p.start()
            self.addCleanup(p.stop)
        self.home = home

    def tearDown(self):
        self.tmp.cleanup()

    def fake_cli(self):
        cli = self.bin / 'claude'
        cli.write_text(FAKE_CLAUDE)
        cli.chmod(0o755)

    def test_not_installed(self):
        st = integrations.status()
        self.assertFalse(st['claude_code_available'])
        self.assertEqual(st['claude_code'], 'off')
        with self.assertRaises(ValueError):
            integrations.install('claude_code')

    def test_connect_and_disconnect(self):
        self.fake_cli()
        cfg = self.home / '.claude.json'
        cfg.write_text(json.dumps({'mcpServers': {'esp32-face': {'command': 'x', 'args': ['/old.py']},
                                                  'keep': {'command': 'y'}}, 'theme': 'dark'}))
        self.assertTrue(integrations.status()['claude_code_available'])
        self.assertEqual(integrations.claude_code_status(), 'other')
        integrations.install('claude_code')
        data = json.loads(cfg.read_text())
        self.assertEqual(integrations.claude_code_status(), 'on')
        self.assertNotIn('esp32-face', data['mcpServers'])
        self.assertIn('keep', data['mcpServers'])
        self.assertEqual(data['theme'], 'dark')
        entry = data['mcpServers']['ai-face']
        self.assertEqual(entry['args'], [str(integrations.server_path())])
        self.assertEqual(entry['env']['AIFACE_AGENT'], 'claude')
        self.assertEqual(connections.find(entry['env']['AIFACE_KEY'])['app'], 'claude_code')
        perms = json.loads(integrations.claude_code_settings().read_text())['permissions']
        self.assertIn('mcp__ai-face__set_expression', perms['allow'])
        self.assertIn('mcp__ai-face__update_firmware', perms['ask'])
        self.assertIn('-s user', (self.home / 'calls.log').read_text())
        integrations.remove('claude_code')
        self.assertEqual(integrations.claude_code_status(), 'off')
        self.assertIn('keep', json.loads(cfg.read_text())['mcpServers'])
        self.assertNotIn('permissions', json.loads(integrations.claude_code_settings().read_text()))

    def test_uses_copy_inside_claude_app(self):
        # only the Claude app's Code tab: its own copy of `claude` is used, newest version
        root = self.home / 'Library' / 'Application Support' / 'Claude' / 'claude-code'
        for ver in ('2.1.9', '2.1.295'):
            cli = root / ver / 'abc' / 'claude.app' / 'Contents' / 'MacOS' / 'claude'
            cli.parent.mkdir(parents=True)
            cli.write_text(FAKE_CLAUDE)
            cli.chmod(0o755)
        self.assertIn('/2.1.295/', integrations.claude_code_cli())
        self.assertTrue(integrations.status()['claude_code_available'])
        integrations.install('claude_code')
        self.assertEqual(integrations.claude_code_status(), 'on')

    def test_refresh_survives_missing_cli(self):
        # an old Claude Code registration but no `claude` command: other apps still get updated
        (self.home / '.claude.json').write_text(json.dumps({'mcpServers': {'esp32-face': {'args': ['/x']}}}))
        integrations.refresh()
        self.assertTrue(integrations.server_path().exists())


class AutoConnectTests(unittest.TestCase):
    def test_connects_and_backs_off(self):
        class Fake:
            fd, paused, message = None, False, ''
            lock = threading.RLock()
            tries = []

            def connect(self, port):
                self.tries.append(port)
                if len(self.tries) == 1:
                    raise ValueError('old firmware')
                self.fd = 3

            def close(self):
                self.fd = None
        dev, stop = Fake(), threading.Event()
        with patch.object(server, 'ports', return_value=['/dev/cu.usbmodem1']):
            t = threading.Thread(target=server.auto_connect, args=(dev, stop, 0.01, 0.2))
            t.start()
            time.sleep(0.1)
            self.assertEqual(len(dev.tries), 1)      # waits before trying the failed port again
            self.assertEqual(dev.message, 'old firmware')
            time.sleep(0.4)
            stop.set(); t.join()
        self.assertEqual(dev.fd, 3)
        self.assertEqual(len(dev.tries), 2)


if __name__ == '__main__':
    unittest.main()
