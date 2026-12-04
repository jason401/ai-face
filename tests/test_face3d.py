"""The 3D face (app/macos/Face3D*.swift): its idle life with a seeded random source, and real
offscreen renders of a few moods (tools/tests/face3d_check). AIFACE_VRM_DIR=<folder with the .vrm
files> also renders the VRM characters."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import isolate  # noqa: E402,F401  (temporary HOME for the whole test run)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'core'))
from aiface import moods as face_modes  # noqa: E402

ARCH = os.uname().machine


@unittest.skipUnless(shutil.which('xcrun'), 'needs Xcode command line tools')
class Face3DChecks(unittest.TestCase):
    def test_swift_face3d(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'face3d_check'
            built = subprocess.run([
                'xcrun', 'swiftc', '-swift-version', '5', '-Onone', '-target', f'{ARCH}-apple-macos13.0',
                '-framework', 'Cocoa', '-framework', 'Metal', '-framework', 'RealityKit', '-o', str(binary),
                *(str(ROOT / 'app/macos' / name) for name in ('Face.swift', 'Face3DLife.swift', 'Face3DRender.swift', 'Face3DCharacter.swift', 'Face3DVRM.swift')),
                str(ROOT / 'tools/tests/face3d_check/main.swift'),
            ], capture_output=True, text=True, timeout=600)
            self.assertEqual(built.returncode, 0, built.stderr[-2000:])
            moods = Path(tmp) / 'moods.json'
            moods.write_text(json.dumps(face_modes.emotions()))
            out = os.environ.get('AIFACE_FACE3D_PNGS', '')
            # VRM characters render only from a folder that has them (AIFACE_VRM_DIR); never a download.
            env = {k: v for k, v in os.environ.items() if k != 'AIFACE_CHARACTERS_DIR'}
            if os.environ.get('AIFACE_VRM_DIR'):
                env['AIFACE_CHARACTERS_DIR'] = os.environ['AIFACE_VRM_DIR']
            run = subprocess.run([str(binary), str(moods), *([out] if out else [])],
                                 capture_output=True, text=True, timeout=180, env=env)
            print(run.stdout, end='')
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn('face3d: OK', run.stdout)


if __name__ == '__main__':
    unittest.main()
