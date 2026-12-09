# 蜂桥桌面端 · macOS

双击应用打开连接中心。菜单栏可打开 Codex 和 Claude，切换 Codex 与 Claude Code CLI 的服务来源，并查看余额。关闭主窗口后仍可使用菜单栏，选择「退出蜂桥」结束应用。窗口右上角提供刷新（⌘R）和账号操作菜单，内容使用设计稿中的浅色。最低 macOS 14。

连接中心和菜单栏都能打开已安装的工具。点 Codex 行的「打开」会启动或激活桌面 App。仅安装 CLI，或选择了专用配置目录或 Profile 时，会在终端启动 Codex CLI。选择项目目录后，支持打开文件夹的 Codex App 会直接打开该项目。点 Claude 行的「打开」会启动或激活 Anthropic 的桌面应用 `Claude.app`。如果这台 Mac 只装了 `claude` 命令，蜂桥会显示桌面版的安装入口。行内「Claude Code CLI」的配置位置、服务来源和 API Key 作用于命令行工具。需要使用已选配置和项目时，点 CLI 下的「在终端中打开」。Claude 桌面聊天的网关使用桌面应用自己的 Profile。[Claude 桌面版下载](https://claude.com/download) · [桌面网关设置](https://claude.com/docs/third-party/claude-desktop/in-app-configuration)

连接中心和菜单栏的服务开关显示本机配置的当前来源。Codex 与 Claude Code CLI 均可从「API Key…」进入密钥和模型选择，首次接入默认使用列表中的第一个可用 Key。点「在终端中打开」会按已选目录运行对应的 CLI。蜂桥在启动和打开菜单时静态检查 Codex，只有用户点「打开」后才请求系统评估并启动它。

要恢复 Claude Code CLI，在工具行点「恢复配置…」。先核对将恢复的来源和字段。若接入前的记录也指向蜂桥，可查看较早的记录，或点「选择备份文件…」选择自己保存的设置文件。确认后在新的 CLI 会话中使用恢复的配置。

Claude Code CLI 的「配置位置」会显示实际用户配置目录。默认是 `~/.claude/`，按当前 Mac 用户展开；指定 `CLAUDE_CONFIG_DIR` 或手动选择文件夹时显示相应路径。恢复自动后，CLI 继续按照当前环境选择目录。

Claude 桌面应用的「桌面 Gateway」使用独立的本机 Profile。选择模型 API Key 后，默认由 Claude Desktop 在启动时请求网关的 `/v1/models`，填充该 Key 可用且能识别的 Claude 模型。需要固定模型或使用路由别名时，可显式指定。应用会保存并选中 BeeBridge Profile，记住前一个 Profile 供恢复。以前通过蜂桥固定到单一模型的用户，可以选择自动发现并重新应用。Claude 完全退出并重新打开后加载已保存的 Gateway。首次使用时，确认「应用到 Claude Desktop」会创建本机 Profile。如果 Claude 重启后仍进入 Claude.ai，请在 Developer → Configure Third-Party Inference… 右上角选择 BeeBridge，再点 Apply Changes → Relaunch now。若没有 Developer 菜单，先打开 Help → Troubleshooting → Enable Developer Mode。[本地配置与生效时机](https://claude.com/docs/third-party/claude-desktop/configuration-format) · [官方导入流程](https://claude.com/docs/third-party/claude-desktop/in-app-configuration)

如果现有 Codex 配置已指向蜂桥，但这台 Mac 没有蜂桥的切换记录，点击来源开关可预览「切回 Codex 官方默认」。确认后可再次打开开关恢复刚保存的蜂桥路由。Codex 的项目配置和登录文件保留，官方服务可能要求登录自己的 ChatGPT 账户。

连接中心和菜单栏分别显示 Claude Desktop Gateway 与 Claude Code CLI 的来源开关。确认接入蜂桥或恢复原配置后，两处的对应开关随本机配置更新。取消会保留当前选择。

账户用量默认显示滚动的近 24 小时。近 24 小时、今天、昨天的消费趋势按北京时间的小时显示，近 7 天和近 30 天按日显示。用量窗口可见时每 60 秒刷新当前范围，首页概览单独统计近 7 天。热力图默认读取含今天的近 30 天，手动选择一年时加载年度记录。

## 构建和测试

用 Xcode 打开同目录的 `BeeBridge.xcodeproj`，选择共享 scheme `BeeBridge`。本次开发使用 Xcode 26.3 / Swift 6.2.4。Xcode 会把 Swift 凭据助手嵌入 `Contents/Helpers/`。从仓库根运行以下命令。

```sh
swift test --package-path apps/macos/BeeBridge
xcodebuild -project apps/macos/BeeBridge/BeeBridge.xcodeproj -scheme BeeBridge -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build/macos-xcode 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO build
```

原生界面、OAuth、配置事务、安装适配和用量聚合位于 `Sources/Desktop/`。应用与 Codex 助手在 `Sources/CredentialVault/` 共用本地凭据文件的读取实现。Codex 按绑定 ID 调用已安装的助手。发布验收须使用同一团队签名的升级包验证原配置能继续取 Key。

## 正式接入

在蜂桥运营端的 OAuth 应用登记中启用独立公开客户端。客户端 ID 为 `beebridge-macos`，显示名为「蜂桥桌面端」，模式为 `native_pat`。登记 `profile:read`、`usage:read`、`api_key:read`、`api_key:reveal` 四项。用户在系统浏览器里同意，通过随机本机端口的 `/beebridge/callback` 返回。App 在选定具体 Key 时读取模型凭据。PAT 到期或撤销后由用户重新连接。[账户协议](../../../docs/client-contract.md)

模型 API 和原生账户接口使用 `api.beeaicloud.com`。上线前核验同域 `GET /desktop/v1/usage` 的聚合转发，用两个测试账号核验权限、数据归属、历史覆盖和缓存命中率。支持精确时间窗口的服务端按消费事件时间聚合近 24 小时、今天和昨天的金额、请求、Tokens 和有配对计量的缓存命中率，返回小时和模型小计。遇到旧服务端或可识别的网关首页时，客户端仍可用现有本人接口显示可核实的指标，并标注部分覆盖。缺少可靠计量的日期显示未知。配置回读和真实客户端发起的模型请求分别验收。

账户摘要、工具状态和加密事务备份放在当前用户 Application Support 的 BeeBridge 目录。账户令牌、模型 Key、工具绑定和备份解密密钥保存在 `~/.beebridge/credentials.json`。目录权限为 `0700`，文件权限为 `0600`。文件内容可由当前用户读取，分享配置或诊断资料时请排除它。旧版用户在连接中心确认迁移，macOS 可能要求授权访问旧钥匙串条目。Claude Code 使用其用户设置中的认证字段。配置冲突时可核对受管字段，恢复第三方基线会返回原服务。

## 发包

本地验证包和 Developer ID 公证包分开生成。通过签名、公证、装订及 Gatekeeper 校验的正式制品由 GitHub Releases 托管，官网链接到对应版本。仅安装 Command Line Tools 的机器可接收完整应用，复核双架构和签名后生成供本机验收的磁盘映像。[发布手册](release/README.md) · [发行页面](https://github.com/beebridgeai/beebridge-client/releases)
