"""Seeded idle motion and offscreen renders of the built-in 3D faces.
AIFACE_VRM_DIR=<folder with the .vrm files> also renders the downloaded samples."""
import json
import os
import plistlib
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
            contents = Path(tmp) / 'Face3DCheck.app' / 'Contents'
            binary = contents / 'MacOS' / 'face3d_check'
            binary.parent.mkdir(parents=True)
            resources = contents / 'Resources'
            resources.mkdir()
            (contents / 'Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'local.aiface.face3dcheck',
                'CFBundleExecutable': binary.name,
                'CFBundlePackageType': 'APPL',
            }))
            shutil.copyfile(ROOT / 'app/macos/Resources/Sol.vrm', resources / 'Sol.vrm')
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
            # Downloadable samples render only from the supplied fixture directory.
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
