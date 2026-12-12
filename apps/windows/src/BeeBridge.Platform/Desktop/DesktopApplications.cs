using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;
using Microsoft.Win32;
using Windows.ApplicationModel.Core;
using Windows.Management.Deployment;

namespace BeeBridge.Platform;

public enum DesktopTool { Codex, Claude }

public sealed record DesktopInstallation(bool Installed, string Label, string? Version, string? Channel = null, Architecture? Architecture = null);

/// <summary>Opening a desktop application must not depend on a BeeBridge account or modify its route.</summary>
public sealed class DesktopApplications
{
    private const string CodexFamily = "OpenAI.Codex_2p2nqsd0c76g0";
    private const string ChatGptFamily = "OpenAI.ChatGPT-Desktop_2p2nqsd0c76g0";
    private const string ClaudeFamily = "Claude_pzs8sxrjxfjjc";
    private static readonly Uri CodexDownload = new("https://developers.openai.com/codex/app/windows");
    private static readonly Uri ClaudeDownload = new("https://claude.com/download");

    private sealed record Target(AppListEntry? PackageEntry, string? Executable, string Version, string Label, string Channel, Architecture? Architecture);

    public async Task<DesktopInstallation> DetectAsync(DesktopTool tool)
    {
        var target = await FindAsync(tool);
        return new DesktopInstallation(target != null, target?.Label ?? (tool == DesktopTool.Codex ? "Codex" : "Claude"), target?.Version, target?.Channel, target?.Architecture);
    }

    public async Task OpenAsync(DesktopTool tool)
    {
        var target = await FindAsync(tool) ?? throw new InvalidOperationException("还没有找到桌面应用，请先安装，然后刷新。");
        if (target.PackageEntry is { } entry)
        {
            if (!await entry.LaunchAsync()) throw new InvalidOperationException("Windows 未能打开桌面应用，请从开始菜单确认安装状态。");
            return;
        }
        Process.Start(new ProcessStartInfo(target.Executable!) { UseShellExecute = true });
    }

    public static void OpenDownload(DesktopTool tool) => OpenWeb(tool == DesktopTool.Codex ? CodexDownload : ClaudeDownload);

    public static void OpenWeb(Uri uri)
    {
        if (uri.Scheme != Uri.UriSchemeHttps || !string.IsNullOrEmpty(uri.UserInfo)) throw new ArgumentException("需要 HTTPS 地址。");
        Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
    }

    private static async Task<Target?> FindAsync(DesktopTool tool)
    {
        string[] families = tool == DesktopTool.Codex ? [CodexFamily, ChatGptFamily] : [ClaudeFamily];
        var manager = new PackageManager();
        // Only the current user's registered packages. A family includes the publisher identity.
        foreach (string family in families)
        {
            foreach (var package in manager.FindPackagesForUser(string.Empty, family))
            {
                if (package.IsFramework || package.IsResourcePackage || !package.Status.VerifyIsOK()) continue;
                var entries = await package.GetAppListEntriesAsync();
                var entry = entries.Count == 1 ? entries[0] : entries.FirstOrDefault(e =>
                    string.Equals(e.AppUserModelId, family + "!App", StringComparison.OrdinalIgnoreCase));
                if (entry == null) continue;
                var v = package.Id.Version;
                string label = family == ChatGptFamily ? "ChatGPT" : tool == DesktopTool.Codex ? "Codex" : "Claude";
                return new Target(entry, null, $"{v.Major}.{v.Minor}.{v.Build}.{v.Revision}", label, "msix", package.Id.Architecture switch
                {
                    Windows.System.ProcessorArchitecture.X64 => Architecture.X64,
                    Windows.System.ProcessorArchitecture.Arm64 => Architecture.Arm64,
                    _ => null
                });
            }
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
