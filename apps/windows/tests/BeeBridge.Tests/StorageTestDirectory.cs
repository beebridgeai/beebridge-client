using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

namespace BeeBridge.Tests;

internal static class StorageTestDirectory
{
    internal static string Create(string prefix)
    {
        if (!OperatingSystem.IsWindows())
        {
            string path = Directory.CreateTempSubdirectory(prefix).FullName;
            return OperatingSystem.IsMacOS() && path.StartsWith("/var/", StringComparison.Ordinal) ? "/private" + path : path;
        }

        using var identity = WindowsIdentity.GetCurrent();
        var user = identity.User ?? throw new InvalidOperationException("A Windows user SID is required for this fixture.");
        var security = new DirectorySecurity();
        security.SetOwner(user);
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.AddAccessRule(new FileSystemAccessRule(user, FileSystemRights.FullControl,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (!Path.IsPathFullyQualified(local)) throw new DirectoryNotFoundException("Missing Windows LocalAppData.");
        var directory = new DirectoryInfo(Path.Combine(local, prefix + Guid.NewGuid().ToString("N")));
        directory.Create(security);
        return directory.FullName;
    }

    [SupportedOSPlatform("windows")]
    internal static void WithUserAsFileOwner(Action test)
    {
        using var identity = WindowsIdentity.GetCurrent(TokenAccessLevels.Query | TokenAccessLevels.Duplicate);
        var user = identity.User ?? throw new InvalidOperationException("A Windows user SID is required for this fixture.");
        if (identity.Owner == user)
        {
            test();
            return;
        }

        // NTFS inherits access rules, but takes a new object's owner from the creator's token.
        // Hosted elevated runners can default to Administrators. Change only a private copy
        // of this user's token so normal File/Directory APIs also create user-owned children.
        const int securityImpersonation = 2, tokenImpersonation = 2, tokenOwner = 4;
        if (!DuplicateTokenEx(identity.AccessToken, TokenAccessLevels.Query | TokenAccessLevels.Duplicate |
            TokenAccessLevels.Impersonate | TokenAccessLevels.AdjustDefault, IntPtr.Zero, securityImpersonation,
            tokenImpersonation, out var token)) throw new Win32Exception(Marshal.GetLastPInvokeError());
        using (token)
        {
            var sid = new byte[user.BinaryLength];
            user.GetBinaryForm(sid, 0);
            var pin = GCHandle.Alloc(sid, GCHandleType.Pinned);
            try
            {
                IntPtr owner = pin.AddrOfPinnedObject();
                if (!SetTokenInformation(token, tokenOwner, ref owner, IntPtr.Size))
                    throw new Win32Exception(Marshal.GetLastPInvokeError());
            }
            finally { pin.Free(); }
            WindowsIdentity.RunImpersonated(token, test);
        }
    }

    [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DuplicateTokenEx(SafeAccessTokenHandle existing, TokenAccessLevels access, IntPtr attributes,
        int level, int type, out SafeAccessTokenHandle token);

    [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetTokenInformation(SafeAccessTokenHandle token, int informationClass, ref IntPtr owner, int length);
}
