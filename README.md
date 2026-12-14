# BeeBridge 客户端

蜂桥的桌面连接工具。macOS 提供原生客户端，Windows 客户端使用 WinUI 3，支持 Windows 10 21H1 起的 x64 设备和 Windows 11 ARM64 设备。在连接中心或菜单栏安装 Codex 和 Claude Desktop，用蜂桥或原有配置打开桌面应用，并查看余额和用量。

## 关于蜂桥 AI

蜂桥 AI（BeeBridge）为开发者和团队提供统一的模型 API，可以按需调用多家厂商的 AI 模型。蜂桥控制台提供 API Key 管理、调用日志和用量查询。[蜂桥 AI 官网](https://beeaicloud.com/)

## 获取

macOS 版支持 macOS 14 或更新版本。可在 GitHub Releases 下载已签名并经 Apple 公证的 Universal 2 安装包，适用于 Apple Silicon 和 Intel。[发行页面](https://github.com/beebridgeai/beebridge-client/releases)

## 授权登录

1. 在连接中心右上角菜单选择「连接蜂桥账户…」，点击「打开浏览器授权」。
2. 在系统浏览器登录蜂桥，核对账户资料、用量和 API Key 相关权限，然后确认授权。
3. 回到桌面端即可查看钱包余额和账户用量。给工具接入蜂桥时，选择该工具要用的模型 API Key，再确认应用配置。

桌面端使用 OAuth 2.0 与 PKCE 完成授权。账户访问令牌和已选用的模型 Key 以明文保存在 `~/.beebridge/credentials.json`。文件只允许当前用户读写，同一用户下有权访问这个目录的程序也能读取。旧版升级后，在连接中心确认一次迁移即可沿用已有登录和工具配置。授权失效后，可从账户菜单选择「重新连接蜂桥账户…」。[客户端账户协议](docs/client-contract.md)

## 界面预览

### 连接中心

本机缺少桌面应用时点「下载安装」。安装完成后，点「打开 Codex」或「打开 Claude」按当前配置启动。需要接入蜂桥或恢复原配置时，点同一行的「管理配置…」。首次接入 Codex，选好可用的 API Key 就能保存。想指定模型时展开「高级模型设置」。首页同时显示钱包余额与近 7 天消费。

![蜂桥连接中心，显示 Codex、Claude Desktop 的配置和账户概览](docs/screenshots/connection-center.png)

### 账户用量

按北京时间查看消费金额、请求数、Tokens 和缓存命中率，并在热力图里查看每日用量。

![账户用量概览和按日显示的用量热力图](docs/screenshots/account-usage.png)

### Claude Desktop Gateway

选择模型 API Key 后，可以使用蜂桥 Gateway 的自动模型发现。也可以在恢复对话框切回接入前的 Profile。完全退出并重新打开 Claude Desktop 后加载所选配置。

#### 接入蜂桥

![为 Claude Desktop 选择模型 API Key 并应用蜂桥配置](docs/screenshots/claude-desktop-connect.png)

#### 恢复原配置

![查看恢复目标并切回原 Claude Desktop Profile](docs/screenshots/claude-desktop-restore.png)

### 菜单栏

菜单栏提供与连接中心相同的打开方式。在「设置…」里可以打开蜂桥控制台，也可以启用「开机自启动」，让蜂桥在登录 Mac 时驻留菜单栏。旧版曾接管 Claude Code CLI 时，设置里还会出现恢复原配置的入口。

<img src="docs/screenshots/menu-bar.png" alt="蜂桥菜单栏，显示钱包余额和两款桌面应用的快捷操作" width="320">

## 从源码构建

在装有完整 Xcode 的 Mac 上克隆本仓库。开发基线为 Xcode 26.3。在仓库根目录运行完整 SwiftPM 回归并打开原生工程。

```sh
git clone https://github.com/beebridgeai/beebridge-client.git
cd beebridge-client
swift test --package-path apps/macos/BeeBridge --force-resolved-versions
open apps/macos/BeeBridge/BeeBridge.xcodeproj
```

在 Xcode 中选择 `BeeBridge` scheme 和 My Mac 后运行。Xcode 会把凭据助手嵌入应用。完整发行构建、两种签名模式和校验方法见发布手册。[macOS 使用说明](apps/macos/BeeBridge/README.md) · [发布手册](apps/macos/BeeBridge/release/README.md)

## 平台与贡献

| 平台 | 状态 |
| --- | --- |
| macOS | 已提供连接中心、菜单栏、账户与用量、工具配置和恢复的源码以及测试。 |
| Windows | Windows 10 21H1 或更高版本（x64），Windows 11（ARM64）。[Windows 开发说明](apps/windows/README.md) |
| iOS、Android | 路线图。确定移动端使用场景后分别建立 `apps/ios/`、`apps/android/`。 |

客户端变更通过本仓库的 pull request 合入。报告问题时可附系统和客户端版本、复现步骤与脱敏结果。账户授权、数据口径和平台差异在协议文档中维护。[客户端协议](docs/client-contract.md)

项目使用 Apache License 2.0。TOMLDecoder 与 LobeHub 图标各自保留 MIT 声明。产品名称和商标归各自权利人。[项目许可证](LICENSE) · [TOMLDecoder](apps/macos/BeeBridge/Sources/Desktop/UI/Assets/LICENSE.TOMLDecoder) · [LobeHub 图标](apps/macos/BeeBridge/Sources/Desktop/UI/Assets/LICENSE.lobe-icons)
