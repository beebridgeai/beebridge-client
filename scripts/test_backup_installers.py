import hashlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock

import backup_installers as uploader


class BackupTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.directory = Path(folder.name)
        self.client = Mock()
        self.remote = {}

        def put(request):
            self.assertEqual(request.bucket, 'beebridge')
            self.assertIsNone(request.acl)
            self.assertTrue(request.forbid_overwrite)
            if request.key in self.remote:
                error = Mock(code='FileAlreadyExists')
                raise uploader.oss.exceptions.OperationError(name='PutObject', error=error)
            self.remote[request.key] = request.body.read()

        def head(request):
            data = self.remote[request.key]
            return Mock(content_length=len(data), etag='"' + hashlib.md5(data).hexdigest() + '"')

        self.client.put_object.side_effect = put
        self.client.head_object.side_effect = head

    def add(self, name, data=b'fixture'):
        path = self.directory / name
        path.write_bytes(data)
        digest = hashlib.sha256(data).hexdigest()
        with (self.directory / 'SHA256SUMS').open('ab') as manifest:
            manifest.write(f'{digest}  {name}\r\n'.encode('ascii'))
        return path, digest

    def test_mac_retry_and_conflict(self):
        path, digest = self.add('BeeBridge-1.2.3-build42-macos-universal2.dmg')
        (self.directory / 'BUILD.txt').write_text('private')
        prefix = f'clients/macos/release/v1.2.3-build42/{digest}'
        uploader.backup(self.client, [self.directory])
        self.assertEqual(set(self.remote), {f'{prefix}/{path.name}', f'{prefix}/SHA256SUMS'})
        del self.remote[f'{prefix}/SHA256SUMS']
        uploader.backup(self.client, [self.directory])
        self.assertEqual(self.remote[f'{prefix}/SHA256SUMS'], f'{digest}  {path.name}\n'.encode())
        self.remote[f'{prefix}/{path.name}'] = b'changed'
        with self.assertRaises(ValueError):
            uploader.backup(self.client, [self.directory])
        self.assertEqual(self.remote[f'{prefix}/{path.name}'], b'changed')

    def test_windows_combined_manifest(self):
        for arch in ('x64', 'arm64'):
            self.add(f'BeeBridge-preview-1.2.3-{arch}-Setup.exe', arch.encode())
        (self.directory / 'build-info.json').write_text('private')
        uploader.backup(self.client, [self.directory])
        self.assertEqual(len(self.remote), 4)
        for arch in ('x64', 'arm64'):
            digest = hashlib.sha256(arch.encode()).hexdigest()
            prefix = f'clients/windows/preview/v1.2.3/{arch}/{digest}'
            name = f'BeeBridge-preview-1.2.3-{arch}-Setup.exe'
            self.assertEqual(self.remote[f'{prefix}/{name}'], arch.encode())
            self.assertEqual(self.remote[f'{prefix}/SHA256SUMS'], f'{digest}  {name}\n'.encode())

    def test_verify_all_files_before_upload(self):
        self.add('BeeBridge-release-1.2.3.4-x64-Setup.exe')
        path, _ = self.add('BeeBridge-release-1.2.3.4-arm64-Setup.exe')
        path.write_bytes(b'changed')
        with self.assertRaises(ValueError):
            uploader.backup(self.client, [self.directory])
        self.client.put_object.assert_not_called()

    def test_reject_unlisted_paths_and_symlinks(self):
        path, _ = self.add('BeeBridge-1.2.3-build42-macos-universal2-adhoc.dmg')
        self.assertEqual(uploader.destination(path.name), 'clients/macos/local/v1.2.3-build42')
        path.rename(self.directory / 'other')
        path.symlink_to('other')
        with self.assertRaises(ValueError):
            uploader.backup(self.client, [self.directory])
        for name in ('../' + path.name, 'BUILD.txt', 'BeeBridge-other.exe'):
            with self.assertRaises(ValueError):
                uploader.destination(name)
        self.client.put_object.assert_not_called()
