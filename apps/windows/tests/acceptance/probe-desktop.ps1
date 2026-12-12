[CmdletBinding()]
param(
    [switch] $ExerciseTray,
    [switch] $AllowNoDesktop
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'The preview desktop probe requires Windows and PowerShell 7.' }

if (-not ('BeeBridgeAcceptance.Desktop' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace BeeBridgeAcceptance
{
    public static class Desktop
    {
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr FindWindow(string className, string windowName);
        public static bool HasTaskbar() => FindWindow("Shell_TrayWnd", null) != IntPtr.Zero;
        [StructLayout(LayoutKind.Sequential)]
        private struct Identifier { public uint Size; public IntPtr Owner; public uint Id; public Guid Guid; }
        [StructLayout(LayoutKind.Sequential)]
        private struct Rect { public int Left, Top, Right, Bottom; }
        [DllImport("shell32.dll", ExactSpelling = true)]
        private static extern int Shell_NotifyIconGetRect(ref Identifier icon, out Rect rectangle);
        public static bool HasBeeBridgeIcon(IntPtr window)
        {
            var icon = new Identifier { Size = (uint)Marshal.SizeOf<Identifier>(), Owner = window, Id = 1 };
            return Shell_NotifyIconGetRect(ref icon, out _) >= 0;
        }
        [DllImport("user32.dll", ExactSpelling = true)]
        public static extern bool IsWindow(IntPtr window);
        [DllImport("user32.dll", ExactSpelling = true)]
        public static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll", EntryPoint = "SendMessageTimeoutW", ExactSpelling = true)]
        public static extern IntPtr SendMessageTimeout(IntPtr window, uint message, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);
    }
}
'@
}

$session = [Diagnostics.Process]::GetCurrentProcess().SessionId
if ($session -eq 0 -or -not [Environment]::UserInteractive -or
    -not [BeeBridgeAcceptance.Desktop]::HasTaskbar()) {
    if ($AllowNoDesktop -and -not $ExerciseTray) {
        Write-Host 'SKIP desktop: this session has no interactive Explorer taskbar.'
        return
    }
    throw 'Run the probe in a Windows desktop session with an Explorer taskbar.'
}

$localData = [Environment]::GetFolderPath('LocalApplicationData')
$roaming = [Environment]::GetFolderPath('ApplicationData')
$profileDir = [Environment]::GetFolderPath('UserProfile')
$existingData = @(
    (Join-Path $localData 'BeeBridge/Windows')
    (Join-Path $localData 'Programs/BeeBridge')
    (Join-Path $profileDir '.codex')
    (Join-Path $localData 'Claude-3p')
    (Join-Path $roaming 'Claude-3p')
    (Join-Path $localData 'Packages/Claude_pzs8sxrjxfjjc')
)
if ($env:CODEX_HOME) { $existingData += $env:CODEX_HOME }
if ($existingData | Where-Object { Test-Path -LiteralPath $_ }) {
    throw 'Use a fresh disposable user with no BeeBridge or vendor configuration.'
}
$installed = Join-Path $localData 'Programs/BeeBridge-Preview'
$app = Join-Path $installed 'BeeBridge.exe'
if (-not (Test-Path -LiteralPath $app -PathType Leaf)) { throw 'Install the CI preview Setup first.' }
if (Get-Process -Name BeeBridge -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session) {
    throw 'The session already has a BeeBridge process.'
}

function Wait-PreviewWindow([bool] $Visible, [int] $Seconds, [IntPtr] $Window = [IntPtr]::Zero) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $primary.Refresh()
        if ($primary.HasExited) { throw "BeeBridge exited while waiting for its window (exit $($primary.ExitCode))." }
        $current = if ($Window -eq [IntPtr]::Zero) { $primary.MainWindowHandle } else { $Window }
        if ($current -ne [IntPtr]::Zero -and [BeeBridgeAcceptance.Desktop]::IsWindow($current) -and
            [BeeBridgeAcceptance.Desktop]::IsWindowVisible($current) -eq $Visible) { return $current }
        Start-Sleep -Milliseconds 200
    } while ($timer.Elapsed.TotalSeconds -lt $Seconds)
    throw "Timed out waiting for the BeeBridge window (visible=$Visible)."
}

