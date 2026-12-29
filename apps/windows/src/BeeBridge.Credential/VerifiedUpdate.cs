using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using BeeBridge.Core;

namespace BeeBridge.Credential;

// The installed files are locked while BeeBridge is running. A verified, single-file copy
// of this helper runs outside the installation directory until Inno Setup returns.
internal static class VerifiedUpdate
{
    public static int Run(string parent, string target)
    {
        try
        {
            var assembly = typeof(Program).Assembly;
            string? channel = assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
                .SingleOrDefault(a => a.Key == "BeeBridge.Channel")?.Value;
            if (channel != "preview" || !Console.IsOutputRedirected || !Console.IsInputRedirected ||
                !int.TryParse(parent, out int pid) || !Version.TryParse(target, out var version) ||
                target != version.ToString() || version.Build < 0 || assembly.GetName().Version is not { } current ||
                ClientRelease.Normalize(version) <= current || ClientRelease.NativeArchitecture is not { } arch) return 64;

            var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            var app = Path.Combine(local, "Programs", "BeeBridge-Preview", "BeeBridge.exe");
            using var previous = Process.GetProcessById(pid);
            if (!string.Equals(previous.MainModule?.FileName, app, StringComparison.OrdinalIgnoreCase)) return 64;
            var folder = new DirectoryInfo(AppContext.BaseDirectory);
            if (!Guid.TryParseExact(folder.Name, "N", out _) ||
                !string.Equals(folder.Parent?.FullName, Path.Combine(local, "BeeBridge", "Windows", channel, "Updates"),
                    StringComparison.OrdinalIgnoreCase) || (folder.Attributes & FileAttributes.ReparsePoint) != 0) return 64;

            string setup = Path.Combine(folder.FullName, ClientRelease.FileName(channel, version, arch));
            byte[] Read(string name, int limit)
            {
                using var input = File.OpenRead(Path.Combine(folder.FullName, name));
                if (input.Length > limit) throw new InvalidDataException();
                byte[] bytes = new byte[input.Length];
                input.ReadExactly(bytes);
                return bytes;
            }

            byte[] expected = UpdateSignature.ExpectedHash(Read("SHA256SUMS", 1024), Read("SHA256SUMS.sig", 64),
                UpdateSignature.PublisherKey, channel, version, arch);
            bool accepted = false;
            try
            {
                using (var installer = File.OpenRead(setup))
                {
                    if (installer.Length > 512L << 20 || !SHA256.HashData(installer).SequenceEqual(expected)) return 1;
                    Console.WriteLine("ready");
                    if (Console.ReadLine() != "install") return 1;
                    accepted = true;
                    if (!previous.WaitForExit(60000)) return Failed();
                    using var process = Process.Start(new ProcessStartInfo(setup)
                    {
                        UseShellExecute = false, WorkingDirectory = folder.FullName,
                        ArgumentList = { "/SP-", "/SILENT", "/NORESTART" }
                    });
                    if (process == null) return Failed();
                    process.WaitForExit();
                    if (process.ExitCode != 0) return Failed();
                }
                var installed = AssemblyName.GetAssemblyName(Path.ChangeExtension(app, ".dll")).Version;
                if (installed != ClientRelease.Normalize(version)) return Failed();
                using var reopened = Process.Start(new ProcessStartInfo(app)
                {
                    UseShellExecute = false, WorkingDirectory = Path.GetDirectoryName(app)!
                });
                return reopened == null ? Failed() : 0;
            }
            catch (Exception) when (accepted) { return Failed(); }
            finally
            {
                File.Delete(setup);
                File.Delete(Path.Combine(folder.FullName, "SHA256SUMS"));
                File.Delete(Path.Combine(folder.FullName, "SHA256SUMS.sig"));
            }
        }
        catch (Exception) { return 1; }
    }

    private static int Failed()
    {
        MessageBoxW(0, "未能完成更新或重新打开蜂桥，请从开始菜单打开蜂桥，或前往 GitHub 发行页手动安装。", "蜂桥更新", 0x30);
        return 1;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int MessageBoxW(nint window, string text, string caption, uint type);
}
