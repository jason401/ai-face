"""Mirroring M1-M3 (docs/MIRRORING.md): the Swift link, video and input rules
(tools/tests/mirror_check), the Python side talking to the Swift link, and the rules the sources
must keep (Tailscale only, whois, nothing while Off, KakaoTalk only)."""
import json
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tests'))
import isolate  # noqa: E402,F401  (a temporary HOME before aiface)
sys.path.insert(0, str(ROOT / 'core'))
from aiface import mirror_access  # noqa: E402

APP = ROOT / 'app/macos'
ARCH = subprocess.run(['uname', '-m'], capture_output=True, text=True).stdout.strip()
SOURCES = ['MirrorProtocol.swift', 'MirrorLink.swift', 'MirrorEncoder.swift', 'MirrorInput.swift', 'API.swift', 'Deployment.swift']
_built = {}


def check_binary():
    """The check tool, built once per run."""
    if 'path' not in _built:
        tmp = tempfile.mkdtemp(prefix='mirror-check-')
        binary = Path(tmp) / 'check'
        built = subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-Onone', '-target', f'{ARCH}-apple-macos13.0',
                                '-framework', 'Cocoa', '-framework', 'ServiceManagement', '-o', str(binary),
                                *[str(APP / s) for s in SOURCES], str(ROOT / 'tools/tests/mirror_check/main.swift')],
                               capture_output=True, text=True, timeout=900)
        _built['path'] = binary if built.returncode == 0 else None
        _built['error'] = built.stderr[-3000:]
    return _built['path']


@unittest.skipUnless(shutil.which('xcrun'), 'needs Xcode command line tools')
class SwiftChecks(unittest.TestCase):
    def setUp(self):
        self.binary = check_binary()
        self.assertIsNotNone(self.binary, _built.get('error'))

    def test_link_video_and_input_rules(self):
        run = subprocess.run([str(self.binary)], capture_output=True, text=True, timeout=180)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn('mirror checks: OK', run.stdout)

    def test_python_ai_calls_reach_the_swift_link(self):
        port = random.randint(50000, 60000)
        server = subprocess.Popen([str(self.binary), 'serve', str(port)], stdout=subprocess.PIPE, text=True)
        try:
            self.assertEqual(server.stdout.readline().strip(), 'serving')
            with mock.patch.object(mirror_access, 'peer', return_value=('127.0.0.1', port, 'check')):
                text = mirror_access.forward('claude', 'read', {'room': '가족 + 친구', 'limit': 5}, timeout=10)
                self.assertEqual(text, 'read claude {"limit":5,"room":"가족 + 친구"}')
                self.assertTrue(mirror_access.forward('claude', 'status', {}, timeout=10).startswith('status claude'))
                with self.assertRaises(PermissionError):
                    mirror_access.forward('nobody', 'chats', {}, timeout=10)
        finally:
            server.kill()
            server.wait()
            server.stdout.close()

    def test_python_reports_a_sharing_mac_that_is_not_there(self):
        port = random.randint(50000, 60000)
        with mock.patch.object(mirror_access, 'peer', return_value=('127.0.0.1', port, 'gone')):
            with self.assertRaises(ValueError) as caught:
                mirror_access.forward('claude', 'status', {}, timeout=3)
        self.assertIn('mirror_not_connected', str(caught.exception))


def source(name):
    return (APP / name).read_text()


