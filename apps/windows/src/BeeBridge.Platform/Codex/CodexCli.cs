using System.Collections;
using System.ComponentModel;
using System.Reflection.PortableExecutable;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;

namespace BeeBridge.Platform;

public sealed record CodexCliInstallation(string ExecutablePath);

/// <summary>Finds a Windows console executable and starts it with the requested CLI context.</summary>
[SupportedOSPlatform("windows")]
public sealed class CodexCli
{
    private readonly CodexPaths paths;
    private readonly Func<string, string?> environment;
    private readonly string home;
    private readonly string localAppData;
    private readonly string roamingAppData;
    private readonly Architecture architecture;
    private readonly Action<Launch> launch;

    public CodexCli() : this(CodexPaths.System(), Environment.GetEnvironmentVariable,
        Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), RuntimeInformation.OSArchitecture, StartConsole) { }

    internal CodexCli(CodexPaths paths, Func<string, string?> environment, string home, string localAppData, string roamingAppData,
        Architecture architecture, Action<Launch> launch)
    {
        this.paths = paths;
        this.environment = environment;
        this.home = home;
        this.localAppData = localAppData;
        this.roamingAppData = roamingAppData;
        this.architecture = architecture;
        this.launch = launch;
    }

    public CodexCliInstallation? Detect()
    {
        foreach (string directory in SearchDirectories())
        {
            foreach (string candidate in Candidates(directory))
            {
                if (ResolveConsole(candidate) is string executable) return new(executable);
            }
        }
        return null;
    }

    public void OpenTerminal(CodexContext context)
    {
        var target = paths.Resolve(context, managing: false);
        var installation = Detect() ?? throw new InvalidOperationException("未找到 Windows 原生 Codex CLI。请安装 Codex CLI 后重试。");
        launch(new(installation.ExecutablePath, target.WorkingDirectory, target.Home, target.Profile));
    }

    private IEnumerable<string> SearchDirectories()
    {
        var entries = (environment("PATH") ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries);
        var defaults = new[]
        {
            Path.Combine(home, ".local", "bin"),
            Path.Combine(localAppData, "Programs", "OpenAI", "Codex", "bin"),
            Path.Combine(localAppData, "Microsoft", "WinGet", "Links"),
            Path.Combine(roamingAppData, "npm")
        };
        var seen = new HashSet<string>(OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal);
        foreach (string entry in entries.Concat(defaults))
        {
            string path = entry.Trim().Trim('"');
            if (!Path.IsPathFullyQualified(path)) continue;
            string full;
            try { full = CodexPaths.DirectoryPath(path); }
            catch (Exception error) when (error is ArgumentException or InvalidOperationException or IOException) { continue; }
            if (IsDesktopPath(full) || !seen.Add(full)) continue;
            yield return full;
        }
    }

    private IEnumerable<string> Candidates(string directory)
    {
        yield return Path.Combine(directory, "codex.exe");
        foreach (string cpu in architecture == Architecture.Arm64 ? new[] { "arm64", "x64" } : new[] { "x64" })
        {
            string triple = cpu == "arm64" ? "aarch64-pc-windows-msvc" : "x86_64-pc-windows-msvc";
            yield return Path.Combine(directory, $"codex-{triple}.exe");

            // npm cmd and PowerShell shims can run arbitrary scripts. Locate the native payload below the npm prefix.
            if (!File.Exists(Path.Combine(directory, "codex.cmd")) && !File.Exists(Path.Combine(directory, "codex.ps1"))) continue;
            var npm = Path.Combine(directory, "node_modules", "@openai");
            var alias = "codex-win32-" + cpu;
            var roots = new[] { Path.Combine(npm, alias), Path.Combine(npm, "codex", "node_modules", "@openai", alias), Path.Combine(npm, "codex") };
            foreach (var root in roots)
            {
                var vendor = Path.Combine(root, "vendor", triple);
                foreach (string subdirectory in new[] { "bin", "codex" })
                    yield return Path.Combine(vendor, subdirectory, "codex.exe");
            }
        }
        if (CodexPaths.SamePath(directory, Path.Combine(home, ".local", "bin")) &&
            LegacyNativePayload(Path.Combine(directory, "codex.cmd")) is string payload) yield return payload;
    }

    private string? LegacyNativePayload(string launcher)
    {
        // Older BeeBridge installs left a small shim for the official native payload. Treat it as data.
        const string start = "@echo off\n\"%USERPROFILE%\\.beebridge\\connect\\clients\\codex\\";
        const string end = "\\payload\\bin\\codex.exe\" %*\n";
        try
        {
            if (!CodexPaths.TryAttributes(launcher, out var attributes) ||
                (attributes & (FileAttributes.Directory | FileAttributes.Device | FileAttributes.ReparsePoint)) != 0) return null;
            using var file = File.OpenRead(launcher);
            if (file.Length is 0 or > 1024) return null;
            byte[] bytes = new byte[(int)file.Length];
            file.ReadExactly(bytes);
            string text = Encoding.ASCII.GetString(bytes).Replace("\r\n", "\n", StringComparison.Ordinal);
            if (!text.StartsWith(start, StringComparison.Ordinal) || !text.EndsWith(end, StringComparison.Ordinal)) return null;
            string folder = text[start.Length..^end.Length];
            if (folder is "" or "." or ".." || folder.Any(c => !char.IsAsciiLetterOrDigit(c) && c is not ('.' or '-'))) return null;
            return Path.Combine(home, ".beebridge", "connect", "clients", "codex", folder, "payload", "bin", "codex.exe");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
    }

    private string? ResolveConsole(string path)
    {
        try
        {
            if (!CodexPaths.TryAttributes(path, out var attributes)) return null;
            if ((attributes & (FileAttributes.Directory | FileAttributes.Device)) != 0) return null;
            if ((attributes & FileAttributes.ReparsePoint) != 0)
            {
                var target = File.ResolveLinkTarget(path, returnFinalTarget: true);
                if (target is null) return null;
                path = target.FullName;
            }
            string directory = CodexPaths.DirectoryPath(Path.GetDirectoryName(path)!);
            path = Path.Combine(directory, Path.GetFileName(path));
            if (IsDesktopPath(path) || !string.Equals(Path.GetExtension(path), ".exe", StringComparison.OrdinalIgnoreCase)) return null;
            using var file = File.OpenRead(path);
            using var image = new PEReader(file);
            var headers = image.PEHeaders;
            if (headers.PEHeader?.Subsystem != Subsystem.WindowsCui || !headers.IsExe) return null;
            return (headers.CoffHeader.Machine, architecture) switch
            {
                (Machine.Amd64, Architecture.X64 or Architecture.Arm64) => path,
                (Machine.Arm64, Architecture.Arm64) => path,
                _ => null
            };
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or BadImageFormatException or InvalidOperationException)
        {
            return null;
        }
    }

    private static bool IsDesktopPath(string path) => path.Split(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
        .Any(part => part.Equals("WindowsApps", StringComparison.OrdinalIgnoreCase) ||
            part.StartsWith("OpenAI.Codex_", StringComparison.OrdinalIgnoreCase));

    internal sealed record Launch(string Executable, string WorkingDirectory, string Home, string? Profile)
    {
        internal string CommandLine => $"\"{Executable}\"" + (Profile is null ? "" : " --profile=" + Profile);
    }

    private static void StartConsole(Launch args)
    {
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        var environment = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (DictionaryEntry entry in Environment.GetEnvironmentVariables()) environment[(string)entry.Key] = (string)entry.Value!;
        environment["CODEX_HOME"] = args.Home;
        environment.Remove("CODEX_PROFILE");
        var block = new StringBuilder();
        foreach (var (name, value) in environment) block.Append(name).Append('=').Append(value).Append('\0');
        block.Append('\0');
        var variables = block.ToString().ToCharArray();
        var pinned = GCHandle.Alloc(variables, GCHandleType.Pinned);
        try
        {
            const uint createNewConsole = 0x10;
            const uint createUnicodeEnvironment = 0x400;
            var startup = new StartupInfo { Size = Marshal.SizeOf<StartupInfo>() };
            if (!CreateProcess(args.Executable, new StringBuilder(args.CommandLine), IntPtr.Zero, IntPtr.Zero, false,
                createNewConsole | createUnicodeEnvironment, pinned.AddrOfPinnedObject(), args.WorkingDirectory, ref startup, out var process))
                throw new Win32Exception(Marshal.GetLastPInvokeError(), "Windows 未能在终端打开 Codex CLI。");
            CloseHandle(process.Thread);
            CloseHandle(process.Process);
        }
        finally
        {
            Array.Clear(variables);
            pinned.Free();
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct StartupInfo
    {
        public int Size;
        public IntPtr Reserved, Desktop, Title;
        public uint X, Y, Width, Height, Columns, Rows, FillAttribute, Flags;
        public ushort ShowWindow, ReservedLength;
        public IntPtr ReservedData, StandardInput, StandardOutput, StandardError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        public IntPtr Process, Thread;
        public uint ProcessId, ThreadId;
    }

    [DllImport("kernel32.dll", EntryPoint = "CreateProcessW", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateProcess(string applicationName, StringBuilder commandLine, IntPtr processAttributes,
        IntPtr threadAttributes, [MarshalAs(UnmanagedType.Bool)] bool inheritHandles, uint flags, IntPtr environment,
        string currentDirectory, ref StartupInfo startup, out ProcessInformation process);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr handle);
}
