using System.Text.RegularExpressions;

namespace BeeBridge.Platform;

public sealed record CodexContext(string? CodexHome = null, string? ProjectDirectory = null, string? Profile = null);

internal sealed class CodexPaths(string home, string? machineData, Func<string, string?> environment)
{
    private static readonly string[] PolicyFiles = ["requirements.toml", "managed_config.toml"];
    private static readonly string[] Overrides = ["CODEX_MODEL_PROVIDER", "CODEX_MODEL", "OPENAI_BASE_URL"];
    internal static readonly StringComparison PathComparison = OperatingSystem.IsWindows()
        ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;

    internal static CodexPaths System() => new(
        Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
        Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
        Environment.GetEnvironmentVariable);

    internal sealed record Target(string Home, string WorkingDirectory, string? Project, string? Profile, bool InheritsHome)
    {
        internal string Config => Path.Combine(Home, "config.toml");
    }

    internal Target Resolve(CodexContext context, bool managing)
    {
        ArgumentNullException.ThrowIfNull(context);
        string configHome = ConfigHome(context.CodexHome);
        string? project = Provided(context.ProjectDirectory);
        if (project is not null) project = DirectoryPath(project);
        string? profile = Provided(context.Profile) ?? Provided(environment("CODEX_PROFILE"));
        if (profile is not null && !Regex.IsMatch(profile, @"\A[A-Za-z0-9_-]{1,128}\z", RegexOptions.CultureInvariant))
            throw new InvalidOperationException("Codex Profile 名称只能包含字母、数字、连字符和下划线。");
        var target = new Target(configHome, project ?? DirectoryPath(home), project, profile, Provided(context.CodexHome) is null);
        CheckDirectory(target.WorkingDirectory, required: true);
        if (managing) ValidateManagement(target);
        return target;
    }

    internal string ConfigHome(string? choice)
    {
        string directory = DirectoryPath(Provided(choice) ?? Provided(environment("CODEX_HOME")) ?? Path.Combine(home, ".codex"));
        if (SamePath(directory, Path.GetPathRoot(directory)))
            throw new InvalidOperationException("请选择单独的 Codex 用户配置目录。");
        CheckDirectory(directory, required: false);
        return directory;
    }

    internal void ValidateManagement(Target target)
    {
        if (Provided(environment("WSL_DISTRO_NAME")) is not null || Provided(environment("WSL_INTEROP")) is not null)
            throw new InvalidOperationException("当前环境来自 WSL。请在 Windows 本机打开蜂桥管理 Codex 配置。");
        if (target.Profile is not null || Provided(environment("CODEX_PROFILE")) is not null)
            throw new InvalidOperationException("当前选择了 Codex Profile。请取消 Profile 后管理用户配置。");
        if (Overrides.Any(name => Provided(environment(name)) is not null))
            throw new InvalidOperationException("启动环境中存在会覆盖 Codex 模型或路由的设置。请清除覆盖后重试。");
        if (target.InheritsHome && !SamePath(target.Home, ConfigHome(choice: null)))
            throw new InvalidOperationException("Codex 配置位置已变化，请重新预览。");
        CheckDirectory(target.Home, required: false);
        var system = string.IsNullOrEmpty(machineData) ? null : Path.Combine(DirectoryPath(machineData), "OpenAI", "Codex");
        if (OperatingSystem.IsWindows() && system is null)
            throw new IOException("无法确定 Windows 的 Codex 托管策略目录。");
        CheckPolicy(target.Home);
        if (system is not null) CheckPolicy(system);
        if (target.Project is null) return;
        CheckDirectory(target.Project, required: true);
        for (DirectoryInfo? current = new(target.Project); current is not null; current = current.Parent)
        {
            string directory = Path.Combine(current.FullName, ".codex");
            if (SamePath(directory, target.Home)) continue;
            CheckDirectory(directory, required: false);
            string config = Path.Combine(directory, "config.toml");
            if (TryAttributes(config, out _) || PolicyFiles.Any(name => TryAttributes(Path.Combine(directory, name), out _)))
                throw new InvalidOperationException("所选目录或上级目录包含 Codex 项目配置或策略。请核对后重试。");
        }
    }

    private static void CheckPolicy(string directory)
    {
        if (PolicyFiles.Any(name => TryAttributes(Path.Combine(directory, name), out _)))
            throw new InvalidOperationException("检测到 Codex 托管策略，请联系管理员处理路由。");
    }

    internal static string DirectoryPath(string path)
    {
        if (!Path.IsPathFullyQualified(path) || path.Any(char.IsControl) || path.Contains('"') ||
            (OperatingSystem.IsWindows() && (path.StartsWith(@"\\", StringComparison.Ordinal) ||
                path.AsSpan(Path.GetPathRoot(path)!.Length).Contains(':'))))
            throw new InvalidOperationException("请选择本机完整的 Codex 配置或项目目录。");
        return OperatingSystem.IsWindows() && !SamePath(path.Replace('/', '\\'), Path.GetPathRoot(path))
            ? WindowsRouteFiles.Normalize(path)
            : Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
    }

    internal static bool SamePath(string? first, string? second) => string.Equals(first, second, PathComparison);

    internal static bool TryAttributes(string path, out FileAttributes attributes)
    {
        try { attributes = File.GetAttributes(path); return true; }
        catch (FileNotFoundException) { attributes = default; return false; }
        catch (DirectoryNotFoundException) { attributes = default; return false; }
    }

    internal static void CheckDirectory(string path, bool required)
    {
        for (DirectoryInfo? current = new(path); current is not null; current = current.Parent)
        {
            if (TryAttributes(current.FullName, out var attributes))
            {
                if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.Device)) != FileAttributes.Directory)
                    throw new IOException("Codex 路径包含重解析点或不是本机目录。");
            }
            else if (required) throw new IOException("所选 Codex 配置或项目目录不存在。");
        }
    }

    internal static byte[]? ReadConfig(string path)
    {
        CheckDirectory(Path.GetDirectoryName(path)!, required: false);
        if (!TryAttributes(path, out var attributes)) return null;
        if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
            throw new IOException("无法安全读取 Codex 配置文件。");
        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        if (file.Length > CodexToml.MaxBytes) throw CodexToml.Invalid();
        byte[] bytes = new byte[(int)file.Length];
        file.ReadExactly(bytes);
        return bytes;
    }

    private static string? Provided(string? value) => string.IsNullOrEmpty(value) ? null : value;
}
