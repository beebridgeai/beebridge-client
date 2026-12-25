"""Stage the two verified Windows preview installers from one Actions run."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import tempfile


def stage(packages, commit, output):
    if output.exists():
        raise FileExistsError(output)
    if not re.fullmatch(r'[0-9a-f]{40}', commit):
        raise ValueError('Expected the full source commit.')
    version = None
    checksums = []
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        assets = Path(temp) / 'assets'
        assets.mkdir()
        for arch in ('x64', 'arm64'):
            root = packages / f'BeeBridge-Windows-preview-{arch}'
            manifests = list(root.glob('preview-*/build-info.json'))
            if len(manifests) != 1:
                raise ValueError(f'Expected one {arch} build.')
            directory = manifests[0].parent
            info = json.loads(manifests[0].read_text(encoding='utf-8-sig'))
            if version is None:
                version = info['version']
                if not re.fullmatch(r'\d+\.\d+\.\d+(?:\.\d+)?', version, re.ASCII):
                    raise ValueError('Invalid preview version.')
            if (info['commit'] != commit or info['windowsSourcesModified'] is not False
                    or info['channel'] != 'preview' or info['architecture'] != arch
                    or info['version'] != version or directory.name != f'preview-{version}-{arch}'):
                raise ValueError(f'Unexpected {arch} build metadata.')
            name = f'BeeBridge-preview-{version}-{arch}-Setup.exe'
            source = directory / name
            if source.is_symlink() or not source.is_file() or source.stat().st_size == 0:
                raise ValueError(f'Missing or invalid {name}.')
            target = assets / name
            shutil.copyfile(source, target)
            digest = hashlib.sha256()
            with target.open('rb') as binary:
                for chunk in iter(lambda: binary.read(1024 * 1024), b''):
                    digest.update(chunk)
            entry = f'{digest.hexdigest()}  {name}'
            if (directory / 'SHA256SUMS').read_text(encoding='ascii').splitlines() != [entry]:
                raise ValueError(f'Checksum mismatch for {name}.')
            checksums.append(entry)
        (assets / 'SHA256SUMS').write_bytes(('\n'.join(checksums) + '\n').encode('ascii'))
        assets.rename(output)
    return version


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('packages', type=Path)
    parser.add_argument('commit')
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    print('Windows preview', stage(args.packages, args.commit, args.output))
