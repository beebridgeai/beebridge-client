using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;

namespace BeeBridge.Platform;

public static class Authenticode
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct FileInfo
    {
        public uint Size;
        public IntPtr Path;
        public IntPtr File;
        public IntPtr KnownSubject;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct TrustData
    {
        public uint Size;
        public IntPtr PolicyCallback, SipClient;
        public uint UiChoice, Revocation, UnionChoice;
        public IntPtr FileInfo;
        public uint StateAction;
        public IntPtr State, Url;
        public uint ProviderFlags, UiContext;
        public IntPtr SignatureSettings;
    }

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern int WinVerifyTrust(IntPtr window, [In] ref Guid action, ref TrustData data);

    public static X509Certificate2 Signer(string path)
    {
        // CertificateLoader reads certificate files; this API extracts an embedded PE signer.
#pragma warning disable SYSLIB0057
        using var certificate = X509Certificate.CreateFromSignedFile(path);
#pragma warning restore SYSLIB0057
        return X509CertificateLoader.LoadCertificate(certificate.GetRawCertData());
    }

    public static bool IsTrusted(string path)
    {
        var action = new Guid("00AAC56B-CD44-11D0-8CC2-00C04FC295EE"); // WINTRUST_ACTION_GENERIC_VERIFY_V2
        var name = Marshal.StringToCoTaskMemUni(path);
        var file = Marshal.AllocHGlobal(Marshal.SizeOf<FileInfo>());
        try
        {
            Marshal.StructureToPtr(new FileInfo { Size = (uint)Marshal.SizeOf<FileInfo>(), Path = name }, file, false);
            var data = new TrustData
            {
                Size = (uint)Marshal.SizeOf<TrustData>(), UiChoice = 2, UnionChoice = 1,
                FileInfo = file, StateAction = 1, ProviderFlags = 0x1000 // cache-only; never block UI on revocation downloads
            };
            try { return WinVerifyTrust(new IntPtr(-1), ref action, ref data) == 0; }
            finally { data.StateAction = 2; WinVerifyTrust(new IntPtr(-1), ref action, ref data); }
        }
        finally { Marshal.FreeHGlobal(file); Marshal.FreeCoTaskMem(name); }
    }
}
