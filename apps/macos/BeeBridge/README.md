# 蜂桥桌面端 · macOS

双击应用打开连接中心。菜单栏可以查看余额、安装桌面应用或按当前配置打开 Codex、Claude Desktop 和 WorkBuddy。关闭主窗口后仍可使用菜单栏。支持 macOS 14 或更新版本。

从 build 37 起，可在窗口右上角[检查更新](../../../README.md#检查更新)。更早的版本请[下载通用版 DMG](../../../README.md#下载与安装) 手动升级。已接入 Codex 的用户可查看 [Codex 接入配置](../../../README.md#codex-接入配置)。

build 39 修复了更新弹窗阻止旧版退出的问题。从 build 37 或 38 升级时，如果新版已打开但旧窗口仍在，请在旧窗口点击「稍后再说」，再按 ⌘Q 退出旧版。

本机未安装桌面 App 时点「下载安装」。仅安装命令行工具也会显示桌面版安装入口。下载过程中会显示已下载大小。总大小已知时，还会显示进度条和百分比。返回列表后下载会继续，点击「安装进度…」可以查看或取消下载。完成安装后，点对应工具的「打开」按钮即可按当前配置启动。需要接入或恢复时，从「管理配置…」选择对应操作。原先使用第三方服务的配置会恢复为该服务。Codex 的「在终端中打开」继续使用已选择的配置目录、项目和 Profile。[Claude 桌面版下载](https://claude.com/download)

首次接入 Codex，选择有效的 API Key，完成核验后即可保存。「高级模型设置」默认使用「沿用 Codex 设置」，也可从当前 Key 支持的 Responses 模型中选择。点「API Key…」可以重新选择。原有显式选择会在展开后显示。

「设置…」中可以进入蜂桥控制台，或开启「开机自启动」。macOS 用户登录时，蜂桥驻留菜单栏。系统要求批准时，在登录项中允许蜂桥。如果旧版蜂桥曾接管 Claude Code CLI，这里还可以恢复接入前的配置。恢复时核对目标和差异，即使已卸载 CLI 也可操作。

Claude 桌面应用的「桌面 Gateway」使用独立的本机 Profile。选择模型 API Key 后，默认由 Claude Desktop 在启动时请求网关的 `/v1/models`，填充该 Key 可用且能识别的 Claude 模型。需要固定模型或使用路由别名时，可显式指定。应用会保存并选中 BeeBridge Profile，记住前一个 Profile 供恢复。以前通过蜂桥固定到单一模型的用户，可以选择自动发现并重新应用。Claude 完全退出并重新打开后加载已保存的 Gateway。首次使用时，确认「应用到 Claude Desktop」会创建本机 Profile。如果 Claude 重启后仍进入 Claude.ai，请在 Developer → Configure Third-Party Inference… 右上角选择 BeeBridge，再点 Apply Changes → Relaunch now。若没有 Developer 菜单，先打开 Help → Troubleshooting → Enable Developer Mode。[本地配置与生效时机](https://claude.com/docs/third-party/claude-desktop/configuration-format) · [官方导入流程](https://claude.com/docs/third-party/claude-desktop/in-app-configuration)

WorkBuddy 国内版按 Mac 芯片类型下载腾讯发布的 5.13.2 磁盘映像，校验通过后按提示完成安装。5.11.3 和 5.13.2 个人版可在确认路径后向 `~/.workbuddy/models.json` 批量添加蜂桥模型。选择 Key 后可搜索、多选或全选可用的对话模型。「全选」会同时勾选工具调用，并跳过与手动配置同名的模型。可逐项取消工具调用，再点「全选」可补齐。「清空」会清除两列勾选。该文件明文保存模型 Key，请勿分享。需要更换时使用「管理配置 → 更换 API Key 或模型」。所有勾选的模型共用同一 Key，未勾选的蜂桥模型会在确认后移除。build 25 能读取 build 24 的单模型记录。批量接入后，请在新版中管理和恢复配置。WorkBuddy 保留自己的账号。在 WorkBuddy 的对话中选择新模型，列表未刷新时完全退出后重开。其他版本、自定义目录和不兼容的文件请查看手动配置步骤。

现有 Codex 配置已经指向蜂桥，但本机没有接入前记录时，从「管理配置…」选择恢复操作会进入「切回 Codex 官方默认」预览。之后可从「管理配置…」切回已保存的蜂桥路由。官方服务可能要求登录自己的 ChatGPT 账户。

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
