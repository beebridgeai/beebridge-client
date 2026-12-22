using System.ComponentModel;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using BeeBridge.Core;

namespace BeeBridge.Platform;

/// <summary>Stores credentials for the current Windows user and one installation channel.</summary>
[SupportedOSPlatform("windows")]
public sealed class CredentialManager : ISecretStore
{
    private const int NotFound = 1168;
    private const int MaximumBlobSize = 2560;
    private const uint GenericCredential = 1;
    private const uint PersistOnThisMachine = 2;
    private static readonly UTF8Encoding Utf8 = new(false, true);
    private readonly string prefix;

    public CredentialManager(string channel) : this(channel, "BeeBridge/Windows/v1") { }

    internal CredentialManager(string channel, string application)
    {
        if (channel is not ("preview" or "release"))
            throw new ArgumentException("未知的蜂桥发行渠道。", nameof(channel));
        using var identity = WindowsIdentity.GetCurrent();
        var sid = identity.User ?? throw new InvalidOperationException("无法确定当前 Windows 用户。");
        prefix = $"{application}/{channel}/{sid.Value}/";
    }

    public string? Read(string name)
    {
        if (!CredRead(Target(name), GenericCredential, 0, out var pointer))
        {
            int error = Marshal.GetLastPInvokeError();
            if (error == NotFound) return null;
            throw Failure(error);
        }
        try
        {
            var credential = Marshal.PtrToStructure<NativeCredential>(pointer);
            if (credential.Type != GenericCredential || credential.BlobSize > MaximumBlobSize ||
                credential.BlobSize != 0 && credential.Blob == IntPtr.Zero)
                throw new IOException("Windows 凭据内容无效。");
            var bytes = new byte[credential.BlobSize];
            try
            {
                if (bytes.Length != 0) Marshal.Copy(credential.Blob, bytes, 0, bytes.Length);
                return Utf8.GetString(bytes);
            }
            catch (DecoderFallbackException)
            {
                throw new IOException("Windows 凭据内容无效。");
            }
            finally
            {
                CryptographicOperations.ZeroMemory(bytes);
                if (bytes.Length != 0) Marshal.Copy(bytes, 0, credential.Blob, bytes.Length);
            }
        }
        finally { CredFree(pointer); }
    }

    public void Write(string name, string value)
    {
        string target = Target(name);
        ArgumentNullException.ThrowIfNull(value);
        int size;
        try { size = Utf8.GetByteCount(value); }
        catch (EncoderFallbackException) { throw new ArgumentException("凭据不是有效的 UTF-8 文本。", nameof(value)); }
        if (size > MaximumBlobSize)
            throw new ArgumentException("凭据超过 Windows 凭据管理器的长度限制。", nameof(value));
        byte[] bytes = Utf8.GetBytes(value);
        IntPtr blob = IntPtr.Zero;
        try
        {
            if (size != 0)
            {
                blob = Marshal.AllocHGlobal(size);
                Marshal.Copy(bytes, 0, blob, size);
            }
            var credential = new NativeCredential
            {
                Type = GenericCredential,
                TargetName = target,
                BlobSize = (uint)size,
                Blob = blob,
                Persist = PersistOnThisMachine
            };
            if (!CredWrite(ref credential, 0)) throw Failure(Marshal.GetLastPInvokeError());
        }
        finally
        {
            CryptographicOperations.ZeroMemory(bytes);
            if (blob != IntPtr.Zero)
            {
                Marshal.Copy(bytes, 0, blob, size);
                Marshal.FreeHGlobal(blob);
            }
        }
    }

    public void Delete(string name) => DeleteTarget(Target(name));

    /// <summary>Clear only the selected model keys saved for one account grant.</summary>
    public void DeletePrefix(string prefix)
    {
        ArgumentNullException.ThrowIfNull(prefix);
        var parts = prefix.Split('/');
        if (parts is not ["account", "model", var account, var grant, ""] ||
            !long.TryParse(account, NumberStyles.None, CultureInfo.InvariantCulture, out long id) || id <= 0 ||
            id.ToString(CultureInfo.InvariantCulture) != account ||
            !Guid.TryParseExact(grant, "D", out Guid uuid) || uuid == Guid.Empty || uuid.ToString("D") != grant)
            throw new ArgumentException("模型缓存清理需要完整的账户和授权标识。", nameof(prefix));
        DeleteMatching(prefix, static _ => true);
    }

    /// <summary>Deletes this channel's account secrets and route keys absent from the supplied references.</summary>
    public void CleanupForUninstall(IReadOnlyCollection<Guid> referencedBindings)
    {
        ArgumentNullException.ThrowIfNull(referencedBindings);
        var retained = new HashSet<Guid>(referencedBindings);
        DeleteMatching("", name => name.StartsWith("account/", StringComparison.OrdinalIgnoreCase) ||
            IsRouteEntry("route/", name) || IsRouteEntry("route-meta/", name));

        bool IsRouteEntry(string folder, string name) => name.StartsWith(folder, StringComparison.OrdinalIgnoreCase) &&
            Guid.TryParseExact(name[folder.Length..], "D", out var id) && !retained.Contains(id);
    }

    private void DeleteMatching(string relativePrefix, Func<string, bool> matches)
    {
        string targetPrefix = prefix + relativePrefix;
        if (!CredEnumerate(targetPrefix + "*", 0, out int count, out var pointer))
        {
            int error = Marshal.GetLastPInvokeError();
            if (error == NotFound) return;
            throw Failure(error);
        }
        try
        {
            for (int i = 0; i < count; i++)
            {
                var credential = Marshal.PtrToStructure<NativeCredential>(Marshal.ReadIntPtr(pointer, i * IntPtr.Size));
                string? target = credential.TargetName;
                if (credential.Type == GenericCredential && target is not null &&
                    target.StartsWith(targetPrefix, StringComparison.OrdinalIgnoreCase) && matches(target[prefix.Length..]))
                    DeleteTarget(target);
            }
        }
        finally { CredFree(pointer); }
    }

    private string Target(string name)
    {
        ArgumentNullException.ThrowIfNull(name);
        if (name.Length is 0 or > 512 || name.Split('/').Any(part => part is "" or "." or ".." ||
            part.Any(c => !char.IsAsciiLetterOrDigit(c) && c is not ('.' or '-' or '_'))))
            throw new ArgumentException("本地凭据名称无效。", nameof(name));
        if (name.StartsWith("route/", StringComparison.OrdinalIgnoreCase) &&
            (!Guid.TryParseExact(name[6..], "D", out var id) || name != $"route/{id:D}"))
            throw new ArgumentException("工具绑定需要小写 UUID。", nameof(name));
        return prefix + name.ToLowerInvariant();
    }

    private static void DeleteTarget(string target)
    {
        if (CredDelete(target, GenericCredential, 0)) return;
        int error = Marshal.GetLastPInvokeError();
        if (error != NotFound) throw Failure(error);
    }

    private static Win32Exception Failure(int error) => new(error, "无法访问 Windows 凭据管理器。");

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NativeCredential
    {
        public uint Flags;
        public uint Type;
        public string? TargetName;
        public string? Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint BlobSize;
        public IntPtr Blob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public string? TargetAlias;
        public string? UserName;
    }

    [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredRead(string target, uint type, uint flags, out IntPtr credential);

    [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredWrite(ref NativeCredential credential, uint flags);

    [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredDelete(string target, uint type, uint flags);

    [DllImport("advapi32.dll", EntryPoint = "CredEnumerateW", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredEnumerate(string filter, uint flags, out int count, out IntPtr credentials);

    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr buffer);
}
