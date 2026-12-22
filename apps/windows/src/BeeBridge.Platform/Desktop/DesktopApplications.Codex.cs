using System.ComponentModel;
using System.Diagnostics;

namespace BeeBridge.Platform;

public sealed partial class DesktopApplications
{
    internal static ProcessStartInfo CodexStartInfo(string appDirectory, string home)
    {
        // Current MSIX versions ship a ChatGPT launcher alongside a Codex update trampoline.
        string executable = Path.Combine(appDirectory, "ChatGPT.exe");
        if (!File.Exists(executable)) executable = Path.Combine(appDirectory, "Codex.exe");
        if (!File.Exists(executable)) throw new InvalidOperationException("未找到支持指定配置目录的 Codex 桌面入口。");
        var start = new ProcessStartInfo(executable) { UseShellExecute = false, WorkingDirectory = appDirectory };
        start.Environment["CODEX_HOME"] = home;
        return start;
    }

    public static bool CodexRestartPending(DesktopInstallation installation, string config)
    {
        if (installation.ApplicationDirectory is not { } directory) return false;
        var instances = FindOldCodexProcesses(directory, File.GetLastWriteTimeUtc(config));
        try { return instances.Count > 0; }
        finally { foreach (var instance in instances) instance.Dispose(); }
    }

    public static bool ClaudeStartedAfter(DesktopInstallation installation, DateTimeOffset writtenAt)
    {
        if (installation.ApplicationDirectory is not { } directory) return false;
        using var current = Process.GetCurrentProcess();
        var processes = Process.GetProcessesByName("Claude");
        try
        {
            foreach (var process in processes)
            {
                try
                {
                    var executable = process.MainModule?.FileName;
                    if (process.SessionId == current.SessionId &&
                        (CodexPaths.SamePath(executable, Path.Combine(directory, "Claude.exe")) ||
                         CodexPaths.SamePath(executable, Path.Combine(directory, "app", "Claude.exe"))) &&
                        process.StartTime.ToUniversalTime() >= writtenAt.UtcDateTime) return true;
                }
                catch (Exception error) when (error is Win32Exception or InvalidOperationException) { }
            }
            return false;
        }
        finally { foreach (var process in processes) process.Dispose(); }
    }

    private static async Task<bool> PrepareCodexAsync(string appDirectory, string config, Func<Task<bool>>? confirmRestart,
        CancellationToken token)
    {
        var written = File.GetLastWriteTimeUtc(config);
        var instances = FindOldCodexProcesses(appDirectory, written);
        try
        {
            if (instances.Count == 0) return true;
            if (confirmRestart is null || !await confirmRestart()) return false;
            token.ThrowIfCancellationRequested();
            foreach (var instance in instances)
            {
                if (!instance.HasExited && instance.MainWindowHandle != IntPtr.Zero) instance.CloseMainWindow();
            }
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(TimeSpan.FromSeconds(6));
            try
            {
                await Task.WhenAll(instances.Select(p => p.WaitForExitAsync(deadline.Token)));
            }
            catch (OperationCanceledException) when (!token.IsCancellationRequested)
            {
                throw new InvalidOperationException("Codex 仍在运行。请在系统托盘退出 Codex（可能显示为 ChatGPT），再点「打开 Codex」。");
            }
            return true;
        }
        finally { foreach (var instance in instances) instance.Dispose(); }
    }

    private static List<Process> FindOldCodexProcesses(string appDirectory, DateTime written)
    {
        using var current = Process.GetCurrentProcess();
        var matches = new List<Process>();
        foreach (string name in new[] { "Codex", "ChatGPT" })
        {
            foreach (var process in Process.GetProcessesByName(name))
            {
                try
                {
                    if (process.SessionId == current.SessionId &&
                        NeedsRestart(appDirectory, process.MainModule?.FileName, process.StartTime.ToUniversalTime(), written))
                    {
                        matches.Add(process);
                        continue;
                    }
                }
                catch (Exception error) when (error is Win32Exception or InvalidOperationException) { }
                process.Dispose();
            }
        }
        return matches;
    }

    internal static bool NeedsRestart(string appDirectory, string? executable, DateTime started, DateTime written) =>
        started < written && (CodexPaths.SamePath(executable, Path.Combine(appDirectory, "ChatGPT.exe")) ||
                              CodexPaths.SamePath(executable, Path.Combine(appDirectory, "Codex.exe")));
}
