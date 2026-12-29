# Windows 构建与发行

## 安装与应用约定

| 项目 | 预览版 | 正式版 |
| --- | --- | --- |
| 渠道 | `preview` | `release` |
| 当前用户安装目录 | `%LOCALAPPDATA%\Programs\BeeBridge-Preview` | `%LOCALAPPDATA%\Programs\BeeBridge` |
| 进程互斥体 | `Local\BeeBridge.App.preview` | `Local\BeeBridge.App.release` |

两种架构使用同一渠道路径。`BeeBridge.exe` 放在安装目录顶层，`BeeBridgeCredential.exe` 放在 `Helpers` 子目录。应用从 `AppContext.BaseDirectory` 解析助手路径。安装标识分别为 `BeeBridge.Windows.preview` 和 `BeeBridge.Windows.release`，状态与凭据命名空间也按渠道隔离。切换渠道时，目标渠道检测到同一 scope 的有效绑定会拒绝覆盖，并提示先在原渠道恢复，再重新接入。安装器只处理程序文件。

构建流程用 `AssemblyMetadata` 为 App 注入 `BeeBridge.Channel`（`preview` 或 `release`）、`BeeBridge.HelperSHA256`（将要安装的 helper 的 64 位十六进制 SHA-256）、`BeeBridge.Publisher`（正式签名者叶证书的 SHA-256 指纹，预览为空）。助手也嵌入 `BeeBridge.Channel`。未通过发行脚本构建时摘要缺失，App 需要禁止写入 Codex 路由。正式版还需验证助手 Authenticode 信任链、时间戳和证书指纹。

安装器遇到同渠道升级时保留已安装路径和 AppId，禁止降级。App 正常运行时持有该渠道互斥体到退出。卸载器先提示，再启动同渠道已安装的 `BeeBridge.exe --prepare-uninstall` 并等待。App 在普通启动和单实例转发前先处理该参数，列出仍依赖助手的配置，得到用户确认后执行离线恢复并回读。退出码 `0` 表示已安全解除依赖或已核实无依赖。取消、冲突或失败时返回非零，安装文件及恢复材料保留。静默卸载传同一命令，改由 `BEEBRIDGE_UNINSTALL_SILENT=1` 环境变量标记，App 仅在核实无依赖时允许继续。

## 在 Windows 上构建预览

