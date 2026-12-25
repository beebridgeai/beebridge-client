import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from stage_preview import stage


class PreviewTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.packages = Path(temp.name)
        self.output = self.packages / 'staged'
        self.commit = 'a' * 40
        self.x64 = self.add_build('x64')

    def add_build(self, arch, version='0.1.14.36', **changes):
        folder = self.packages / f'BeeBridge-Windows-preview-{arch}' / f'preview-{version}-{arch}'
        folder.mkdir(parents=True)
        info = dict(commit=self.commit, windowsSourcesModified=False, version=version,
                    channel='preview', architecture=arch, setupArchitecture='x64')
        info.update(changes)
        (folder / 'build-info.json').write_text(json.dumps(info))
        installer = folder / f'BeeBridge-preview-{version}-{arch}-Setup.exe'
        installer.write_bytes(arch.encode())
        digest = hashlib.sha256(installer.read_bytes()).hexdigest()
        (folder / 'SHA256SUMS').write_bytes(f'{digest}  {installer.name}\r\n'.encode())
        return installer

    def test_stages_only_the_two_installers_and_manifest(self):
        arm = self.add_build('arm64')
        self.assertEqual(stage(self.packages, self.commit, self.output), '0.1.14.36')
        self.assertEqual({p.name for p in self.output.iterdir()}, {self.x64.name, arm.name, 'SHA256SUMS'})
        expected = ''
        for installer in (self.x64, arm):
            self.assertEqual((self.output / installer.name).read_bytes(), installer.read_bytes())
            expected += (installer.parent / 'SHA256SUMS').read_text()
        self.assertEqual((self.output / 'SHA256SUMS').read_bytes(), expected.encode())
        with self.assertRaises(FileExistsError):
            stage(self.packages, self.commit, self.output)

    def check_rejected(self):
        with self.assertRaises(ValueError):
            stage(self.packages, self.commit, self.output)
        self.assertFalse(self.output.exists())

    def test_missing_or_ambiguous_build(self):
        self.check_rejected()
        self.add_build('arm64')
        self.add_build('arm64', '0.1.13')
        self.check_rejected()

    def test_mixed_versions(self):
        self.add_build('arm64', '0.1.14.35')
        self.check_rejected()

    def test_modified_installer(self):
        self.add_build('arm64').write_bytes(b'changed')
        self.check_rejected()

    def test_wrong_build_metadata(self):
        info = self.add_build('arm64').parent / 'build-info.json'
        original = json.loads(info.read_text())
        for key, value in [('architecture', 'x64'), ('commit', 'b' * 40),
                           ('windowsSourcesModified', True), ('channel', 'release')]:
            with self.subTest(key=key):
                info.write_text(json.dumps({**original, key: value}))
                self.check_rejected()