function Close-PreviewWindow([IntPtr] $Window, [bool] $RequireTray) {
    # WM_CLOSE follows the same window path as the title bar close button.
    $result = [IntPtr]::Zero
    if ([BeeBridgeAcceptance.Desktop]::SendMessageTimeout($Window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero, 2, 5000, [ref] $result) -eq [IntPtr]::Zero) {
        throw 'Could not send WM_CLOSE to the preview window.'
    }
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    while ($deadline.Elapsed.TotalSeconds -lt 15) {
        $primary.Refresh()
        if ($primary.HasExited -or -not [BeeBridgeAcceptance.Desktop]::IsWindow($Window)) {
            throw 'Closing the main window destroyed the primary process or its window.'
        }
        if (-not [BeeBridgeAcceptance.Desktop]::IsWindowVisible($Window)) { return $true }
        Start-Sleep -Milliseconds 200
    }
    if ([BeeBridgeAcceptance.Desktop]::HasBeeBridgeIcon($Window)) {
        # The Shell can register the icon during recovery, after the original close request returned.
        if ([BeeBridgeAcceptance.Desktop]::SendMessageTimeout($Window, 0x10, [IntPtr]::Zero, [IntPtr]::Zero, 2, 5000, [ref] $result) -eq [IntPtr]::Zero) {
            throw 'The preview did not process the close request after the Shell registered its icon.'
        }
        $null = Wait-PreviewWindow -Visible $false -Seconds 5 -Window $Window
        return $true
    }
    if ($RequireTray) { throw 'The interactive tray test requires a registered notification icon.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $element = [Windows.Automation.AutomationElement]::FromHandle($Window)
    $condition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty, 'TrayUnavailableExit')
    $exitButton = $element.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
    if ($null -eq $exitButton -or -not $exitButton.Current.IsEnabled -or $exitButton.Current.IsOffscreen) {
        throw 'The preview did not provide the accessible exit action for an unavailable notification icon.'
    }
    return $false
}

$primary = $null
$second = $null
try {
    $primary = Start-Process -FilePath $app -WorkingDirectory $installed -PassThru
    $window = Wait-PreviewWindow -Visible $true -Seconds 45
    if ($primary.MainWindowTitle -cne '蜂桥') { throw 'The preview did not open its main window.' }
    Write-Host "PASS first launch: visible BeeBridge window (PID $($primary.Id))."

    $hidToTray = Close-PreviewWindow $window ([bool] $ExerciseTray)
    if ($hidToTray) {
        Write-Host 'PASS close: the window is hidden and the original process remains alive.'
    } else {
        Write-Host 'PASS window fallback: Explorer reports no registered notification icon. The original window remains reachable.'
    }

    $second = Start-Process -FilePath $app -WorkingDirectory $installed -PassThru
    if (-not $second.WaitForExit(15000) -or $second.ExitCode -ne 0) {
        throw 'The second launch did not exit successfully after forwarding to the first instance.'
    }
    $null = Wait-PreviewWindow -Visible $true -Seconds 15 -Window $window
    Write-Host 'PASS single instance: the second launch reopened the original window.'

    if ($ExerciseTray) {
        $null = Close-PreviewWindow $window $true
        Write-Host '在通知区域（含隐藏图标）右键「蜂桥」，选择「打开蜂桥」。'
        $null = Wait-PreviewWindow -Visible $true -Seconds 60 -Window $window
        Write-Host '再次右键托盘图标，选择「退出蜂桥」。'
        if (-not $primary.WaitForExit(60000) -or $primary.ExitCode -ne 0) { throw 'BeeBridge did not exit normally.' }
        Write-Host 'PASS tray: reopened the original window and exited normally (exit 0).'
    } else {
        Write-Host 'SKIP tray menu and graceful exit: run with -ExerciseTray in a clean desktop session.'
    }
} finally {
    foreach ($child in @($second, $primary)) {
        if ($null -eq $child) { continue }
        if (-not $child.HasExited) {
            $child.Kill()
            if (-not $child.WaitForExit(5000)) { throw 'The preview probe could not stop its test process.' }
        }
        $child.Dispose()
    }
}
