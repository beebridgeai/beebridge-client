"""Back up verified BeeBridge installers and their per-file checksums to OSS."""

import base64
import hashlib
import io
import re
import sys
from pathlib import Path

import alibabacloud_oss_v2 as oss

BUCKET = 'beebridge'
REGION = 'cn-beijing'
MAC = re.compile(r'BeeBridge-([0-9]+\.[0-9]+\.[0-9]+-build[0-9]+)-macos-universal2(-adhoc)?\.dmg')
WINDOWS = re.compile(r'BeeBridge-(preview|release)-([0-9]+(?:\.[0-9]+){2,3})-(x64|arm64)-Setup\.exe')


def destination(name):
    mac = MAC.fullmatch(name)
    if mac:
        channel = 'local' if mac[2] else 'release'
        return f'clients/macos/{channel}/v{mac[1]}'
    win = WINDOWS.fullmatch(name)
    if win:
        return f'clients/windows/{win[1]}/v{win[2]}/{win[3]}'
    raise ValueError('校验清单含有无法识别的安装包名称。')


def installers(directory):
    manifest = directory / 'SHA256SUMS'
    if manifest.is_symlink() or not manifest.is_file():
        raise ValueError('缺少有效的 SHA256SUMS。')
    entries = {}
    for line in manifest.read_text(encoding='ascii').splitlines():
        match = re.fullmatch(r'([0-9a-fA-F]{64})  (.+)', line)
        if not match or match[2] in entries:
            raise ValueError('SHA256SUMS 格式错误或包含重复文件。')
        name = match[2]
        destination(name)
        entries[name] = match[1].lower()
    actual = {p.name for p in directory.iterdir() if MAC.fullmatch(p.name) or WINDOWS.fullmatch(p.name)}
    if not entries or actual != entries.keys():
        raise ValueError('安装包与 SHA256SUMS 中的文件列表不一致。')
    for name, expected in entries.items():
        path = directory / name
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f'安装包无效，已停止上传 {name}')
        sha256, md5 = hashlib.sha256(), hashlib.md5()
        with path.open('rb') as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b''):
                sha256.update(chunk)
                md5.update(chunk)
        if sha256.hexdigest() != expected:
            raise ValueError(f'SHA-256 校验失败，已停止上传 {name}')
        yield path, expected, md5.digest()


def put(client, key, body, md5):
    size = body.seek(0, 2)
    body.seek(0)
    try:
        client.put_object(oss.PutObjectRequest(
            bucket=BUCKET, key=key, body=body, forbid_overwrite=True,
            content_md5=base64.b64encode(md5).decode('ascii'),
            content_type='text/plain' if key.endswith('/SHA256SUMS') else 'application/octet-stream',
        ))
    except oss.exceptions.OperationError as error:
        if getattr(error.unwrap(), 'code', None) != 'FileAlreadyExists':
            raise
    # Single-part PutObject returns the content MD5 as the ETag.
    remote = client.head_object(oss.HeadObjectRequest(bucket=BUCKET, key=key))
    if remote.content_length != size or remote.etag.strip('"').lower() != md5.hex():
        raise ValueError(f'OSS 文件校验失败，未覆盖已有对象 {key}')
    print(f'已核验 oss://{BUCKET}/{key}')


def backup(client, directories):
    # Verify every input before publishing the first object.
    files = [item for directory in directories for item in installers(directory)]
    for path, sha256, md5 in files:
        prefix = f'{destination(path.name)}/{sha256}'
        with path.open('rb') as source:
            put(client, f'{prefix}/{path.name}', source, md5)
        checksum = f'{sha256}  {path.name}\n'.encode('ascii')
        put(client, f'{prefix}/SHA256SUMS', io.BytesIO(checksum), hashlib.md5(checksum).digest())


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit('请指定含 SHA256SUMS 的安装包目录。')
    try:
        config = oss.config.load_default()
        config.region = REGION
        config.credentials_provider = oss.credentials.EnvironmentVariableCredentialsProvider()
        backup(oss.Client(config), [Path(arg) for arg in sys.argv[1:]])
    except (OSError, ValueError) as error:
        sys.exit(f'备份失败，{error}')
    except oss.exceptions.BaseError as error:
        cause = error.unwrap() if isinstance(error, oss.exceptions.OperationError) else error
        sys.exit(f'OSS 备份失败（{getattr(cause, "code", type(cause).__name__)}），请检查上传权限和网络后重试。')