class SourceRules(unittest.TestCase):
    def test_sharing_mac_listens_only_on_tailscale_after_whois(self):
        link = source('MirrorLink.swift')
        code = '\n'.join(l for l in link.splitlines() if not l.strip().startswith('//'))
        self.assertNotIn('0.0.0.0', code)
        self.assertNotIn('"::"', code)
        self.assertNotIn('NWListener(using: .tcp', link)
        # Every listener is made by one function that binds it to an address.
        self.assertEqual(link.count('NWListener(using:'), 1)
        self.assertIn('params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(ip)', link)
        self.assertIn('for ip in ips where Tailscale.isTailscaleAddress(ip)', link)
        self.assertIn('Tailscale.whois(ip)', link)
        self.assertIn('who == self.login', link)
        self.assertIn('/Applications/Tailscale.app/Contents/MacOS/Tailscale', link)
        self.assertIn('static let timeout: TimeInterval = 5', link)
        # Without TERM/TAILSCALE_BE_CLI the app binary starts as a GUI and every call fails.
        self.assertIn('env["TAILSCALE_BE_CLI"] = "1"', link)
        self.assertIn('process.environment = env', link)
        self.assertIn('dispatchPrecondition(condition: .notOnQueue(.main))', link)

    def test_reconnect_and_ping(self):
        link = source('MirrorLink.swift')
        self.assertIn('static let backoff: [TimeInterval] = [1, 2, 5, 10]', link)
        self.assertIn('timer.schedule(deadline: .now() + 2, repeating: 2)', link)
        self.assertIn('MirrorWire.maxInputsPerSecond', link)
        self.assertIn('MirrorWire.maxWindows', link)

    def test_nothing_runs_while_off(self):
        controller = source('MirrorController.swift')
        self.assertIn('let wantHost = new.role == .share && new.kakao', controller)
        self.assertIn('let wantViewer = new.role == .view && new.kakao', controller)
        main = (APP / 'main.swift').read_text()
        # Only MirrorController starts mirroring; the panel card only reads its state.
        for name in ('MirrorHost(', 'MirrorViewerSession(', 'MirrorServer(', 'MirrorClient(', 'KakaoState.shared.start('):
            self.assertNotIn(name, main)
        panel = source('FacePanel.swift')
        self.assertIn('mirror.config.role == .view && mirror.config.kakao', panel)
        self.assertNotIn('MirrorController.shared.start', panel)

    def test_host_follows_kakao_state_and_captures_only_when_ready(self):
        host = source('MirrorHost.swift')
        self.assertIn('KakaoState.shared.start("mirror")', host)
        self.assertIn('KakaoState.shared.stop("mirror")', host)
        self.assertIn('KakaoState.changed', host)
        self.assertIn('!viewers.get.isEmpty && KakaoState.shared.value == .ready', host)
        self.assertIn('guard c.role == .view, capturing.get else { return }', host)
        self.assertIn('MirrorStateFile.write', host)
        self.assertIn('"last_input"', host)
        self.assertIn('X-ESP-Token', host)
        for route in ('kakao/ai_status', 'kakao/chats', 'kakao/read', 'kakao/search'):
            self.assertIn(route, host)

    @unittest.skipUnless(shutil.which('xcrun'), 'needs Xcode command line tools')
    def test_only_kakaos_own_windows_are_shared(self):
        """KakaoTalk opens a small "Window" of its own while it is captured; it is not one of its
        accessibility windows and must not be shared (it showed as a tiny second mirror)."""
        host = source('MirrorHost.swift')
        self.assertIn('let shown = kakao.filter', host)
        self.assertIn('for w in shown.sorted(', host)
        rules = host.split('    static func shown(')[1].split('\n    static func same(')[0]
        same = host.split('    static func same(')[1].split('\n    }\n')[0]
        program = ('import CoreGraphics\nenum C {\n    static func shown(' + rules + '\n    static func same(' + same + '\n    }\n}\n'
                   'let main = CGRect(x: 60, y: 60, width: 400, height: 642)\n'
                   'let helper = CGRect(x: 66, y: 66, width: 66, height: 20)\n'
                   'var found = 0\n'
                   'precondition(C.shown(layer: 0, title: "KakaoTalk", frame: main, known: false, axFrames: [main]) { found += 1 })\n'
                   'precondition(found == 1)\n'
                   'precondition(!C.shown(layer: 0, title: "Window", frame: helper, known: false, axFrames: [main]) { found += 1 })\n'
                   'precondition(found == 1)\n'
                   'precondition(C.shown(layer: 101, title: "", frame: helper, known: false, axFrames: [main]))\n'
                   'precondition(C.shown(layer: 0, title: "KakaoTalk", frame: main.offsetBy(dx: 300, dy: 0), known: true, axFrames: [main]))\n'
                   'precondition(!C.shown(layer: 0, title: "Window", frame: helper, known: false, axFrames: nil))\n'
                   'precondition(C.shown(layer: 0, title: "동생", frame: main, known: false, axFrames: nil))\n'
                   'print("ok")\n')
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / 'main.swift').write_text(program)
            built = subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-Onone', '-o', str(Path(tmp) / 'shown'),
                                    str(Path(tmp) / 'main.swift')], capture_output=True, text=True, timeout=300)
            self.assertEqual(built.returncode, 0, built.stderr[-2000:])
            ran = subprocess.run([str(Path(tmp) / 'shown')], capture_output=True, text=True, timeout=30)
            self.assertEqual(ran.stdout.strip(), 'ok', ran.stderr[-2000:])

    def test_input_is_checked_before_every_event(self):
        rules = source('MirrorInput.swift')
        apply = rules.split('private func apply(')[1].split('\n    }\n')[0]
        for event in ('"click"', '"scroll"', '"key"', '"text"'):
            self.assertIn(event, apply)
        self.assertEqual(apply.count('ready(pid, target'), 4)
        self.assertIn('return Self.owner(at: p) == pid && enabled.get && !Self.screenLocked && frontmost.get == pid', rules)
        self.assertIn('release || ready(pid, target, at: p', rules)
        # The window list counts the Dock's click-through full-screen window as on top of KakaoTalk.
        self.assertIn('AXUIElementCopyElementAtPosition', rules)
        self.assertNotIn('CGWindowListCopyWindowInfo', rules)
        self.assertIn('if frontmost.get != pid {', rules)
        self.assertIn('keyboardSetUnicodeString', rules)
        self.assertIn('e.postToPid(pid)', rules)

    def test_viewer_composes_text_here(self):
        viewer = source('MirrorViewer.swift')
        self.assertIn('NSTextInputClient', viewer)
        self.assertIn('AVSampleBufferDisplayLayer', viewer)
        self.assertIn('func setMarkedText(', viewer)
        self.assertIn('owner.send(["type": "text", "text": text])', viewer)
        self.assertIn('"role": "view", "connected": linked', viewer)

    def test_every_mirroring_text_has_korean(self):
        def keys(path):
            run = subprocess.run(['plutil', '-convert', 'json', '-o', '-', str(path)], capture_output=True, text=True)
            return set(json.loads(run.stdout))
        known = keys(APP / 'Resources/ko.lproj/Localizable.strings') | keys(ROOT / 'tools/tests/mirror_check/ko.strings')
        used = set()
        for name in ('MirrorLink.swift', 'MirrorHost.swift', 'MirrorViewer.swift', 'MirrorInput.swift', 'KakaoUnread.swift', 'MirrorTab.swift'):
            used |= set(re.findall(r'L\("((?:[^"\\]|\\.)*)"\)', source(name)))
        card = source('FacePanel.swift').split('private struct MirrorPanelCard')[1].split('\nprivate struct ')[0]
        used |= set(re.findall(r'L\("((?:[^"\\]|\\.)*)"\)', card))
        self.assertEqual(sorted(used - known), [])


class StateFile(unittest.TestCase):
    def test_fields_the_app_writes_are_the_ones_python_reads(self):
        mirror_access.STATE.parent.mkdir(parents=True, exist_ok=True)
        try:
            mirror_access.STATE.write_text(json.dumps(dict(role='view', connected=True, allowed_ais=['claude'], kakao_state='ready',
                                                           peer=dict(name='Mac mini', host='100.98.120.78', port=47823),
                                                           updated=time.time())))
            self.assertEqual(mirror_access.peer(), ('100.98.120.78', 47823, 'Mac mini'))
            self.assertEqual(mirror_access.allowed_ais(), ['claude'])
            mirror_access.STATE.write_text(json.dumps(dict(role='share', viewers=1, last_input=time.time(), updated=time.time())))
            self.assertTrue(mirror_access.busy())
        finally:
            mirror_access.STATE.unlink(missing_ok=True)
        viewer = source('MirrorViewer.swift')
        for field in ('"role"', '"connected"', '"allowed_ais"', '"kakao_state"', '"peer"', '"host"', '"port"', '"name"'):
            self.assertIn(field, viewer)


if __name__ == '__main__':
    unittest.main()
