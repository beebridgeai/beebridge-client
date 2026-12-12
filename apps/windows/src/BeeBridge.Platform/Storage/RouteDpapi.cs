using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Text;

namespace BeeBridge.Platform;

[SupportedOSPlatform("windows")]
internal static class RouteDpapi
{
    private const uint UiForbidden = 1;

    internal static byte[] Protect(byte[] bytes, string context) => Transform(bytes, context, protect: true);
    internal static byte[] Unprotect(byte[] bytes, string context) => Transform(bytes, context, protect: false);

    private static byte[] Transform(byte[] bytes, string scopeContext, bool protect)
    {
        var entropy = Encoding.UTF8.GetBytes("BeeBridge.Windows.RouteJournal.v1/" + scopeContext);
        var inputPin = GCHandle.Alloc(bytes, GCHandleType.Pinned);
        var entropyPin = GCHandle.Alloc(entropy, GCHandleType.Pinned);
        var input = new DataBlob(bytes.Length, inputPin.AddrOfPinnedObject());
        var context = new DataBlob(entropy.Length, entropyPin.AddrOfPinnedObject());
        DataBlob output = default;
        try
        {
            bool success = protect
                ? CryptProtectData(ref input, IntPtr.Zero, ref context, IntPtr.Zero, IntPtr.Zero, UiForbidden, out output)
                : CryptUnprotectData(ref input, IntPtr.Zero, ref context, IntPtr.Zero, IntPtr.Zero, UiForbidden, out output);
            if (!success)
            {
                int error = Marshal.GetLastPInvokeError();
                throw new CryptographicException("无法使用当前 Windows 用户打开或保存配置恢复记录。", new Win32Exception(error));
            }
            if (output.Data == IntPtr.Zero || output.Size <= 0)
                throw new CryptographicException("配置恢复记录无法解密或为空。");
            byte[] result = new byte[output.Size];
            Marshal.Copy(output.Data, result, 0, result.Length);
            return result;
        }
        finally
        {
            if (output.Data != IntPtr.Zero)
            {
                if (!protect)
                {
                    // Bound the managed scratch buffer used to clear the returned plaintext.
                    var zeros = new byte[4096];
                    for (int offset = 0; offset < output.Size; offset += zeros.Length)
                        Marshal.Copy(zeros, 0, IntPtr.Add(output.Data, offset), Math.Min(zeros.Length, output.Size - offset));
                }
                LocalFree(output.Data);
            }
            entropyPin.Free();
            inputPin.Free();
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct DataBlob(int size, IntPtr data)
    {
        public readonly int Size = size;
        public readonly IntPtr Data = data;
    }

    [DllImport("crypt32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptProtectData(ref DataBlob input, IntPtr description, ref DataBlob entropy,
        IntPtr reserved, IntPtr prompt, uint flags, out DataBlob output);

    [DllImport("crypt32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptUnprotectData(ref DataBlob input, IntPtr description, ref DataBlob entropy,
        IntPtr reserved, IntPtr prompt, uint flags, out DataBlob output);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern IntPtr LocalFree(IntPtr pointer);
}
