# BeeBridge 客户端

在蜂桥的连接中心，你可以安装和打开 Codex、Claude Desktop 和 WorkBuddy，为每款工具选择蜂桥模型或恢复原配置，还可以查看钱包余额和近 7 天消费。

## 下载与安装

**本次更新**　macOS build 39 修复了更新弹窗阻止旧版蜂桥退出的问题。Windows 预览版 0.1.14.39 与上一版功能相同。

从 macOS build 37 和 Windows 0.1.14.37 起，可在客户端右上角点击「[检查更新](#检查更新)」。更早的版本请直接下载下表中的安装包，无需逐版升级。

下表列出 [GitHub Releases](https://github.com/beebridgeai/beebridge-client/releases) 上最新的公开安装包。Mac 使用通用版。Windows 用户可在系统设置中查看「系统类型」，按处理器架构选择 x64 或 ARM64。

| 设备 | 系统要求 | 版本与发行说明 | 安装包 |
| --- | --- | --- | --- |
| Mac（Apple 芯片或 Intel） | macOS 14 及以上 | [0.1.0（build 39）](https://github.com/beebridgeai/beebridge-client/releases/tag/macos-v0.1.0-build39) | [下载通用版 DMG](https://github.com/beebridgeai/beebridge-client/releases/download/macos-v0.1.0-build39/BeeBridge-0.1.0-build39-macos-universal2.dmg) |
| Windows x64（Intel 或 AMD） | Windows 10 21H1（19043）及以上，含 Windows 11 | [0.1.14.39 预览版](https://github.com/beebridgeai/beebridge-client/releases/tag/windows-v0.1.14.39-preview.1) | [下载 x64 EXE](https://github.com/beebridgeai/beebridge-client/releases/download/windows-v0.1.14.39-preview.1/BeeBridge-preview-0.1.14.39-x64-Setup.exe) |
| Windows ARM64 | Windows 11（22000）及以上 | [0.1.14.39 预览版](https://github.com/beebridgeai/beebridge-client/releases/tag/windows-v0.1.14.39-preview.1) | [下载 ARM64 EXE](https://github.com/beebridgeai/beebridge-client/releases/download/windows-v0.1.14.39-preview.1/BeeBridge-preview-0.1.14.39-arm64-Setup.exe) |

- **macOS** 安装包已签名并通过 Apple 公证。打开 DMG，将蜂桥拖到「应用程序」文件夹。手动升级前，请从菜单栏退出蜂桥，替换原应用后再从「应用程序」打开。
- **Windows** 预览版仅为当前用户安装。手动升级前，在蜂桥的「设置」中点击「退出蜂桥」。两个安装包均未使用 Authenticode 签名，建议安装前先核对文件。

<details>
<summary>如何校验下载的安装包</summary>

**macOS**　将 [macOS 校验清单](https://github.com/beebridgeai/beebridge-client/releases/download/macos-v0.1.0-build39/SHA256SUMS) 和 DMG 保存到同一目录，在该目录的终端中运行以下命令。文件名后显示 `OK` 即表示校验通过。

```sh
shasum -a 256 -c SHA256SUMS
```

**Windows**　在下载目录中打开 PowerShell，运行以下命令。对照 [Windows 校验清单](https://github.com/beebridgeai/beebridge-client/releases/download/windows-v0.1.14.39-preview.1/SHA256SUMS) 中与下载文件同名的一行，确认 SHA-256 值一致。x64 和 ARM64 共用一份清单。

```powershell
Get-FileHash -Algorithm SHA256 .\BeeBridge-preview-0.1.14.39-*-Setup.exe
```

使用客户端更新时，蜂桥会先用内置公钥验证[清单签名](https://github.com/beebridgeai/beebridge-client/releases/download/windows-v0.1.14.39-preview.1/SHA256SUMS.sig)，再用清单中的 SHA-256 核对安装包。手动安装时无需单独下载 `.sig` 文件。

</details>

### 检查更新

蜂桥窗口可见时，客户端会自动检查 GitHub Releases，两次自动检查至少间隔 30 分钟。macOS 只检查正式版，Windows 预览版按本机架构选择 x64 或 ARM64 安装包。检查时若无法连接 GitHub，蜂桥不会弹出错误或更新提示。

1. 点击右上角的「检查更新」或「发现新版本」，查看可用更新和发行说明。选择「稍后再说」后，24 小时内不再提醒同一版本。
2. 点击「立即更新」开始下载。下载时可查看进度或取消。校验通过后，蜂桥会自动安装并打开新版。
3. 如果无法完成更新，点击「查看发行说明和安装包」，按上方步骤手动安装。

**从 macOS build 37 或 38 升级时**，如果新版已经打开，旧窗口却仍然显示「发现新版本」或「未能完成更新」，请在旧窗口点击「稍后再说」，然后按 ⌘Q 退出旧版，无需重复下载。从 build 39 开始，蜂桥会在新版启动后先关闭更新弹窗，再退出旧进程。

<img src="docs/screenshots/macos-client-update.png" alt="macOS 从 build 38 更新到 39 的弹窗示例，显示发行说明、稍后再说和立即更新" width="450">

## 关于蜂桥 AI

蜂桥 AI（BeeBridge）为开发者和团队提供统一的模型 API，可以按需调用多家厂商的 AI 模型。蜂桥控制台提供 API Key 管理、调用日志和用量查询。[蜂桥 AI 官网](https://beeaicloud.com/)

## 授权登录

1. 在连接中心点击「连接账户」。macOS 上再点「打开浏览器授权」，Windows 会直接打开默认浏览器。
2. 在浏览器中登录蜂桥，核对账户和授权范围。客户端会申请读取账户资料、用量、API Key 列表和完整 Key 的权限。
3. 授权成功后，点击「打开蜂桥客户端」返回连接中心。浏览器首次打开蜂桥时可能会要求确认。也可以直接关闭标签页，手动返回蜂桥。
4. 在连接中心确认账户已连接并查看余额。点击「查看用量」查看消费明细。授权过期后，按提示重新连接账户。

桌面端使用 OAuth 2.0 与 PKCE 完成授权。账户访问令牌和工具使用的 API Key 保存在本机。[客户端账户协议](docs/client-contract.md)

- **macOS** 将凭据以明文保存在 `~/.beebridge/credentials.json`。文件只允许当前用户读写，同一用户下有权访问这个目录的程序也能读取。旧版升级后，如出现迁移提示，在连接中心确认一次即可沿用已有登录和工具配置。
- **Windows** 将账户令牌和工具凭据分别保存在当前用户的 Windows 凭据管理器中。

## 首次接入工具

1. 在「连接中心 → 本机工具」找到目标应用，尚未安装时点击「下载安装」。Windows 支持选择 Codex 和 Claude 的官方 MSIX。安装 WorkBuddy 时，Windows x64 可直接下载或选择指定版本的 x64 用户安装包，Windows ARM64 会打开 WorkBuddy 官网下载页。
2. 使用 WorkBuddy 时，先在应用中完成登录。配置前请保存工作并完全退出目标工具。Windows 上请检查系统托盘，Codex 可能显示为 ChatGPT。
3. 在个人空间打开工具右侧的「管理配置」，选择「接入蜂桥」（macOS 的 Claude Desktop 选「Gateway 设置」）。Windows 会预选第一个可用的 API Key，你也可以改选其他 Key。核对 Key 和配置后，按提示完成接入。
4. 点击对应的「打开」按钮启动应用，也可以从 macOS 菜单栏或 Windows 系统托盘打开。使用 WorkBuddy 时，还需在对话中选择蜂桥模型。

## 个人空间与企业空间

> 上方列出的安装包均支持企业空间。本文截图使用演示数据。

**切换空间只会改变你看到的钱包、用量和可选 Key。每款工具用哪一个钱包，取决于它实际加载的 Key。** 例如，你可以让 Codex 使用企业钱包，同时让 Claude Desktop 使用个人钱包。

切换空间后，请在工具卡片上核对实际计费账户。Codex 和 Claude Desktop 可以分别改绑。[WorkBuddy 国内个人版](#workbuddy-国内个人版) 仅支持个人 API Key，选用蜂桥模型时按个人钱包计费。

### 授权和切换空间

| 平台 | 首次连接 | 已经连接个人账户 |
| --- | --- | --- |
| macOS | 点击「连接账户」，勾选「在浏览器中申请工作空间访问」，再打开浏览器授权 | 点击左下角账户，选择「重新授权工作空间」 |
| Windows | 点击「连接个人与企业账号」 | 点击左下角账户，选择「授权企业空间」 |

在浏览器勾选企业授权并确认。首次进入时默认显示个人空间。点击左侧栏顶部的空间名称，选择企业或「个人空间」。如果没有企业选项，请确认已同意企业授权，且当前账户是有效成员。客户端会在本机记住该账户的选择，网页端的选择独立保存。

下图已切回「个人空间」，但 Codex 卡片仍提示「此工具计费至 企业 A 工作钱包」。如果希望后续请求由个人支付，还要为 Codex 改用个人 Key。

![macOS 个人空间，Codex 仍使用企业 A 的工作钱包](docs/screenshots/personal.png)

### 修改工具的 Key 或模型

以下步骤适用于 Codex 和 Claude Desktop。先保存工作并完全退出目标工具，在「连接中心」找到它，打开「管理配置」。如果两款工具都要换，请分别操作。

| 要做的事 | 先切到 | macOS | Windows |
| --- | --- | --- | --- |
| 从个人转到企业，或从企业 A 转到企业 B | 目标企业 | 改用工作 Key | 改用工作 Key |
| 更换同一企业的工作 Key | 当前企业 | 调整工作 Key | 改用工作 Key |
| 从企业转回个人计费 | 个人空间 | 改用个人 Key | 改用个人 Key |
| 更换个人 Key 或模型 | 个人空间 | Codex 选「调整蜂桥配置」，Claude Desktop 选「Gateway 设置」 | 接入蜂桥 |

1. **选择 Key。** 核对名称和脱敏标识。只有一把可用工作 Key 时会自动选中。若企业允许首次创建，且你从未有过工作 Key，可授权创建「默认工作 Key」（分组 `auto`）。已有 Key 被停用、删除或额度用完时，请到企业控制台处理。
2. **核对并保存。** 使用工作 Key 时，在浏览器确认企业、钱包和目标工具。回到客户端核对配置位置，按提示保存。macOS 的 Codex 可展开「高级模型设置」更换模型。Windows 的工作 Key 向导不提供模型选择。取消本机保存不会删除刚创建的工作 Key。
3. **重新打开工具。** 检查卡片上的 Key 归属，再发起一次新请求，去对应空间查看用量。Codex 请新建会话。若仍显示「待生效」或「待核验」，先确认旧进程已退出，再核对实际配置。

| 首次创建默认工作 Key | 授权后检查模型并保存 |
| --- | --- |
| ![macOS 核对 Codex 的配置文件和工作钱包](docs/screenshots/work-create.png) | ![macOS 核对脱敏 Key 和高级模型设置](docs/screenshots/work-review.png) |

Claude Desktop 如需手动导入，先导出不含 Key 的 JSON 并在 Claude 中导入，再单独通过浏览器授权短时查看工作 Key，填入 Gateway API key，应用并重启。

### 恢复接入前的配置

如果只想改回个人计费，请用「改用个人 Key」。**恢复配置会写回接入前的设置**，目标可能是官方服务、其他网关或原先的蜂桥账户。

1. 保存工作，完全退出工具。在「管理配置」中选择「恢复原配置」（macOS）或「恢复配置」（Windows）。根据恢复目标，macOS 的 Codex 也可能显示「切回官方默认」或「恢复蜂桥配置」。
2. 核对 Codex 的配置文件、恢复后来源和字段变化，或 Claude Desktop 的原 Profile。遇到冲突先检查将被覆盖的值。下图中接入前没有配置文件，因此恢复时会移除蜂桥创建的文件。
3. 确认恢复并重新打开工具，检查服务来源。手动导入的 Claude 配置请按向导在 Claude 内恢复。

<img src="docs/screenshots/restore.png" alt="macOS 的 Codex 恢复预览，恢复后来源为官方" width="464">

断开蜂桥账户不会恢复工具配置，也不会撤销已经交给工具的 Key。如需停止该工作 Key 的后续调用，请在企业控制台停用它。

## Codex 接入配置

从 build 38 起，蜂桥沿用 Codex 默认的模型发现方式，不再写入 `model_catalog_url`。已接入的用户可完全退出 Codex，在「管理配置」中重新保存蜂桥配置，再打开 Codex 并新建会话。

保存时，蜂桥会保留已有的偏好设置。对尚未设置的项目，默认启用 API Key 模型发现、实时搜索、图片生成和目标功能，将评审模型设为 `gpt-6.2-sol`，并允许工作区沙箱中的命令访问网络。如需限制联网，可在接入前将 `sandbox_workspace_write.network_access` 设为 `false`。

### Codex 旧配置与历史会话

旧 `beebridge` 配置可以安全保留时，客户端会说明将使用独立的 `beebridge_desktop`。它只接管默认路由。显式使用旧项的 Profile 继续使用原来的凭据，恢复原配置也可能恢复原来的计费账户。部分版本的 Codex 会按服务商筛选历史会话。旧会话可能暂时不在默认列表中，恢复原配置后可再次查看。蜂桥不会迁移或删除会话文件。请在新会话中核对用量。

## 界面预览

### 连接中心

**Windows x64** · 右上角的「发现新版本」可打开更新详情。下图中 Claude Desktop 已接入蜂桥，Codex 仍使用其他服务。WorkBuddy 尚未安装，可直接点击「下载安装 WorkBuddy」。

![Windows 连接中心，右上角显示「发现新版本」，下方为三款工具的安装及配置入口](docs/screenshots/windows-connection-center.png)

**macOS** · 当前选择企业 A。Codex 使用企业 A 的工作 Key，Claude Desktop 保留默认配置。WorkBuddy 卡片显示已配置的蜂桥模型数量。

![macOS 连接中心，显示三款工具的配置和企业工作钱包](docs/screenshots/connection-center.png)

### 账户用量

个人空间按北京时间查看消费金额、请求数、Tokens 和缓存命中率。热力图可以查看近 30 天或近一年的每日用量。

**Windows** · 在热力图上切换 Token、请求或费用，选中日期后可用方向键逐日查看。

![Windows 账户用量，显示每日热力图、每小时消费趋势和模型明细](docs/screenshots/windows-account-usage.png)

**macOS** · 近 24 小时、今天和昨天的消费趋势按小时显示，近 7 天和近 30 天按日显示。

![账户用量概览和按日显示的用量热力图](docs/screenshots/account-usage.png)

企业空间的「工作用量」只统计本人在所选企业的工作账号。可按近 7、14 或 30 天查看消费、请求数、消费趋势和模型分布。

![macOS 企业 A 的工作用量与模型分布](docs/screenshots/work-usage.png)

### WorkBuddy 国内个人版

蜂桥为 WorkBuddy 添加自定义模型。你仍需注册或登录 WorkBuddy 账号。选择蜂桥模型后，该对话通过个人 API Key 调用模型，费用计入蜂桥个人钱包。

1. **安装并登录。** 在连接中心点击「下载安装 WorkBuddy」。Windows ARM64 用户请点击「前往 WorkBuddy 官网」下载安装。首次登录 WorkBuddy 后，保存工作并完全退出应用。
2. **选择模型。** 在 WorkBuddy 右侧选择「管理配置 → 接入蜂桥」，选择一把个人 API Key。首次打开或切换 Key 时，模型列表默认收起，所有可用模型及其工具调用默认勾选。蜂桥会跳过已有的同名手动配置。
3. **核对并应用。** 展开「模型列表」可以搜索或逐项调整。「全选」会一并勾选工具调用，请为不支持工具调用的模型取消该选项。支持直接写入时，「个人版」默认勾选。macOS 点击「应用到 WorkBuddy」。Windows 点击「查看配置预览」，核对变更后点击「确认接入」。
4. **在对话中选用。** 重新打开 WorkBuddy，在「新建任务」的模型选择器中，从「自定义模型」选择带蜂桥名称的模型。后续新任务可沿用该选择，已有会话和辅助任务不会自动切换。

**请妥善保管模型文件。** WorkBuddy 会将所选 Key 明文保存在 `~/.workbuddy/models.json`（Windows 为 `%USERPROFILE%\.workbuddy\models.json`）。请勿分享该文件。

| 默认收起并选中可用模型 | 展开后调整模型和工具调用 |
| --- | --- |
| ![macOS 上的 WorkBuddy 配置窗口，默认勾选个人版](docs/screenshots/workbuddy.png) | ![展开模型列表，可搜索模型并逐项设置工具调用](docs/screenshots/workbuddy-expanded.png) |

连接中心在未接入时显示「官方默认」。应用配置后显示「已配置 N 个蜂桥模型」，只统计由蜂桥管理并核对通过的模型。

- **更换 Key 或模型**　选择「管理配置 → 更换 API Key 或模型」。所有勾选项共用所选 Key。应用前请核对将要移除的模型，包括取消勾选或新 Key 无权使用的模型。
- **恢复配置**　选择「恢复配置」并确认。蜂桥只移除自己写入且仍能核对的模型。自行添加的模型请在 WorkBuddy 内删除。
- **手动配置**　若无法确认版本或目录，在「管理配置」中打开「查看配置步骤」（Windows 为「查看 WorkBuddy 配置步骤」），按 [WorkBuddy 模型配置说明](https://www.workbuddy.cn/docs/workbuddy/From-Beginner-to-Expert-Guide/Function-Description/Model) 添加自定义模型，接口填写 `https://api.beeaicloud.com/v1/chat/completions`。

### Claude Desktop Gateway

**Windows** 上先从系统托盘退出 Claude，再接入或恢复配置。蜂桥可直接配置 Claude Desktop 19.9903.1.0 的 x64 MSIX 版。其他版本或无法确认配置目录时，请按向导在 Claude 中导入 JSON、填写 Key 并应用配置。导出的 JSON 不含 Key。[Windows 配置说明](apps/windows/README.md#连接账户和工具)

**macOS** 上选择模型 API Key 后，可以使用蜂桥 Gateway 的自动模型发现。也可以在恢复对话框切回接入前的 Profile。完全退出并重新打开 Claude Desktop 后加载所选配置。

#### 接入蜂桥

![为 Claude Desktop 选择模型 API Key 并应用蜂桥配置](docs/screenshots/claude-desktop-connect.png)

#### 恢复原配置

![查看恢复目标并切回原 Claude Desktop Profile](docs/screenshots/claude-desktop-restore.png)

### macOS 菜单栏

菜单栏提供与连接中心相同的打开方式。在「设置…」里可以打开蜂桥控制台，也可以启用「开机自启动」，让蜂桥在登录 Mac 时驻留菜单栏。旧版曾接管 Claude Code CLI 时，设置里还会出现恢复原配置的入口。

<img src="docs/screenshots/menu-bar.png" alt="蜂桥菜单栏，显示钱包余额和三款桌面应用的快捷操作" width="320">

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
