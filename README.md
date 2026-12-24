# BeeBridge 客户端

蜂桥桌面客户端支持 macOS 和 Windows。你可以在连接中心安装和打开 Codex、Claude Desktop 和 WorkBuddy，分别为它们接入蜂桥或恢复原配置，也可以查看钱包余额和近 7 天消费。

## 下载与安装

| 设备 | 系统要求 | 版本 | 安装包 |
| --- | --- | --- | --- |
| Mac（Apple 芯片或 Intel） | macOS 14 及以上 | 0.1.0（build 26） | [下载通用版 DMG](https://github.com/beebridgeai/beebridge-client/releases/download/macos-v0.1.0-build26/BeeBridge-0.1.0-build26-macos-universal2.dmg) |
| Windows x64（Intel 或 AMD） | Windows 10 21H1（19043）及以上，含 Windows 11 | 0.1.12 预览版 | [下载 x64 EXE](https://github.com/beebridgeai/beebridge-client/releases/download/windows-v0.1.12-preview.1/BeeBridge-preview-0.1.12-x64-Setup.exe) |
| Windows ARM64 | Windows 11（22000）及以上 | 0.1.12 预览版 | [下载 ARM64 EXE](https://github.com/beebridgeai/beebridge-client/releases/download/windows-v0.1.12-preview.1/BeeBridge-preview-0.1.12-arm64-Setup.exe) |

- **macOS** 安装包已签名并通过 Apple 公证。打开 DMG，将蜂桥拖到「应用程序」文件夹。[macOS 发行说明与校验文件](https://github.com/beebridgeai/beebridge-client/releases/tag/macos-v0.1.0-build26)
- **Windows** 预览版仅为当前用户安装。升级前，在蜂桥的「设置」中点击「退出蜂桥」。两个安装包均未使用 Authenticode 签名。可在下载目录中用 PowerShell 运行以下命令，将结果与发行页 `SHA256SUMS` 中对应文件的值核对。[Windows 发行说明与校验文件](https://github.com/beebridgeai/beebridge-client/releases/tag/windows-v0.1.12-preview.1)

  ```powershell
  Get-FileHash -Algorithm SHA256 .\BeeBridge-preview-0.1.12-*-Setup.exe
  ```

## 关于蜂桥 AI

蜂桥 AI（BeeBridge）为开发者和团队提供统一的模型 API，可以按需调用多家厂商的 AI 模型。蜂桥控制台提供 API Key 管理、调用日志和用量查询。[蜂桥 AI 官网](https://beeaicloud.com/)

## 授权登录

1. 在连接中心点击「连接账户」。macOS 上再点「打开浏览器授权」，Windows 会直接打开默认浏览器。
2. 在浏览器中登录蜂桥，核对账户和授权范围。客户端会申请读取账户资料、用量、API Key 列表和完整 Key 的权限。
3. 确认授权后，回到连接中心查看余额，点击「查看用量」查看消费明细。授权过期后，按提示重新连接账户。

桌面端使用 OAuth 2.0 与 PKCE 完成授权。账户访问令牌和工具使用的 API Key 保存在本机。[客户端账户协议](docs/client-contract.md)

- **macOS** 将凭据以明文保存在 `~/.beebridge/credentials.json`。文件只允许当前用户读写，同一用户下有权访问这个目录的程序也能读取。旧版升级后，如出现迁移提示，在连接中心确认一次即可沿用已有登录和工具配置。
- **Windows** 将账户令牌和工具凭据分别保存在当前用户的 Windows 凭据管理器中。

## 接入和恢复工具配置

1. 在「连接中心 → 本机工具」找到目标应用，尚未安装时点击「下载安装」。Windows 本地安装支持 Codex、Claude 的官方 MSIX 和 WorkBuddy 指定版本的 x64 用户安装包。
2. 如果工具已运行，先保存工作并完全退出。Windows 上请检查系统托盘，Codex 可能显示为 ChatGPT。
3. 在工具右侧选择「管理配置 → 接入蜂桥」。使用个人空间时，Windows 会预选第一个可用的 API Key，你也可以改选其他 Key。核对 Key 和配置后，按提示完成接入。
4. 点击对应的「打开」按钮启动应用。WorkBuddy 还需在对话中选择蜂桥模型。也可以从 macOS 菜单栏或 Windows 系统托盘打开工具。

断开蜂桥账户后，已接入的工具仍可继续使用原先选定的 Key。要切回接入前的服务，请在该工具的「管理配置」中选择「恢复原配置」（macOS）或「恢复配置」（Windows），核对恢复目标后确认。

### 使用企业的工作 Key

连接账户时申请工作空间访问，并在系统浏览器勾选同意。原来的个人授权需要主动重新连接。选择企业空间后，先核对工具卡片中的实际计费账户。切换空间只更新查看范围，Codex 和 Claude Desktop 需要分别改绑。WorkBuddy 目前仅支持个人 API Key。

1. 选择工具的「改用工作 Key」。如果已经有可用 Key，请核对脱敏标识。只有一把时会自动选中，多把时请自行选择。
2. 企业服务开启首次创建后，从未有过工作 Key 的成员可以在浏览器一次确认创建「默认工作 Key」（分组 `auto`）和本次授权。已经停用、删除或用完的 Key 请到企业控制台处理。
3. 返回客户端核对模型与配置，再保存并重新打开工具。取消本机保存会保留已创建的 Key。Claude 手动导入时先导出不含 Key 的 JSON，再通过单独的浏览器确认短时查看 Key。

旧 `beebridge` 配置可以安全保留时，客户端会说明将使用独立的 `beebridge_desktop`。它只接管默认路由。显式使用旧项的 Profile 继续使用原来的凭据，恢复原配置也可能恢复原来的计费账户。部分版本的 Codex 会按服务商筛选历史会话。旧会话可能暂时不在默认列表中，恢复原配置后可再次查看。蜂桥不会迁移或删除会话文件。请在新会话中核对用量。

## 界面预览

### 连接中心

**Windows** · 两款工具可以使用不同的服务。下图中 Claude Desktop 已接入蜂桥，Codex 仍使用其他服务。

![Windows 连接中心，显示两款工具的当前配置、管理入口和账户概览](docs/screenshots/windows-connection-center.png)

**macOS** · 首次接入 Codex 时可沿用当前模型。想指定模型时展开「高级模型设置」。

![蜂桥连接中心，显示 Codex、Claude Desktop 的配置和账户概览](docs/screenshots/connection-center.png)

### 账户用量

按北京时间查看消费金额、请求数、Tokens 和缓存命中率。热力图可以查看近 30 天或近一年的每日用量。

**Windows** · 在热力图上切换 Token、请求或费用，选中日期后可用方向键逐日查看。

![Windows 账户用量，显示每日热力图、每小时消费趋势和模型明细](docs/screenshots/windows-account-usage.png)

**macOS** · 近 24 小时、今天和昨天的消费趋势按小时显示，近 7 天和近 30 天按日显示。

![账户用量概览和按日显示的用量热力图](docs/screenshots/account-usage.png)

### WorkBuddy 国内个人版

未接入时，连接中心显示「官方默认」。应用配置后显示「已配置 N 个蜂桥模型」，只统计蜂桥管理并核对通过的模型。

安装后先在 WorkBuddy 中完成登录。蜂桥 API Key 用于模型调用，WorkBuddy 仍显示自己登录的账号。在蜂桥中选择「管理配置 → 接入蜂桥」。每次打开配置或切换 API Key 时，列表默认收起，自动选中全部可用对话模型和工具调用，并跳过与手动配置同名的模型。展开「模型列表」可搜索、单独勾选或清空。对不支持工具调用的模型，请取消该选项。支持直接写入时，「个人版」默认勾选，确认后才会写入文件。

再次配置时选择「管理配置 → 更换 API Key 或模型」。所有勾选项共用所选 Key。取消勾选后应用会移除对应的蜂桥模型，换 Key 时请核对新 Key 无权使用的模型。「恢复配置」会移除所有由蜂桥管理的模型。

**WorkBuddy 的模型文件会明文保存所选 Key。** 请勿分享该文件。在 WorkBuddy「新建任务」的模型选择器中，从「自定义模型」选择带蜂桥名称的模型。后续新任务可沿用该选择，已有会话和辅助任务不会自动切换。使用模型可能产生蜂桥费用。

无法确认版本或目录时，打开「查看配置步骤」，按 [WorkBuddy 模型配置说明](https://www.workbuddy.cn/docs/workbuddy/From-Beginner-to-Expert-Guide/Function-Description/Model) 添加自定义模型，接口填写 `https://api.beeaicloud.com/v1/chat/completions`。蜂桥只恢复自己写入且仍能核对的条目。自行添加的模型请在 WorkBuddy 内删除。

### Claude Desktop Gateway

**Windows** 上先从系统托盘退出 Claude，再接入或恢复配置。蜂桥可直接配置 Claude Desktop 19.9903.1.0 的 x64 MSIX 版。其他版本或无法确认配置目录时，请按向导在 Claude 中导入 JSON、填写 Key 并应用配置。导出的 JSON 不含 Key。[Windows 配置说明](apps/windows/README.md#连接账户和工具)

**macOS** 上选择模型 API Key 后，可以使用蜂桥 Gateway 的自动模型发现。也可以在恢复对话框切回接入前的 Profile。完全退出并重新打开 Claude Desktop 后加载所选配置。

#### 接入蜂桥

![为 Claude Desktop 选择模型 API Key 并应用蜂桥配置](docs/screenshots/claude-desktop-connect.png)

#### 恢复原配置

![查看恢复目标并切回原 Claude Desktop Profile](docs/screenshots/claude-desktop-restore.png)

### macOS 菜单栏

菜单栏提供与连接中心相同的打开方式。在「设置…」里可以打开蜂桥控制台，也可以启用「开机自启动」，让蜂桥在登录 Mac 时驻留菜单栏。旧版曾接管 Claude Code CLI 时，设置里还会出现恢复原配置的入口。

<img src="docs/screenshots/menu-bar.png" alt="蜂桥菜单栏，显示钱包余额和两款桌面应用的快捷操作" width="320">

## 从源码构建

先克隆仓库，进入项目根目录。

```sh
git clone https://github.com/beebridgeai/beebridge-client.git
cd beebridge-client
```

### macOS

在装有完整 Xcode 的 Mac 上运行 SwiftPM 测试并打开原生工程。开发基线为 Xcode 26.3。

```sh
swift test --package-path apps/macos/BeeBridge --force-resolved-versions
open apps/macos/BeeBridge/BeeBridge.xcodeproj
```

在 Xcode 中选择 `BeeBridge` scheme 和 My Mac 后运行。Xcode 会把凭据助手嵌入应用。完整发行构建、两种签名模式和校验方法见发布手册。[macOS 使用说明](apps/macos/BeeBridge/README.md) · [发布手册](apps/macos/BeeBridge/release/README.md)

### Windows

Windows 客户端基于 WinUI 3。使用与目标架构一致的 Windows 构建机，安装 `apps/windows/global.json` 指定的 .NET SDK。用原生架构的 PowerShell 7 运行以下命令，脚本会下载并校验 Inno Setup，然后生成预览安装包。

```powershell
Set-Location apps/windows
$arch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
$inno = Join-Path ([IO.Path]::GetTempPath()) ('BeeBridge-Inno-' + [guid]::NewGuid())
$compiler = ./release/install-inno.ps1 -Destination $inno
./release/build.ps1 -Architecture $arch -Channel preview -InnoCompiler $compiler
```

构建完成后，在 `apps/windows/artifacts/` 下查找对应架构的安装包和校验文件。[Windows 使用与测试](apps/windows/README.md) · [Windows 构建与发行](apps/windows/release/README.md)

## 平台与贡献

iOS 和 Android 版本在路线图中。确定移动端使用场景后分别建立 `apps/ios/`、`apps/android/`。

客户端变更通过本仓库的 pull request 合入。报告问题时可附系统和客户端版本、复现步骤与脱敏结果。账户授权、数据口径和平台差异在协议文档中维护。[客户端协议](docs/client-contract.md)

项目使用 Apache License 2.0。TOMLDecoder 与 LobeHub 图标各自保留 MIT 声明。产品名称和商标归各自权利人。[项目许可证](LICENSE) · [TOMLDecoder](apps/macos/BeeBridge/Sources/Desktop/UI/Assets/LICENSE.TOMLDecoder) · [LobeHub 图标](apps/macos/BeeBridge/Sources/Desktop/UI/Assets/LICENSE.lobe-icons)
