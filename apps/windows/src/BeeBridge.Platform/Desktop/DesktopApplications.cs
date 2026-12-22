using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;
using Microsoft.Win32;
using Windows.ApplicationModel.Core;
using Windows.Management.Deployment;

namespace BeeBridge.Platform;

public enum DesktopTool { Codex, Claude, WorkBuddy }

public sealed record DesktopInstallation(bool Installed, string Label, string? Version, string? Channel = null, Architecture? Architecture = null, string? ApplicationDirectory = null);

/// <summary>Opening a desktop application must not depend on a BeeBridge account or modify its route.</summary>
public sealed partial class DesktopApplications
{
    private const string CodexFamily = "OpenAI.Codex_2p2nqsd0c76g0";
    private const string ClaudeFamily = "Claude_pzs8sxrjxfjjc";

    private sealed record Target(AppListEntry? PackageEntry, string? Executable, string Version, string Label, string Channel,
        Architecture? Architecture, string? CodexDirectory = null, string? PackageDirectory = null);

    public async Task<DesktopInstallation> DetectAsync(DesktopTool tool)
    {
        var target = await FindAsync(tool);
        return new DesktopInstallation(target != null, target?.Label ?? tool.ToString(), target?.Version,
            target?.Channel, target?.Architecture, target?.CodexDirectory ??
            (target?.Executable is { } executable ? Path.GetDirectoryName(executable) : target?.PackageDirectory));
    }

    public async Task OpenAsync(DesktopTool tool, string? managedConfig = null,
        Func<Task<bool>>? confirmRestart = null, CancellationToken token = default)
    {
        var target = await FindAsync(tool) ?? throw new InvalidOperationException("还没有找到桌面应用，请先安装，然后刷新。");
        token.ThrowIfCancellationRequested();
        if (target.PackageEntry is { } entry)
        {
            if (target.CodexDirectory is { } appDirectory && managedConfig is not null)
            {
                if (!await PrepareCodexAsync(appDirectory, managedConfig, confirmRestart, token)) return;
                token.ThrowIfCancellationRequested();
                var home = Path.GetDirectoryName(managedConfig)!;
                var defaultHome = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex");
                if (!CodexPaths.SamePath(home, defaultHome) || !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("CODEX_HOME")))
                {
                    using var process = Process.Start(CodexStartInfo(appDirectory, home))
                        ?? throw new InvalidOperationException("无法使用所选配置目录打开 Codex。");
                    return;
                }
            }
            if (!await entry.LaunchAsync()) throw new InvalidOperationException("Windows 未能打开桌面应用，请从开始菜单确认安装状态。");
            return;
        }
        Process.Start(new ProcessStartInfo(target.Executable!) { UseShellExecute = true });
    }

    public static void OpenWeb(Uri uri)
    {
        if (uri.Scheme != Uri.UriSchemeHttps || !string.IsNullOrEmpty(uri.UserInfo)) throw new ArgumentException("需要 HTTPS 地址。");
        Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
    }

    internal static string MainAppUserModelId(DesktopTool tool) => tool switch
    {
        DesktopTool.Codex => CodexFamily + "!App",
        DesktopTool.Claude => ClaudeFamily + "!Claude",
        _ => throw new ArgumentOutOfRangeException(nameof(tool))
    };

    private static async Task<Target?> FindAsync(DesktopTool tool)
    {
        if (tool == DesktopTool.WorkBuddy) return await Task.Run(FindWorkBuddy);
        string family = tool == DesktopTool.Codex ? CodexFamily : ClaudeFamily;
        var manager = new PackageManager();
        // The current Codex package can display as ChatGPT. The legacy ChatGPT-only package is a different application.
        foreach (var package in manager.FindPackagesForUser(string.Empty, family))
        {
            if (package.IsFramework || package.IsResourcePackage || !package.Status.VerifyIsOK()) continue;
            var entries = await package.GetAppListEntriesAsync();
            var entry = tool == DesktopTool.Claude && entries.Count == 1 ? entries[0] : entries.FirstOrDefault(e =>
                string.Equals(e.AppUserModelId, MainAppUserModelId(tool), StringComparison.OrdinalIgnoreCase));
            if (entry == null) continue;
            var v = package.Id.Version;
            string label = tool == DesktopTool.Codex ? "Codex" : "Claude";
            return new Target(entry, null, $"{v.Major}.{v.Minor}.{v.Build}.{v.Revision}", label, "msix", package.Id.Architecture switch
            {
                Windows.System.ProcessorArchitecture.X64 => Architecture.X64,
                Windows.System.ProcessorArchitecture.Arm64 => Architecture.Arm64,
                _ => null
            }, tool == DesktopTool.Codex ? Path.Combine(package.InstalledPath, "app") : null, package.InstalledPath);
        }
        if (tool == DesktopTool.Codex) return null;
        // Older Claude installations register an App Path or install the launcher in the user's LocalAppData.
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string[] candidates = [
            Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\App Paths\Claude.exe", "", "") as string ?? "",
            Registry.GetValue(@"HKEY_LOCAL_MACHINE\Software\Microsoft\Windows\CurrentVersion\App Paths\Claude.exe", "", "") as string ?? "",
            Path.Combine(local, "AnthropicClaude", "Claude.exe"),
            Path.Combine(local, "Programs", "Claude", "Claude.exe")
        ];
        foreach (string candidate in candidates)
        {
            string path = candidate.Trim('"');
            if (!Path.IsPathFullyQualified(path) || !File.Exists(path) ||
                !string.Equals(Path.GetFileName(path), "Claude.exe", StringComparison.OrdinalIgnoreCase) ||
                !Authenticode.IsTrusted(path)) continue;
            using var signer = Authenticode.Signer(path);
            var vendor = signer.GetNameInfo(X509NameType.SimpleName, false);
            if (vendor is not ("Anthropic, PBC" or "Anthropic, P.B.C." or "Anthropic PBC")) continue;
            return new Target(null, path, FileVersionInfo.GetVersionInfo(path).ProductVersion ?? "", "Claude", "win32", null);
        }
        return null;
    }
}

public static class LoginStartup
{
    private const string Key = @"Software\Microsoft\Windows\CurrentVersion\Run";
    public static bool Enabled(string entryName, string executable)
    {
        using var key = Registry.CurrentUser.OpenSubKey(Key);
        return string.Equals(key?.GetValue(entryName) as string, Command(executable), StringComparison.OrdinalIgnoreCase);
    }
    public static void Set(string entryName, string executable, bool enabled)
    {
        using var key = Registry.CurrentUser.CreateSubKey(Key, writable: true);
        if (enabled) key.SetValue(entryName, Command(executable), RegistryValueKind.String);
        else if (Enabled(entryName, executable)) key.DeleteValue(entryName, false);
    }
    private static string Command(string executable) => $"\"{executable}\" --background";
}