从 `apps/windows` 运行以下命令。使用宿主架构的 PowerShell 7 和 `global.json` 固定的 .NET SDK `10.0.405`。从 macOS 或 Linux 单独验证业务逻辑时，直接运行下列 `BeeBridge.Core.Tests` 的 `dotnet test` 命令并去掉 `--no-restore`。WinUI 使用 Windows App SDK `2.7.2` 和 NuGet 锁文件固定的依赖。`install-inno.ps1` 从官方发布下载并核对 Inno Setup `7.1.1` 的 SHA-256。已有该版本的 `ISCC.exe` 时，可以直接传入其路径。[Windows App SDK 2.7.2](https://github.com/microsoft/WindowsAppSDK/releases/tag/v2.7.2) · [Inno Setup 7.1.1](https://github.com/jrsoftware/issrc/releases/tag/is-7_1_1)

```powershell
$arch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
dotnet restore BeeBridge.slnx --locked-mode
dotnet test tests/BeeBridge.Core.Tests/BeeBridge.Core.Tests.csproj --configuration Release --no-restore
dotnet test tests/BeeBridge.Tests/BeeBridge.Tests.csproj --configuration Release --no-restore
$inno = Join-Path ([IO.Path]::GetTempPath()) ('BeeBridge-Inno-' + [guid]::NewGuid())
$compiler = ./release/install-inno.ps1 -Destination $inno
./release/build.ps1 -Architecture $arch -Channel preview -InnoCompiler $compiler
```

输出位于 `artifacts/preview-0.1.14.39-<架构>/`，包含 `BeeBridge-preview-0.1.14.39-<架构>-Setup.exe`、`SHA256SUMS` 与 `build-info.json`。同一输出目录已有制品时脚本会停止，重新生成前先移走上次输出。预览允许 Authenticode 未签名，下载后的 Setup 可用 `Get-FileHash -Algorithm SHA256` 对照清单。App 用目录部署，安装包内带对应架构的 .NET 和 Windows App SDK 运行时，helper 是 .NET 自包含单文件。

| 构建 runner | 允许安装的系统 | Setup 的 PE Machine | App、helper、CoreCLR、WinUI 的 PE Machine |
| --- | --- | --- | --- |
| `windows-2025` | Windows 10 21H1（19043）及以上 x64 | `0x8664` | `0x8664` |
| `windows-11-arm` | Windows 11（22000）及以上 ARM64 | `0x8664` | `0xaa64` |

x64 安装器在缺少 `QueueUserAPC2` 的 Windows 10 上选择兼容构建。该构建为主程序和凭据助手设置 `CetCompat=false`，避免 .NET 10 在启动时以 `0x80131506` 退出。`build-info.json` 的 `windows10Compat` 记录这套程序及程序集的哈希。其他系统使用顶层哈希对应的标准构建。系统升级后重新安装同版或新版即可重新选择构建。

Inno Setup 7.1.1 的 Setup 外壳支持 x86 和 x64。本工程使用 x64 外壳，ARM64 系统通过 Windows 11 x64 仿真运行安装器，已安装的 App、helper 和运行时原生执行。打包检查分别使用上表的 PE 值，脚本还检查实际安装的二进制与构建哈希一致。[Inno Setup 架构说明](https://jrsoftware.org/ishelp/topic_setup_setuparchitecture.htm) · [GitHub 托管 runner](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)

## 双架构预览版发布

Windows 版本号由 `build.ps1` 的 `Version` 指定。与 macOS 同批发布时，第四段使用对应的 macOS 构建号。例如 `0.1.14.39` 对应 macOS build 39。修改 `apps/windows/` 后推送到 `build/windows-*` 分支，或在 Actions 中手动运行 Windows 工作流并留空 `release_tag`。两个原生构建任务都成功后，`Stage Windows preview` 会核对两个架构的提交、版本、渠道、源码状态和安装包 SHA-256。校验通过后，下载 `BeeBridge-Windows-release-assets`，解压得到两个 EXE 和一份 `SHA256SUMS`。各架构的原始制品仍保留 `build-info.json` 供验收使用。

发布前完成下方设备验收。将同一提交的两个 EXE、合并后的 `SHA256SUMS` 和对应的独立清单签名 `SHA256SUMS.sig` 附加到同一份预发布草稿，例如 `windows-v0.1.14.39-preview.1`，标题为「蜂桥 Windows 0.1.14.39 预览版」。缺少清单签名时，客户端只提供手动安装入口。发布后重新下载并核对四份附件，再更新仓库首页的 GitHub Releases 链接。工作流不会自动发布。

## 正式包签名

在单独批准的正式签名环境中，向 `build.ps1` 传 `-Channel release`、实际 `-Version`、Windows SDK 的 `-SignTool` 路径、`-SigningThumbprint`、`-PublisherSha256` 与 `-TimestampUrl`。`SigningThumbprint` 是用于从当前用户证书存储选择签名证书的 SHA-1 指纹。`PublisherSha256` 是独立确认过的同一公开叶证书的 SHA-256 指纹。`TimestampUrl` 是 HTTPS RFC 3161 时间戳服务。

脚本先签并验 helper，再将它的签后哈希和发布者指纹嵌入 App，随后签并验 `BeeBridge.exe`、`BeeBridge.dll`。Inno 使用同样的签名校验生成 Setup 和卸载器。每一步都要求验证可信 Authenticode 链、有可信时间戳且发布者 SHA-256 匹配，成功后才将候选包和校验文件移入交付目录。PR workflow 只调用 `preview`。[SignTool 文档](https://learn.microsoft.com/windows/win32/seccrypto/signtool)

## 验收

CI 分别运行两套测试、生成预览包，并在新的 runner 会话验证安装、App 报告进程正在运行时卸载被拒绝且保留 helper，以及无活动绑定时的静默卸载。构建制品与 TRX、安装日志由 Actions 分别上传。可在干净的测试用户下用 `./release/smoke-preview.ps1 -ArtifactDirectory <制品目录>` 复跑安装器检查。

设备验收还需覆盖桌面启动、关闭到托盘、带活动绑定升级、输入被外部改动后的卸载冲突、交互恢复后卸载，以及预览和正式渠道同时存在时的 scope 拒绝和切换。若安装意外中断，使用同一渠道的相同或更新版本修复，安装器保留既有助手路径和恢复记录。正式签名及时间戳需用实际签名的两个制品验证。

## OSS 备份

Windows 工作流在 `main` 构建并验证双架构预览包后自动备份。发布 `windows-v*` 发行版时，工作流会核对发行页的实际安装包并备份。PR 构建不上传 OSS。本地打包机可设置 `BEEBRIDGE_OSS_PYTHON` 启用相同的备份步骤。备份文件允许公开下载，配置和失败重试见 [OSS 备份说明](../../../docs/oss-backup.md)。
