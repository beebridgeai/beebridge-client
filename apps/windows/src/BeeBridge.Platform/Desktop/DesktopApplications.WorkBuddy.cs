using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using Microsoft.Win32;

namespace BeeBridge.Platform;

public sealed partial class DesktopApplications
{
    // WorkBuddy's official download archive publishes a per-user x64 EXE, not an MSIX.
    private const string WorkBuddyInstallerUrl =
        "https://acc-1258344699.cos.ap-guangzhou.myqcloud.com/workbuddy/saas/win32-x64-user/WorkBuddy-win32-x64-user-5.13.2.46730741-396a5079.exe";
    private const string WorkBuddyInstallerSha256 = "B0D42262B1C6F0BDC6A87EC09C2AF24E4B792C8027DA1DD281064292045C110B";

    private static bool TencentSigned(string path, Func<string, bool> isTrusted)
    {
        if (!isTrusted(path)) return false;
        using var signer = Authenticode.Signer(path);
        return signer.GetNameInfo(X509NameType.SimpleName, false) == "Tencent Technology (Shenzhen) Company Limited";
    }

    private static void ValidateWorkBuddy(FileStream file, Architecture architecture, Func<string, bool> trusted)
    {
        if (architecture != Architecture.X64 || !Path.GetExtension(file.Name).Equals(".exe", StringComparison.OrdinalIgnoreCase) ||
            file.Length != 469379968 || Convert.ToHexString(SHA256.HashData(file)) != WorkBuddyInstallerSha256 ||
            !TencentSigned(file.Name, trusted))
            throw new InvalidDataException("请选择腾讯官方发布的 WorkBuddy 5.13.2 x64 用户安装包，或前往官网自行安装。");
    }

    private static Target? FindWorkBuddy()
    {
        try
        {
            foreach (string candidate in WorkBuddyCandidates().Distinct(StringComparer.OrdinalIgnoreCase))
            {
                var path = candidate.Trim('"');
                if (!Path.IsPathFullyQualified(path) || path.StartsWith(@"\\", StringComparison.Ordinal) ||
                    !Path.GetFileName(path).Equals("WorkBuddy.exe", StringComparison.OrdinalIgnoreCase) ||
                    !File.Exists(path) || !TencentSigned(path, Authenticode.IsTrusted)) continue;
                var info = FileVersionInfo.GetVersionInfo(path);
                if (!string.Equals(info.ProductName, "WorkBuddy", StringComparison.OrdinalIgnoreCase)) continue;
                return new Target(null, path, info.ProductVersion ?? "", "WorkBuddy", "win32", Architecture.X64);
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or CryptographicException or System.Security.SecurityException)
        {
            // Do not fail the two unrelated tool probes if this entry is stale.
        }
        return null;
    }

    private static IEnumerable<string> WorkBuddyCandidates()
    {
        yield return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "WorkBuddy", "WorkBuddy.exe");
        yield return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "WorkBuddy", "WorkBuddy.exe");
        foreach (var hive in new[] { Registry.CurrentUser, Registry.LocalMachine })
        {
            const string root = @"Software\Microsoft\Windows\CurrentVersion\";
            using var app = hive.OpenSubKey(root + @"App Paths\WorkBuddy.exe");
            if (app?.GetValue("") is string path) yield return path;
            using var uninstall = hive.OpenSubKey(root + "Uninstall");
            if (uninstall == null) continue;
            foreach (var name in uninstall.GetSubKeyNames())
            {
                using var entry = uninstall.OpenSubKey(name);
                if (entry?.GetValue("DisplayName") is string title && title.StartsWith("WorkBuddy", StringComparison.OrdinalIgnoreCase)
                    && entry.GetValue("InstallLocation") is string folder && Path.IsPathFullyQualified(folder))
                    yield return Path.Combine(folder, "WorkBuddy.exe");
            }
        }
    }
}
