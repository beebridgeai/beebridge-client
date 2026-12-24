using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Xml.Linq;
using Windows.Management.Deployment;

namespace BeeBridge.Platform;

public sealed partial class DesktopApplications
{
    public const string InstallCommand = "--install-msix";
    private const int ServiceRequiresAdmin = unchecked((int)0x80073D28);
    private const int Cancelled = unchecked((int)0x800704C7);
    private const int StagedForCaller = 10;
    private const int InvalidPackage = 11;

    public static Task InstallAsync(DesktopTool tool, string path) =>
        InstallAsync(tool, path, RuntimeInformation.OSArchitecture, Authenticode.IsTrusted,
            AddPackageAsync, RequestElevationAsync, RegisterPackageAsync);

    internal static async Task InstallAsync(DesktopTool tool, string path, Architecture architecture, Func<string, bool> isTrusted,
        Func<Uri, Task> add, Func<DesktopTool, FileStream, Task<int>> elevate, Func<string, Task> register)
    {
        // Hold the file open through the UAC prompt and both deployment operations.
        using var file = OpenLocalInstaller(path, elevated: tool == DesktopTool.WorkBuddy);
        if (tool == DesktopTool.WorkBuddy)
        {
            ValidateWorkBuddy(file, architecture, isTrusted);
            using var setup = Process.Start(new ProcessStartInfo(file.Name) { UseShellExecute = false })
                ?? throw new InvalidOperationException("无法启动 WorkBuddy 安装程序。");
            await setup.WaitForExitAsync();
            if (setup.ExitCode != 0) throw new InvalidOperationException("未完成 WorkBuddy 安装，请检查安装向导。");
            return;
        }
        var identity = ValidateInstaller(tool, file, architecture, isTrusted);
        try
        {
            try
            {
                await add(new Uri(file.Name));
            }
            catch (Exception error) when (DeploymentErrorCode(error) == ServiceRequiresAdmin)
            {
                int result = await elevate(tool, file);
                if (result == StagedForCaller) await register(PackageFullName(tool, identity));
                else if (result == InvalidPackage) throw new InvalidDataException("安装包已更改或未通过验证，请重新选择。");
                else if (result != 0) throw new COMException(null, result);
            }
        }
        catch (Exception error) when (error is not InvalidDataException)
        {
            int code = DeploymentErrorCode(error);
            if (code == Cancelled)
                throw new OperationCanceledException("已取消管理员授权。安装需要管理员权限，可通过「选择本地安装包」重试。", error);
            string hint = code switch
            {
                ServiceRequiresAdmin or unchecked((int)0x800702E4) =>
                    "安装系统服务需要管理员权限，请使用「选择本地安装包」重试并批准 Windows 提示，或联系管理员。",
                unchecked((int)0x80070005) => "Windows 拒绝访问，请检查安装包的读取权限和应用安装策略。",
                unchecked((int)0x80073D02) => "请退出正在运行的应用后重试。",
                unchecked((int)0x80073D06) => "已安装更新版本，请刷新工具状态。",
                _ => "请检查系统版本、磁盘空间和应用安装权限。"
            };
            throw new InvalidOperationException($"Windows 安装失败（0x{code:X8}）。{hint}", error);
        }
    }

    private static int DeploymentErrorCode(Exception error) => error is Win32Exception { NativeErrorCode: > 0 } win32
        ? unchecked((int)0x80070000) | (win32.NativeErrorCode & 0xffff)
        : error.HResult;

