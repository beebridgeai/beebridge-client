# 客户端安装包备份

北京地域的 `oss://beebridge/clients/` 沿用 Bucket 的公共读权限。**知道链接的人可以下载尚未发布的候选包。** 需要保密时，用 `BEEBRIDGE_OSS_PYTHON=''` 运行本地打包命令。备份不会创建 GitHub Release，也不会修改官网下载地址。

| 平台 | OSS 目录 |
| --- | --- |
| macOS | `clients/macos/<release 或 local>/v<版本>-build<构建号>/<SHA-256>/` |
| Windows | `clients/windows/<preview 或 release>/v<版本>/<架构>/<SHA-256>/` |

每个目录只含一个安装包和只列该文件的 `SHA256SUMS`。上传前逐个核对本地清单，上传时提交 Content-MD5 并禁止覆盖，再核对远端长度与 ETag。相同版本的不同内容各自保留。构建记录、日志、公证材料和凭据不上传。

## 本地打包机

在可信的打包机创建 Python 虚拟环境并运行 `python -m pip install -r scripts/requirements-oss.txt`。设置 `BEEBRIDGE_OSS_PYTHON` 为该环境的 Python 路径，或指向只在调用上传脚本时注入凭据并将全部参数传给 Python 的启动脚本。macOS 可在仓库执行 `git config --local beebridge.ossPython /path/to/launcher`，环境变量优先。未配置的开发机默认不上传。

上传进程读取 `OSS_ACCESS_KEY_ID` 和 `OSS_ACCESS_KEY_SECRET`，临时凭据还需 `OSS_SESSION_TOKEN`。授权仅需目标平台目录的 `oss:PutObject` 和 `oss:GetObject`。凭据放在仓库外。上传失败会返回非零状态并保留本地安装包。用同一环境执行以下命令即可补传，无需重新打包。

```sh
"$BEEBRIDGE_OSS_PYTHON" -I scripts/backup_installers.py build/macos-desktop/release/v0.1.0-build26
```

```powershell
& $env:BEEBRIDGE_OSS_PYTHON -I scripts/backup_installers.py apps/windows/artifacts/preview-0.1.14.36-x64
```

## GitHub Actions

Windows 相关改动进入 `main` 或在 `main` 手动运行 Windows 工作流时，双架构构建和验收通过后，独立任务下载制品并备份。公开 `windows-v*` 发行版时，工作流从发行页下载两个安装包和合并清单，按架构拆分并校验。发行版补传可在 `main` 手动运行 Windows 工作流，填写 `release_tag`。预览包补传可重跑失败的备份任务。

只有备份任务申请 OIDC 临时凭据。仓库变量 `BEEBRIDGE_OSS_PROVIDER_ARN` 和 `BEEBRIDGE_OSS_ROLE_ARN` 分别指定身份提供商和角色。角色信任策略限定本仓库的 `main` 分支和 `windows-v*` 标签。PR 测试不取得上传凭据。
