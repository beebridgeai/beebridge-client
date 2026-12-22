# AGENTS.md

本文件为在此仓库工作的编码 Agent（Codex、Claude Code 等）提供项目说明。`CLAUDE.md` 通过导入引用本文件，更新项目说明时只改这里。

## 项目概况

蜂桥（BeeBridge）桌面客户端在 macOS 使用窗口与菜单栏，在 Windows 使用 WinUI 3 窗口与系统托盘。它把 Codex、Claude Desktop 和 WorkBuddy 接入蜂桥模型网关（`https://api.beeaicloud.com`），显示账户余额和用量，也能把工具恢复到原来的配置。

- `apps/macos/BeeBridge/` 使用 SwiftUI（macOS 14+）。`apps/windows/` 使用 C# / .NET 10 / WinUI 3，面向 Windows 10 21H1 及以上的 x64 设备和 Windows 11 ARM64 设备。Windows 工程、测试与安装器的入口见 `apps/windows/README.md`。
- 账户授权、接口和用量口径维护在 `docs/client-contract.md`。改 OAuth、接口调用或用量显示之前先读这份文档。
- 面向用户的文案、错误信息和 README 都用简体中文。工程的 developmentRegion 是 zh-Hans，文案直接写在代码里，没有 strings 文件。代码注释和 `release/README.md` 用英文。macOS 界面固定使用浅色模式（`.preferredColorScheme(.light)`）。

## 常用命令

以下命令都在仓库根目录运行。开发基线是 Xcode 26.3 / Swift 6.2.4。

```sh
# 完整 SwiftPM 回归（约 300 个 XCTest 用例）
swift test --package-path apps/macos/BeeBridge --force-resolved-versions

# 单个测试类 / 单个测试方法（--filter 按正则匹配 "DesktopTests.<类>/<方法>"）
swift test --package-path apps/macos/BeeBridge --filter ToolRouteTests
swift test --package-path apps/macos/BeeBridge --filter 'ToolRouteTests/testCodexSwitchAndOfflineRestorePreserveOfficialBytesAndAuth'

# Xcode Release 双架构构建（共享 scheme BeeBridge，也包含 BeeBridgeTests 测试目标）
xcodebuild -project apps/macos/BeeBridge/BeeBridge.xcodeproj -scheme BeeBridge -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build/macos-xcode 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO build
```

- macOS 未配置 SwiftLint 或 swift-format，主要回归使用 `swift test`。Windows CI 独立运行。
- `AccountOAuthTests` 会在 `127.0.0.1` 的随机端口监听 OAuth 回调。沙箱禁止本地端口时，这些用例会失败，需要换到允许回环端口的环境再跑。

发布脚本在 `apps/macos/BeeBridge/release/`，完整流程见同目录的 `README.md`：

```sh
apps/macos/BeeBridge/release/preflight.sh               # 打印工具链和签名环境
apps/macos/BeeBridge/release/build.sh local 0.1.0 1     # ad-hoc 签名的本地验证包，输出到 build/macos-desktop/local/
apps/macos/BeeBridge/release/build.sh release 0.1.0 1   # Developer ID 签名并公证，需要 BEEBRIDGE_* 环境变量
apps/macos/BeeBridge/release/verify.sh local 0.1.0 1 <APP_OR_DMG>   # 模式可为 local、release 或 release-online
apps/macos/BeeBridge/release/test.sh                    # 发布脚本自身的回归，需要能挂载磁盘映像
```

如果某个版本号加构建号的输出目录已经存在，脚本会拒绝运行。新的候选包要换一个新的构建号。

## 两套构建系统

同一份源码有两种构建方式，改动需要两边都能通过。

- `apps/macos/BeeBridge/Package.swift`（SwiftPM）供 `swift test` 使用。其中有可执行目标 `BeeBridgeDesktop`（`Sources/Desktop`）和 `BeeBridgeCredential`（`Sources/Credential`）、库 `CredentialVault`（`Sources/CredentialVault`），以及测试目标 `DesktopTests`。
- `BeeBridge.xcodeproj` 用来出包。工程使用文件系统同步分组：在 `Sources/*` 和 `Tests/DesktopTests` 下新增的文件会自动加入对应 target，不用编辑 pbxproj。在 Xcode 里，`CredentialVault` 不是独立模块，它的源码直接编译进 App 和助手两个 target。"Embed credential helper" 构建阶段把助手复制到 `Contents/Helpers/`。
- 所以在 `Sources/Desktop`、`Sources/Credential` 或测试里用到 CredentialVault 的类型时，要照现有文件这样导入：
  ```swift
  #if SWIFT_PACKAGE
  import CredentialVault
  #endif
  ```
  App 要用到的 CredentialVault API 必须声明为 `public`，因为在 SwiftPM 下它们要跨模块访问。
- 语言模式是 Swift 5（`swift-tools-version: 5.10`，Xcode 中 `SWIFT_VERSION = 5.0`），部署目标 macOS 14.0。唯一的依赖 TOMLDecoder 按 revision 固定。`apps/macos/BeeBridge/Package.resolved` 和 `BeeBridge.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` 两个文件要保持一致。

