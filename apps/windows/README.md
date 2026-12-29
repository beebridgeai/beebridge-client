# 蜂桥 Windows 客户端

x64 安装包适用于 Windows 10 21H1（内部版本 19043）及以上版本，包括 Windows 11。ARM64 安装包适用于 Windows 11（内部版本 22000）及以上版本。连接中心和系统托盘可以按当前配置打开 Codex、Claude Desktop 和 WorkBuddy，也可以在「管理配置」中接入蜂桥或恢复接入前的设置。

从预览版 0.1.14.37 起，可在窗口右上角[检查更新](../../README.md#检查更新)。更早的版本请[下载对应架构的安装包](../../README.md#下载与安装)手动升级。已接入 Codex 的用户可查看 [Codex 接入配置](../../README.md#codex-接入配置)。

预览版 0.1.14.39 与 macOS build 39 的版本号对齐，Windows 功能与 0.1.14.38 相同。

## 安装桌面工具

在连接中心或托盘选择「下载安装 Codex」或「下载安装 Claude」。蜂桥按本机架构下载官方 MSIX 到「下载」文件夹。OpenAI 提供的 Codex 安装文件名为 `ChatGPT-x64.msix` 或 `ChatGPT-arm64.msix`。

网络受限时，在可联网的设备上下载对应架构的官方 MSIX，复制到 Windows 电脑，点击工具卡片的「选择本地安装包」。

点击「确认安装」后，蜂桥会核验 Windows 签名、应用身份、发布者和架构，再为当前 Windows 用户安装。从 0.1.13 起，如果安装系统服务需要管理员权限，蜂桥会为本次安装请求 Windows 管理员批准。取消后，可通过「选择本地安装包」选回已下载的 MSIX 重试。

在线或本地安装完成后，蜂桥会重新检测当前用户的桌面应用。从外部安装程序切回蜂桥时也会重新检测。识别后按钮变为「打开 Codex」或「打开 Claude」。

## 连接账户和工具

企业成员请先看[个人空间与企业空间](../../README.md#个人空间与企业空间)，了解如何授权、切换计费账户和恢复配置。以下步骤以个人空间为例。

1. 在连接中心选择连接账户。默认浏览器将打开蜂桥授权页，确认后返回客户端。余额和用量只属于当前授权的账户。点击左下角的账户头像可查看用量或断开账户。
2. 在 Codex 或 Claude 右侧选择「管理配置 → 接入蜂桥」。蜂桥会预选第一个可用的 API Key 并加载模型目录。可以改选其他 Key，再查看配置预览并确认。
3. Codex 默认沿用当前模型，也可选择兼容 Responses 的模型。确认接入后点「打开 Codex」。如果 Codex 在接入前已运行，先保存工作，再确认重启。若窗口关闭后仍留在系统托盘，请从托盘退出 Codex（可能显示为 ChatGPT），再重新打开。Windows 和 WSL 的配置独立。可为 Windows 版指定配置目录，原生 CLI 还支持项目和 Profile。
4. Windows 预览版可为 Claude Desktop 19.9903.1.0 x64 MSIX 直接配置第三方网关。先从托盘退出 Claude，选择「接入蜂桥」，核对预览中的配置目录并确认，再打开 Claude。恢复时同样先退出 Claude。其他版本或无法确定目录时，按向导导入 JSON，填写 Key 并应用、重启。导出的 JSON 不含 Key。遇到地区提示时，可在左上角菜单中查看第三方配置。[Claude 官方配置说明](https://claude.com/docs/third-party/claude-desktop/in-app-configuration)

### WorkBuddy

在 x64 设备上，蜂桥可以下载或选择本地的腾讯 WorkBuddy 5.13.2 x64 用户版 EXE，核对文件摘要和腾讯签名后打开安装向导。ARM64 设备会打开官网下载页。安装后请登录 WorkBuddy 并返回连接中心。

在「管理配置 → 接入蜂桥」中选择一个 Key。打开配置或切换 Key 时，「模型列表」默认收起，自动选中全部兼容的对话模型和工具调用，跳过已有的同名手动配置。展开后可搜索并逐项调整。「全选」会补齐工具调用，「清空」会清除两列勾选。再次应用时所有勾选项共用新 Key，预览列出的未选蜂桥模型将被移除。

5.13.2 个人版支持直接写入时，「个人版」默认勾选，确认后才会向 `%USERPROFILE%\.workbuddy\models.json` 写入模型和明文 Key。取消勾选、版本或目录不匹配时，请按向导手动添加。WorkBuddy 保留自己的账号。在「新建任务」中选用蜂桥模型，后续新任务可沿用该选择。恢复时只移除蜂桥写入的条目，手动添加的条目请在 WorkBuddy 中删除。

### 凭据与恢复

账户 PAT 和工具绑定凭据保存在当前 Windows 用户的凭据管理器中。断开账户会清理账户侧凭据。已接入的工具可继续使用，离线恢复从管理入口完成。Codex 恢复只撤销蜂桥管理的配置，保留接入后添加的项目、偏好等设置。受管字段发生冲突时，蜂桥保留恢复记录。[客户端协议](../../docs/client-contract.md)

## 账户用量

在「账户用量」中选择近 24 小时、今天、昨天、近 7 天或近 30 天。消费趋势随统计范围按小时或按天显示。热力图可单独选择近 30 天或近一年，切换 Token、请求或费用。日期和时间采用北京时间。

悬停预览详情，单击选中后可用方向键浏览，Home 和 End 跳到首尾。斜纹表示暂无计量数据，灰格表示已确认的零用量。页面会标明统计覆盖范围和上次同步时间。

## 构建与验收

使用 Windows 构建机和项目固定的 .NET SDK，在 `apps/windows` 目录恢复和运行测试。Windows 集成测试需要原生 Windows 会话。macOS 或 Linux 可以运行纯账户、协议和用量测试。

```powershell
dotnet restore BeeBridge.slnx --locked-mode
dotnet test tests/BeeBridge.Core.Tests/BeeBridge.Core.Tests.csproj --no-restore
dotnet test tests/BeeBridge.Tests/BeeBridge.Tests.csproj --no-restore
```

安装包按当前用户安装，GitHub 公开预览允许未签名，正式版要求可信签名。两个架构各自验证首次安装、升级、工具使用凭据和离线恢复。编译通过只代表源码通过构建。当前发布和指定设备验证状态请以对应的发行说明为准。[构建与发行](release/README.md) · [双架构桌面验收](tests/acceptance/README.md)
