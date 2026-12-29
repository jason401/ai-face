"""Compile the actual 2D renderer and run it with a virtual clock and an isolated catalog."""
import base64
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tests'))
import isolate  # noqa: E402,F401
sys.path.insert(0, str(ROOT / 'core'))
from aiface import moods, board, stream  # noqa: E402


class YoungilContracts(unittest.TestCase):
    def test_actions(self):
        source = (ROOT / 'app/macos/YoungilActions.swift').read_text()
        actions = re.findall(r'case "([a-z_]+)":', source)
        self.assertCountEqual(actions, [m[0] for m in moods.CATALOG])
        self.assertEqual(len(actions), 78)
        self.assertIn('appName:"'+stream.AVATAR_APP+'"', (ROOT / 'app/macos/Youngil.swift').read_text())

    def test_groups(self):
        # The rig's group postures follow the catalog groups, one group per mood.
        source = (ROOT / 'app/macos/YoungilBehavior.swift').read_text()
        table = source[source.index('static let groups'):source.index('static let groupOf')]
        swift = {g: re.findall(r'"([a-z_]+)"', ids) for g, ids in re.findall(r'"([a-z]+)": \[([^\]]*)\]', table)}
        catalog = {}
        for m in moods.CATALOG:
            catalog.setdefault(moods.GROUP_IDS[m[3]], []).append(m[0])
        self.assertEqual(swift, catalog)
        for g in catalog:
            self.assertIn('"'+g+'": YoungilPosture(', source)

    def test_screen_priority_and_sleep(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp, patch.object(moods, 'SETTINGS', Path(temp)/'s.json'):
            d = board.Device()
            self.assertTrue(d.view()['resting'])
            self.assertTrue(d.view()['avatar_allowed'])
            d.screen = 'photo'
            self.assertFalse(d.view()['avatar_allowed'])
            d.screen = 'clock'
            self.assertFalse(d.view()['avatar_allowed'])
            d.screen = 'face'
            d.streaming, d.stream_app = True, 'another app'
            self.assertFalse(d.view()['avatar_allowed'])
            d.stream_app = stream.AVATAR_APP
            self.assertTrue(d.view()['avatar_allowed'])
            d.changed = 100
            moods.save_settings(saver=dict(after=1, type='sleep', slide=60, clock=False))
            self.assertFalse(d.view(225)['resting'])
            moods.save_settings(light=dict(moods.LIGHT_DEFAULT, off_sleeping=True))
            self.assertFalse(d.view(225)['avatar_allowed'])
            moods.save_settings(timer=dict(end=240, total=30, color='red'))
            self.assertFalse(d.view(246)['avatar_allowed'])
            self.assertTrue(d.view(250)['avatar_allowed'])
            d.streaming = False
            d.fd = 123
            moods.save_settings(timer=None, saver=dict(after=1, type='fire', slide=60, clock=False))
            with patch.object(d, 'exchange') as send:
                d.resume_avatar_saver()
                send.assert_called_once_with('FIRE', 'OK FIRE')
                self.assertEqual(d.screen, 'face')


def build_fixture(tmp):
    swift = ROOT / 'app/macos'
    exe = Path(tmp) / 'check'
    paths = ['Face', 'StreamEncoder', 'YoungilArt', 'YoungilRender', 'YoungilActions', 'YoungilMotion',
             'YoungilBehavior', 'YoungilLife', 'YoungilPreference', 'YoungilMenuIcon']
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-O', '-o', exe,
                    *(swift / (p+'.swift') for p in paths),
                    ROOT / 'tools/tests/youngil_check/MenuIcon.swift',
                    ROOT / 'tools/tests/youngil_check/main.swift'], check=True, timeout=300)
    catalog = Path(tmp) / 'moods.json'
    catalog.write_text(json.dumps(moods.emotions()))
    return [exe, catalog, swift / 'Resources/Youngil']


@unittest.skipUnless(shutil.which('xcrun'), 'macOS drawing test')
class YoungilTests(unittest.TestCase):
    def test_animation(self):
        with tempfile.TemporaryDirectory() as tmp:
            cmd = build_fixture(tmp)
            out = os.environ.get('AIFACE_YOUNGIL_OUT')
            subprocess.run([*cmd, *([out] if out else [])],
                           check=True, timeout=180)
            # Exercise the live probe protocol without opening a board session.
            ticks = ''.join(f'{i/30}\n' for i in [*range(90), *range(280, 460)])
            probe = subprocess.run([*cmd, '--pipe'], input=ticks, text=True, stdout=subprocess.PIPE,
                                   check=True, timeout=30)
            samples = [line.split(' ', 1) for line in probe.stdout.splitlines()]
            self.assertEqual(len(samples), 270)
            self.assertTrue(any(rate == '10' and not data for rate, data in samples))
            self.assertTrue(all(rate == '30' and data for rate, data in samples[60:90]))
            for _, data in samples:
                if data:
                    self.assertEqual(stream.jpeg_info(base64.b64decode(data))['sampling'], '4:2:0')