## 架构

以下路径都相对于 `apps/macos/BeeBridge/`。

### 入口与进程

- `Sources/Desktop/Core/DesktopApp.swift` 是 `@main` 入口。`Window`（连接中心）、`Settings`（登录项、控制台、Gateway 和旧 CLI 恢复）和 `MenuBarExtra` 共用同一个 `DesktopStore`。关闭最后一个窗口时应用不退出。
- `Sources/Credential/main.swift` 是 `BeeBridgeCredential` 助手。Codex 用 `credential --id <小写 UUID>` 调用它，stdout 必须是管道。助手从凭据文件里读出对应的 Codex Key，只写到 stdout。用户机器上已经写好的 Codex 配置依赖这套参数和输出约定，不要改动它。

### 状态中心

`Sources/Desktop/Core/DesktopStore.swift`（`@MainActor ObservableObject`）持有全部界面状态，并编排各个服务：`DesktopAccountService`、`DesktopRouteService`、`DesktopInstaller`、`DesktopUsageService`、`ClaudeDesktopGatewayLibrary` 和 `CredentialMigration`。这些服务大多是 `actor`。异步结果先用 generation 或 request UUID 判断是否已经过期，再写回界面。新增异步流程要沿用这个做法。

每个服务都有两个初始化器。便利初始化器连接真实环境，包括 `NSHomeDirectory()`、Application Support 和网络。可注入的初始化器接收 home 和 storage 目录、HTTP transport、`checkpoint` 回调等参数。测试只使用后一种。新增服务也要按这个模式写。

### 工具配置路由（`Sources/Desktop/Tools/`）

这是最复杂、测试最多的部分（见 `ToolRouteTests`）。`DesktopRouteService` 用事务的方式改写两个文件：

- Codex 的 `$CODEX_HOME/config.toml`（默认在 `~/.codex/`），可以选择配置目录、项目目录和 profile。
- 旧版管理过的 Claude Code CLI 可在设置里恢复 `$CLAUDE_CONFIG_DIR/settings.json`（默认在 `~/.claude/`）。

关键约定：

- `RoutePolicy` 规定每个工具里哪些字段归蜂桥管理（`ownedPaths`、`restorePaths`），以及要写入什么值。
  - Codex：写入 `model_providers.beebridge`。其中 `auth.command` 指向已安装的助手副本，参数是 `credential --id <绑定 UUID>`。模型 Key 不写进 `config.toml`。
  - Claude：写入 `env.ANTHROPIC_BASE_URL`、`env.ANTHROPIC_AUTH_TOKEN` 和各个模型变量，并删除 `ANTHROPIC_API_KEY` 以及 Bedrock、Vertex、Foundry 的开关。
- 只改受管字段，其余字节保持原样。`RouteDocument` 解析 JSON 和 TOML 时保留数字的原始写法，Codex 的 TOML 用 `editCodexRoute` 原地编辑。
- 以下情况拒绝写入：存在受管配置文件（`requirements.toml`、`managed_config.toml`、`managed-settings.json`、`managed-settings.d`），或者启动环境里有覆盖路由的变量。
- `RouteJournal` 把加密的事务备份和指针存在 `BeeBridge/Routes/<scope>/` 下，加密密钥是凭据文件里的 `journalKey`。
- `commit` 按 `RouteCheckpoint` 依次执行：`backup → prepared → credential → staged → replaced → verified`。替换文件后会回读校验。失败时根据文件是否已经发布来决定是否回滚指针。
- 测试通过注入 `checkpoint`，在某个阶段抛错来模拟中断。调整事务顺序时要补上对应的用例。
- `RouteRestoration` 生成恢复预览，列出字段差异和冲突。恢复目标可以是接入前的基线、更早的记录，或者用户选的备份文件。用户确认时会再检查一次：预览之后配置没有变过。
- `CredentialHelper` 先校验 App 包内 `Contents/Helpers/BeeBridgeCredential` 的代码签名，再把它复制到 `~/Library/Application Support/BeeBridge/Credentials/`。Codex 配置引用的是这份副本。

### Claude Desktop Gateway

它和 CLI 路由是两套独立的逻辑。

- `ClaudeDesktopGatewayLibrary` 在 `~/Library/Application Support/Claude-3p/configLibrary/`（含 `_meta.json`）写入并选中 BeeBridge Profile，同时记住原来的 Profile，供恢复使用。它自己的状态存在 `BeeBridge/Desktop/ClaudeDesktopGateway/`。
- `ClaudeDesktopManagedPreferences` 检查 `/Library/Managed Preferences` 中有没有强制连接方式的键。有的话就拒绝接入。
- 默认由 Claude Desktop 启动时请求网关的 `/v1/models` 自动发现模型，也可以显式固定一个模型。
- Claude Desktop 完全退出并重新打开后，新配置才会生效。

### WorkBuddy 桌面版

