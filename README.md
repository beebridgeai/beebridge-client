# BeeBridge 客户端

蜂桥的 macOS 原生连接工具。在连接中心或系统菜单栏选择模型 Key，为 Codex、Claude Code CLI 和 Claude Desktop Gateway 分别接入蜂桥，查看余额和用量，或恢复原来的工具配置。模型目录根据所选 Key 读取。

## 获取

macOS 14 或更新版本可从源码构建。正式签名与公证的 Universal 2 安装包完成验收后将发布到 GitHub Releases，支持 Apple Silicon 和 Intel。[发行页面](https://github.com/beebridgeai/beebridge-client/releases)

## 从源码构建

在装有完整 Xcode 的 Mac 上克隆本仓库。开发基线为 Xcode 26.3。在仓库根目录运行完整 SwiftPM 回归并打开原生工程。

```sh
git clone https://github.com/beebridgeai/beebridge-client.git
cd beebridge-client
BEEBRIDGE_TEST_TEMP_KEYCHAIN=1 swift test --package-path apps/macos/BeeBridge --force-resolved-versions
open apps/macos/BeeBridge/BeeBridge.xcodeproj
```

在 Xcode 中选择 `BeeBridge` scheme 和 My Mac 后运行。Xcode 会把凭据助手嵌入应用。完整发行构建、两种签名模式和校验方法见发布手册。[macOS 使用说明](apps/macos/BeeBridge/README.md) · [发布手册](apps/macos/BeeBridge/release/README.md)

## 平台与贡献

| 平台 | 状态 |
| --- | --- |
| macOS | 已提供连接中心、菜单栏、账户与用量、工具配置和恢复的源码以及测试。 |
| Windows | 预留 `apps/windows/`，已记录首批适配范围。[Windows 开发说明](apps/windows/README.md) |
| iOS、Android | 路线图。确定移动端使用场景后分别建立 `apps/ios/`、`apps/android/`。 |

客户端变更通过本仓库的 pull request 合入。报告问题时可附系统和客户端版本、复现步骤与脱敏结果。账户授权、数据口径和平台差异在协议文档中维护。[客户端协议](docs/client-contract.md)

项目使用 Apache License 2.0。TOMLDecoder 与 LobeHub 图标各自保留 MIT 声明。产品名称和商标归各自权利人。[项目许可证](LICENSE) · [TOMLDecoder](apps/macos/BeeBridge/Sources/Desktop/UI/Assets/LICENSE.TOMLDecoder) · [LobeHub 图标](apps/macos/BeeBridge/Sources/Desktop/UI/Assets/LICENSE.lobe-icons)
