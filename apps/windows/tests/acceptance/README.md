# Windows 预览版桌面验收

在 Windows 10 21H1 x64、Windows 11 x64 和 Windows 11 ARM64 设备上各跑一遍。记录系统内部版本、实际安装架构和运行账户类型。使用刚创建并已登录桌面的本地标准用户，准备同架构的 CI 制品（`Setup.exe`、`SHA256SUMS`、`build-info.json`）和 PowerShell 7。以下客户端安装与托盘步骤可在复制文件后离线进行，跳过账户连接、工具安装及控制台入口。

1. 在干净的 runner 或用户下运行 `release/smoke-preview.ps1 -ArtifactDirectory <制品目录>`，保留其退出码和这次生成的 `*-smoke.log`。脚本会卸载预览版。标准用户的安装日志应包含 `User privileges: None`。GitHub hosted Windows 默认使用管理员权限，因此需要另在标准用户下验证这项。
2. 在另一个干净的桌面用户下核对同份 Setup 的 SHA-256，再静默安装。从 `apps/windows` 目录运行以下命令，将路径换为已核对的 Setup。

   ```powershell
   $setup = 'C:\QA\BeeBridge-preview-0.1.14.36-x64-Setup.exe'
   $install = Start-Process -FilePath $setup -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-' -PassThru -Wait
   if ($install.ExitCode -ne 0) { throw "Setup exited with code $($install.ExitCode)" }
   ./tests/acceptance/probe-desktop.ps1 -ExerciseTray
   ```

3. 按 probe 提示，从托盘打开原窗口。在可用工作区小于 940 × 760 的远程桌面上，核对标题栏、关闭按钮和窗口底边均在工作区内，并滚动到 Claude Desktop 卡片检查操作入口。再从托盘选择「退出蜂桥」。保留 `PASS first launch`、`PASS close`、`PASS single instance`、`PASS tray` 四行。确认进程结束后，在测试用户下运行已安装的 `unins*.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART`，检查退出码为 `0` 且 App 和助手文件均已移除。

CI 在安装和哈希核验后、模拟运行互斥体之前调用 `./tests/acceptance/probe-desktop.ps1 -AllowNoDesktop`。系统登记了通知图标时验证关闭隐藏、同一实例唤回。若 Explorer 有任务栏但未登记该图标，自动模式要求关闭后原窗口与进程仍可用，记录 `PASS window fallback`。自动模式在窗口和实例检查后清理测试进程。`-ExerciseTray` 验证托盘命令和进程正常退出。无交互桌面时输出 `SKIP desktop`。

## Codex 和 Claude Desktop 安装

在已安装蜂桥的本地标准用户会话中，对 Codex 和 Claude Desktop 各执行以下步骤。使用本机架构、包含系统服务的官方 MSIX，覆盖 `0x80073D28` 的安装场景，并准备可用于批准安装的管理员凭据。

1. 在工具尚未安装时点「下载安装」，核对蜂桥确认框说明了安装包校验、当前用户安装和管理员批准。确认后，在 Windows 的管理员批准提示中取消。核对安装按钮恢复可用，本次下载的 MSIX 仍在「下载」文件夹。
2. 点「选择本地安装包」，选回同一份 MSIX，确认并批准。核对按钮自动变为「打开 Codex」或「打开 Claude」，并可启动。在发起安装的标准用户会话中，以普通权限运行 Windows PowerShell，执行 `Get-AppxPackage -Name OpenAI.Codex` 或 `Get-AppxPackage -Name Claude`，确认当前用户已注册对应的包。
3. 从该工具尚未安装的状态再次开始，走「下载安装」并批准，核对同样的包注册与按钮刷新。每次尝试各出现一次蜂桥确认和一次 Windows 管理员批准提示。取消后回到连接中心，下一次提示由用户手动发起。

## 连接中心与用量页原生截图

在已登录桌面的 Windows 会话中，从 `apps/windows` 目录使用 PowerShell 7 运行以下脚本。脚本按当前架构生成独立的 `UsageCapture=true` 构建，使用合成数据和真实 WinUI 控件。x64 构建可在 21H1 测试机上运行。Windows 工作流把 x64 截图随测试结果上传。

```powershell
./tests/acceptance/capture-usage.ps1 -OutputDirectory "$PWD/TestResults/Usage"
```

宿主在专用窗口渲染 `UsageDashboard` 与合成 `UsageReport`，以首个参数指定 PNG 目录，成功退出 `0`。用量页生成 12 张基准 PNG。以下尺寸同时是布局 DIP 和 PNG 像素数，出图期间保持截图窗口可见。页面可纵向滚动时另存 `-bottom.png`，用于检查下方图表及模型列表。

| 文件名前缀 | 验收内容 |
| --- | --- |
| `connection-center-` | 在同一主窗口切换 390、940、1060、1292 和 1920 DIP 宽度后恢复窄屏，检查工具按钮与账户双卡布局。另测深色小计、断开账户清空金额和未安装状态。 |
| `hourly-` | 浅色默认页，近 24 小时和近 30 天热图。覆盖 390×720、720×720、940×760、1292×873、1920×1080、2560×1440。小时桶跨闰日和上海午夜，首尾小时裁齐。 |
| `hourly-dark-` | 1292×873 深色默认页。 |
| `unknown-`、`zero-` | 1292×873 全未知和全零。比对摘要、日期格、趋势以及模型空态。 |
| `daily-partial-` | 1920×1080 近 30 天逐日趋势，包含缺失日期、已知零、消费尖峰、大数、缓存采样提示和长模型名。 |
| `annual-` | 390×720、1920×1080 近一年热图，主窗口保持近 24 小时。核对月份、跨年、闰日和最新一周。 |

`unknown-1292x873.png` 用于检查 Windows 10 21H1 放大后白卡变灰的回归。截图宿主先以 940×760 DIP 在同一用量页渲染全未知的近 30 天月历，再将视口调到 1292×873 DIP。布局生效后再次渲染同一份报告，等待布局及渲染帧稳定再保存。浅色模式下按实际布局位置和 PNG 尺寸换算坐标，检查用量摘要、热图和消费趋势卡片各一处顶部留白。像素必须不透明，且 RGB 各通道至少为 252。采样失败会以非零退出，`capture.log` 记录失败详情，已保存的 PNG 可用于检查。

在交互验收中另测悬停、点击锁定、键盘、读屏和高对比度。核对月历及年度的方向键和 Home / End、移开指针后恢复选中项，以及最后一个小时桶的极小金额 `<$0.000001`。分别在 Windows 100%、125%、150%、200% 缩放下检查真实窗口的换行与裁切。