    private static FileStream OpenLocalInstaller(string path, bool elevated = false)
    {
        path = Path.GetFullPath(path);
        var uri = new Uri(path);
        if (!uri.IsFile || uri.IsUnc || path.StartsWith(@"\\", StringComparison.Ordinal) ||
            !string.Equals(path, uri.LocalPath, StringComparison.OrdinalIgnoreCase) ||
            (OperatingSystem.IsWindows() && new DriveInfo(path).DriveType == DriveType.Network))
            throw new InvalidDataException("请先将安装包复制到本机，再选择该文件。");
        if (elevated && OperatingSystem.IsWindows())
        {
            // Deployment takes a URI, not our handle. Reject symbolic links and junctions.
            var source = new FileInfo(path);
            if (source.LinkTarget != null) throw new InvalidDataException("请选择本机安装包。");
            for (var directory = source.Directory; directory != null; directory = directory.Parent)
                if (directory.LinkTarget != null) throw new InvalidDataException("请将安装包复制到普通本地目录后重试。");
        }
        return File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read);
    }

    private static string Digest(FileStream file)
    {
        file.Position = 0;
        return Convert.ToHexString(SHA256.HashData(file));
    }

    private static async Task<int> RequestElevationAsync(DesktopTool tool, FileStream file)
    {
        using var caller = WindowsIdentity.GetCurrent();
        if (new WindowsPrincipal(caller).IsInRole(WindowsBuiltInRole.Administrator)) return ServiceRequiresAdmin;
        var start = new ProcessStartInfo(Environment.ProcessPath!)
        {
            UseShellExecute = true,
            Verb = "runas",
            WorkingDirectory = Environment.SystemDirectory,
            ArgumentList = { InstallCommand, tool.ToString(), caller.User!.Value, Digest(file), file.Name }
        };
        using var child = Process.Start(start) ?? throw new Win32Exception(740);
        await child.WaitForExitAsync();
        return child.ExitCode;
    }

    // Run before WinUI and single-instance forwarding. Never start a second elevation request here.
    public static int RunInstaller(string[] args)
    {
        if (args is not [InstallCommand, "Codex" or "Claude", var sid, { Length: 64 } hash, var path] ||
            !hash.All(char.IsAsciiHexDigit) || !Path.IsPathFullyQualified(path)) return 64;
        try
        {
            using var admin = WindowsIdentity.GetCurrent();
            if (!new WindowsPrincipal(admin).IsInRole(WindowsBuiltInRole.Administrator)) return ServiceRequiresAdmin;
            bool sameUser = admin.User == new SecurityIdentifier(sid);
            var tool = args[1] == "Codex" ? DesktopTool.Codex : DesktopTool.Claude;
            return Task.Run(() => InstallApprovedAsync(tool, path, hash, sameUser,
                RuntimeInformation.OSArchitecture, Authenticode.IsTrusted, AddPackageAsync, StagePackageAsync)).GetAwaiter().GetResult();
        }
        catch (InvalidDataException) { return InvalidPackage; }
        catch (Exception error) { return DeploymentErrorCode(error); }
    }

    internal static async Task<int> InstallApprovedAsync(DesktopTool tool, string path, string hash, bool sameUser,
        Architecture architecture, Func<string, bool> isTrusted, Func<Uri, Task> add, Func<Uri, Task> stage)
    {
        using var file = OpenLocalInstaller(path, elevated: true);
        ValidateInstaller(tool, file, architecture, isTrusted);
        if (Digest(file) != hash) throw new InvalidDataException("安装包已更改，请重新选择。");

        // If another administrator approved UAC, only stage the package here.
        // The original process registers it for the user who requested installation.
        var uri = new Uri(file.Name);
        if (sameUser)
        {
            await add(uri);
            return 0;
        }
        await stage(uri);
        return StagedForCaller;
    }

    private static string PackageFullName(DesktopTool tool, XElement identity)
    {
        string family = tool == DesktopTool.Codex ? CodexFamily : ClaudeFamily;
        string publisherId = family[(family.LastIndexOf('_') + 1)..];
        string version = (string?)identity.Attribute("Version") ?? throw new InvalidDataException("安装包缺少版本号。");
        return string.Join('_', identity.Attribute("Name")!.Value, version, identity.Attribute("ProcessorArchitecture")!.Value,
            (string?)identity.Attribute("ResourceId") ?? "", publisherId);
    }

    private static async Task AddPackageAsync(Uri uri) =>
        CheckDeployment(await new PackageManager().AddPackageAsync(uri, Array.Empty<Uri>(), DeploymentOptions.None));

    private static async Task StagePackageAsync(Uri uri) =>
        CheckDeployment(await new PackageManager().StagePackageAsync(uri, Array.Empty<Uri>(), DeploymentOptions.None));

    private static async Task RegisterPackageAsync(string fullName) =>
        CheckDeployment(await new PackageManager().RegisterPackageByFullNameAsync(fullName, Array.Empty<string>(), DeploymentOptions.None));

    private static void CheckDeployment(DeploymentResult result)
    {
        if (result.ExtendedErrorCode is { HResult: < 0 } failure) throw failure;
    }
}
