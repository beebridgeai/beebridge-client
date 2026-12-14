# Windows 预览版桌面验收

在 Windows 10 21H1 x64、Windows 11 x64 和 Windows 11 ARM64 设备上各跑一遍。记录系统内部版本、实际安装架构和运行账户类型。使用刚创建并已登录桌面的本地标准用户，准备同架构的 CI 制品（`Setup.exe`、`SHA256SUMS`、`build-info.json`）和 PowerShell 7。设备可在复制文件后离线。全程跳过账户连接、工具安装及控制台入口。

1. 在干净的 runner 或用户下运行 `release/smoke-preview.ps1 -ArtifactDirectory <制品目录>`，保留其退出码和这次生成的 `*-smoke.log`。脚本会卸载预览版。标准用户的安装日志应包含 `User privileges: None`。GitHub hosted Windows 默认使用管理员权限，因此需要另在标准用户下验证这项。
2. 在另一个干净的桌面用户下核对同份 Setup 的 SHA-256，再静默安装。从 `apps/windows` 目录运行以下命令，将路径换为已核对的 Setup。

   ```powershell
   $setup = 'C:\QA\BeeBridge-preview-0.1.4-x64-Setup.exe'
   $install = Start-Process -FilePath $setup -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-' -PassThru -Wait
   if ($install.ExitCode -ne 0) { throw "Setup exited with code $($install.ExitCode)" }
   ./tests/acceptance/probe-desktop.ps1 -ExerciseTray
   ```

3. 按 probe 提示，从托盘打开原窗口。在可用工作区小于 940 × 760 的远程桌面上，核对标题栏、关闭按钮和窗口底边均在工作区内，并滚动到 Claude Desktop 卡片检查操作入口。再从托盘选择「退出蜂桥」。保留 `PASS first launch`、`PASS close`、`PASS single instance`、`PASS tray` 四行。确认进程结束后，在测试用户下运行已安装的 `unins*.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART`，检查退出码为 `0` 且 App 和助手文件均已移除。

CI 在安装和哈希核验后、模拟运行互斥体之前调用 `./tests/acceptance/probe-desktop.ps1 -AllowNoDesktop`。系统登记了通知图标时验证关闭隐藏、同一实例唤回。若 Explorer 有任务栏但未登记该图标，自动模式要求关闭后原窗口与进程仍可用，记录 `PASS window fallback`。自动模式在窗口和实例检查后清理测试进程。`-ExerciseTray` 验证托盘命令和进程正常退出。无交互桌面时输出 `SKIP desktop`。
