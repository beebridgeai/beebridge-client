using System.ComponentModel;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Cryptography;
using System.Text;
using BeeBridge.Platform;

namespace BeeBridge.Credential;

internal static class Program
{
    private const int StdOutputHandle = -11;
    private const uint FileTypePipe = 3;
    private const uint NamedPipeDevice = 0x11;
    private const int FileFsDeviceInformation = 4;

    private static int Main(string[] args)
    {
        if (OperatingSystem.IsWindows() && args is ["--apply-verified-update", var parent, var version])
            return VerifiedUpdate.Run(parent, version);
        if (args.Length != 3 || args[0] != "credential" || args[1] != "--id" ||
            !Guid.TryParseExact(args[2], "D", out var id) || args[2] != id.ToString("D") ||
            !OperatingSystem.IsWindows()) return 64;
        IntPtr stdout = GetStdHandle(StdOutputHandle);
        if (stdout == IntPtr.Zero || stdout == new IntPtr(-1) || GetFileType(stdout) != FileTypePipe ||
            !IsNamedPipe(stdout)) return 64;

        try
        {
            string? channel = typeof(Program).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
                .SingleOrDefault(attribute => attribute.Key == "BeeBridge.Channel")?.Value;
            string? key = new CredentialManager(string.IsNullOrEmpty(channel) ? "preview" : channel).Read($"route/{id:D}");
            if (key is null || key.Length is < 8 or > 2560 || key.Any(c => c is < '!' or > '~'))
                return Unavailable();

            byte[] output = new byte[key.Length + 1];
            try
            {
                Encoding.ASCII.GetBytes(key.AsSpan(), output);
                output[^1] = (byte)'\n';
                return WriteFile(stdout, output, (uint)output.Length, out uint written, IntPtr.Zero) &&
                    written == output.Length ? 0 : 1;
            }
            finally { CryptographicOperations.ZeroMemory(output); }
        }
        catch (Exception error) when (error is Win32Exception or IOException or ArgumentException or InvalidOperationException or SecurityException)
        {
            return Unavailable();
        }
    }

    private static int Unavailable()
    {
        try { Console.Error.WriteLine("蜂桥绑定凭据不可用。"); }
        catch (IOException) { }
        return 1;
    }

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern IntPtr GetStdHandle(int handle);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern uint GetFileType(IntPtr handle);

    private static bool IsNamedPipe(IntPtr handle)
    {
        if (GetNamedPipeInfo(handle, out _, out _, out _, out _)) return true;
        // A normal anonymous-pipe writer may lack FILE_READ_ATTRIBUTES. Query the device type
        // to accept NPFS writers while excluding other devices reported as FILE_TYPE_PIPE.
        int status = NtQueryVolumeInformationFile(handle, out _, out var info, 8, FileFsDeviceInformation);
        return status == 0 && info.Type == NamedPipeDevice;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IoStatus
    {
        public IntPtr Status;
        public UIntPtr Information;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DeviceInformation
    {
        public uint Type;
        public uint Characteristics;
    }

    [DllImport("kernel32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetNamedPipeInfo(IntPtr handle, out uint flags, out uint outputBuffer,
        out uint inputBuffer, out uint maxInstances);

    [DllImport("ntdll.dll", ExactSpelling = true)]
    private static extern int NtQueryVolumeInformationFile(IntPtr handle, out IoStatus status,
        out DeviceInformation information, uint length, int informationClass);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WriteFile(IntPtr handle, byte[] bytes, uint size, out uint written, IntPtr overlapped);
}