- `WorkBuddyModelLibrary` 单独维护个人版 `~/.workbuddy/models.json` 中的一组自定义模型记录，使用 `RouteDirectory` 做文件核对和替换。加密恢复记录位于 `BeeBridge/Desktop/WorkBuddy/`。Windows 的 `WorkBuddyService` 使用平台的 `RouteTransaction`。
- 仅在版本、路径和文件结构均符合条件且用户确认后写入。模型文件包含明文 Key。「全选」同时勾选模型和工具调用，跳过手动添加的同名条目。写入和恢复前核对每一条受管记录，冲突时整批停止。build 25 兼容旧版单模型记录。状态显示「官方默认」或已核对的蜂桥模型数量，当前会话的模型由 WorkBuddy 用户选择。

### 账户（`Sources/Desktop/Account/`）

- `AccountOAuth` 和 `AccountOAuthLoopback` 负责授权：打开系统浏览器，用 S256 PKCE，回调到随机端口的 IPv4 回环地址 `/beebridge/callback`。客户端 ID 是 `beebridge-macos`，scope 为 `profile:read usage:read api_key:read api_key:reveal`。授权结果是 PAT（`native_pat` 模式）。PAT 过期或被撤销后，由用户重新连接。
- `AccountAPI` 读取账户资料、额度和 Key 列表，按 ID 获取 Key 明文，并请求 `/v1/models`。只有在用户选定某个 Key 后，才读取它的明文。
- `CredentialMigration` 和 `LegacyCredentialStore` 负责把旧版钥匙串里的凭据一次性迁移到文件。迁移需要用户在界面上确认，完成后写入标记 `file-credentials-v1`。只有迁移流程可以使用 `LegacyCredentialStore`。迁移完成后，正常运行时不能再访问钥匙串，这样用户不会看到系统弹窗。

### 用量（`Sources/Desktop/Usage/`）

调用链是 `DesktopUsageService` → `UsageAPI` → `UsageReport`。`DesktopUsageService` 是一个 actor，负责磁盘缓存和合并重复请求。`UsageAPI` 优先请求 `GET /desktop/v1/usage` 的精确窗口；服务端较旧时，回退到 `/api/log/self/stat` 等兼容接口。

用量口径的要点如下，详见协议文档：

- 日界和小时按 `Asia/Shanghai` 计算。近 24 小时是滚动窗口。`view=interval` 只用于不超过 86,400 秒的窗口。时间戳是包含首尾的 Unix 秒。
- 数据覆盖不完整时要如实标注。只有可靠的逐日数据时，显示「已记录小计」。可以确认为零的显示 `$0.00`。没有计量数据的显示 `—`，不要把未知当成 0。
- 缓存只在账户、授权和窗口都兼容时显示，并标注「上次同步」。
- 返回数据的账户 ID 必须和当前账户一致，不一致时报 `accountMismatch` 错误。

### 安装与启动（`Sources/Desktop/Install/`）

`DesktopInstaller` 分别检测 Codex 桌面 App、Codex CLI、`Claude.app` 和 `WorkBuddy.app`。连接中心和菜单栏的安装与打开主操作使用桌面 App 检测结果。显式的终端入口使用 CLI 检测结果及所选配置目录、项目和 Profile。用户选择打开后才请求系统执行评估。

## 本机数据位置

| 位置 | 内容 |
| --- | --- |
| `~/.beebridge/credentials.json` | 明文 JSON（`version: 1`），保存账户 PAT、模型 Key、工具绑定、事务备份密钥和 Codex Key。目录权限 `0700`，文件权限 `0600`。所有写入都经过 `FileCredentialVault.update`：加锁、写暂存文件、原子替换，再回读核对。遇到符号链接、归属或权限异常、损坏的 JSON 时直接报错，保留原文件，错误信息中不含密钥。 |
| `~/Library/Application Support/BeeBridge/` | `Desktop/state.json`（`LocalRecords`：按账户记录的工具绑定、配置目录选择和切换记录）、`Desktop/account.json`（账户摘要）、`Routes/`（路由事务和加密备份）、`Credentials/`（助手副本）、`Desktop/ClaudeDesktopGateway/`（Gateway 状态）。 |
| `~/Library/Caches/com.beeaicloud.BeeBridge/Usage-v1/` | 用量缓存。 |

## 约束

- 读写工具配置和凭据文件时，一律通过 `RouteDirectory`（`Sources/CredentialVault/RouteFiles.swift`）。它负责清理路径，检查归属、权限和符号链接，加文件锁，在同一目录写暂存文件，并在核对预期版本后原子替换。不要绕过它直接写这些文件。
- 签名标识 `com.beeaicloud.BeeBridge`、`com.beeaicloud.BeeBridge.Credential` 和 Team ID 在不同版本之间不能变。升级时，系统按指定的签名要求替换已安装的助手副本；读取旧版钥匙串条目也依赖这些标识。
- 测试使用 XCTest 和 `@testable import BeeBridgeDesktop`。测试在 `/private/tmp` 下创建临时 home，使用 `sk-synthetic-fixture-*` 这类合成 Key 和注入的 HTTP transport，不访问真实网络、钥匙串或用户配置。
- `docs/plans/` 和 `docs/design/` 已被 git 忽略，用来放本地的计划文档和设计稿。
