import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ARCH = subprocess.run(['uname', '-m'], capture_output=True, text=True).stdout.strip()
KO = ROOT / 'app/macos/Resources/ko.lproj/Localizable.strings'


def korean_keys():
    run = subprocess.run(['plutil', '-convert', 'json', '-o', '-', str(KO)], capture_output=True, text=True)
    return set(json.loads(run.stdout))


@unittest.skipUnless(shutil.which('xcrun'), 'needs Xcode command line tools')
class PermissionsChecks(unittest.TestCase):
    def test_swift_checks(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'check'
            built = subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-target', f'{ARCH}-apple-macos13.0',
                                    '-framework', 'Cocoa', '-framework', 'AVFoundation', '-o', str(binary),
                                    str(ROOT / 'app/macos/Permissions.swift'),
                                    str(ROOT / 'tools/tests/permissions_check/main.swift')],
                                   capture_output=True, text=True, timeout=600)
            self.assertEqual(built.returncode, 0, built.stderr[-2000:])
            for args in ([], [str(KO)]):
                with self.subTest(korean=bool(args)):
                    run = subprocess.run([str(binary), *args], capture_output=True, text=True, timeout=30)
                    self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
                    self.assertIn('permissions checks: OK', run.stdout)


class PermissionsSource(unittest.TestCase):
    def test_every_text_has_korean(self):
        keys = korean_keys()
        source = (ROOT / 'app/macos/Permissions.swift').read_text()
        tabs = (ROOT / 'app/macos/SettingsTabs.swift').read_text()
        card = tabs.split('struct PermissionsCard: View {')[1].split('\nstruct ')[0].split('\nprivate struct ')[0]
        used = set(re.findall(r'L\("((?:[^"\\]|\\.)*)"\)', source + card))
        self.assertTrue(used)
        self.assertEqual(sorted(used - keys), [])

    def test_card_sits_between_updates_and_folders(self):
        tabs = (ROOT / 'app/macos/SettingsTabs.swift').read_text()
        general = tabs.split('struct GeneralTab: View {')[1].split('\n}\n')[0]
        self.assertLess(general.index('L("Updates")'), general.index('PermissionsCard('))
        self.assertLess(general.index('PermissionsCard('), general.index('L("Folders")'))

    def test_audio_is_never_asked_for_by_the_app(self):
        # Only AI Face Listener asks for audio; the app only reads the state.
        source = (ROOT / 'app/macos/Permissions.swift').read_text()
        self.assertNotIn('requestAccess(for: .audio)', source)
        self.assertIn('authorizationStatus(for: .audio)', source)


if __name__ == '__main__':
    unittest.main()
