using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
using static BeeBridge.Platform.RouteTransaction;

namespace BeeBridge.Platform;

[SupportedOSPlatform("windows")]
internal sealed class WindowsRouteFiles : IDisposable
{
    private const uint ReadData = 1;
    private const uint ListDirectory = 1;
    private const uint TraverseDirectory = 0x20;
    private const uint ReadAttributes = 0x80;
    private const uint DeleteAccess = 0x10000;
    private const uint ReadControl = 0x20000;
    private const uint WriteDac = 0x40000;
    private const uint WriteOwner = 0x80000;
    private const uint Synchronize = 0x100000;
    private const uint GenericWrite = 0x40000000;
    private const uint ShareRead = 1;
    private const uint ShareWrite = 2;
    private const uint ShareDelete = 4;
    private const uint Open = 1;
    private const uint Create = 2;
    private const uint OpenIf = 3;
    private const uint DirectoryOption = 1;
    private const uint WriteThrough = 2;
    private const uint FileOption = 0x40;
    private const uint DirectoryAccess = TraverseDirectory | ReadAttributes | ReadControl | Synchronize;
    private const uint FileAccess = ReadData | ReadAttributes | ReadControl | Synchronize;
    private const int ErrorNotFound = 2;
    private const int FollowedReparsePoint = unchecked((int)0xC000050B);
    private const int ErrorPathNotFound = 3;
    private const int ErrorSharingViolation = 32;
    private const int ErrorAlreadyExists = 183;
    private const uint OwnerInformation = 1;
    private const uint DaclInformation = 4;
    private const uint UnprotectDacl = 0x20000000;
    private const ControlFlags DaclInheritance = ControlFlags.DiscretionaryAclProtected |
        ControlFlags.DiscretionaryAclAutoInherited | ControlFlags.DiscretionaryAclAutoInheritRequired;
    private const uint ReadOnlyAttribute = 1;
    private const uint DirectoryAttribute = 0x10;
    private const uint DeviceAttribute = 0x40;
    private const uint ReparseAttribute = 0x400;
    private const int UnsafeRights = (int)(GenericWrite | DeleteAccess | WriteDac) |
        0x10000000 | (int)WriteOwner | 0x156; // GENERIC_ALL, WRITE_OWNER and file write/delete-child rights.
    private static readonly SecurityIdentifier SystemSid = new(WellKnownSidType.LocalSystemSid, null);
    private static readonly SecurityIdentifier AdministratorsSid = new(WellKnownSidType.BuiltinAdministratorsSid, null);
    private static readonly Lazy<SecurityIdentifier> ClaudeSid = new(() =>
    {
        int result = DeriveAppContainerSidFromAppContainerName(ClaudeGatewayFiles.ClaudePackage, out var sid);
        if (result != 0) throw UnsafePath();
        try { return new SecurityIdentifier(sid); }
        finally { FreeSid(sid); }
    });
    private static readonly SecurityIdentifier TrustedInstallerSid = new("S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464");

    private readonly string root;
    private readonly SecurityIdentifier user;
    private readonly string? administratorProfile;
    private readonly DirectoryChain? journalDirectory;
    private readonly SafeFileHandle? journalLock;
    internal byte[] PrivateSecurity { get; }

    internal WindowsRouteFiles(string root, bool createRoot)
    {
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        this.root = root;
        using var identity = WindowsIdentity.GetCurrent();
        user = identity.User ?? throw new UnauthorizedAccessException("无法确定当前 Windows 用户。");
        // Windows can use the Administrators group as the default owner for an elevated account.
        var profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (identity.Owner == AdministratorsSid && Path.IsPathFullyQualified(profile))
            administratorProfile = Path.TrimEndingDirectorySeparator(profile) + Path.DirectorySeparatorChar;
        PrivateSecurity = Descriptor(new RawSecurityDescriptor($"O:{user}D:P(A;;FA;;;{user})"));
        journalDirectory = OpenDirectories(root, create: createRoot, journal: true);
        if (journalDirectory is null) return;
        try
        {
            journalLock = OpenRelative(journalDirectory.Handle, ".beebridge-lock", FileAccess | GenericWrite,
                0, createRoot ? OpenIf : Open, FileOption, createRoot ? PrivateSecurity : null, allowMissing: !createRoot);
            if (journalLock is null)
            {
                if (JournalNames().Length != 0) throw new IOException("配置恢复目录缺少锁文件。");
                journalDirectory.Dispose();
                journalDirectory = null;
                return;
            }
            _ = CheckFile(journalLock, isJournal: true);
        }
        catch
        {
            journalLock?.Dispose();
            journalDirectory?.Dispose();
            throw;
        }
    }

    internal static string Normalize(string path)
    {
        ArgumentNullException.ThrowIfNull(path);
        // Accept ordinary local drive paths only. NT, UNC and alternate stream syntax have different identity rules.
        if (path.Length < 4 || !char.IsAsciiLetter(path[0]) || path[1] != ':' || path[2] is not ('\\' or '/') ||
            path.Length >= 32760 || path[3..].IndexOfAny([':', '"', '<', '>', '|', '?', '*']) >= 0 || path.Any(char.IsControl))
            throw new ArgumentException("请选择有效的本机 Windows 完整路径。", nameof(path));
        foreach (string name in path[3..].Replace('/', '\\').Split('\\', StringSplitOptions.RemoveEmptyEntries))
        {
            string stem = name.Split('.')[0].TrimEnd();
            int tilde = stem.LastIndexOf('~');
            bool shortAlias = name.Length <= 12 && stem.Length <= 8 && tilde >= 0 &&
                tilde + 1 < stem.Length && stem[(tilde + 1)..].All(char.IsAsciiDigit);
            if (name.EndsWith('.') || name.EndsWith(' ') || shortAlias ||
                stem.Equals("CON", StringComparison.OrdinalIgnoreCase) || stem.Equals("PRN", StringComparison.OrdinalIgnoreCase) ||
                stem.Equals("AUX", StringComparison.OrdinalIgnoreCase) || stem.Equals("NUL", StringComparison.OrdinalIgnoreCase) ||
                stem.Equals("CONIN$", StringComparison.OrdinalIgnoreCase) || stem.Equals("CONOUT$", StringComparison.OrdinalIgnoreCase) ||
                stem.Length == 4 && (stem.StartsWith("COM", StringComparison.OrdinalIgnoreCase) ||
                    stem.StartsWith("LPT", StringComparison.OrdinalIgnoreCase)) && (char.IsAsciiDigit(stem[3]) || "¹²³".Contains(stem[3])))
                throw new ArgumentException("Windows 配置路径包含不支持的名称。", nameof(path));
        }
        string full = Path.GetFullPath(path).Replace('/', '\\').TrimEnd('\\');
        if (full.Length < 4) throw new ArgumentException("请选择有效的本机 Windows 完整路径。", nameof(path));
        return char.ToUpperInvariant(full[0]) + full[1..];
    }

    internal string[] JournalNames() => journalDirectory is null
        ? [] : Directory.EnumerateFiles(root, "*.journal").Select(Path.GetFileName).OfType<string>().ToArray();

    internal Snapshot Read(string path, int maximum, bool isJournal = false)
    {
        var directory = OpenParent(path, isJournal);
        try { return ReadAt(directory, Path.GetFileName(path), maximum, isJournal); }
        finally { if (!isJournal) directory?.Dispose(); }
    }

    internal void Compare(string path, Snapshot expected, int maximum) => Match(Read(path, maximum), expected);

    internal Snapshot Publish(string path, Snapshot expected, FileVersion desired, string stage, int maximum,
        Action? staged = null, Action? published = null, bool isJournal = false)
    {
        var directory = OpenParent(path, isJournal) ?? throw new RouteConflictException();
        string target = Path.GetFileName(path);
        try
        {
            bool replacing = expected.File is not null;
            FileId? publishedId = null;
            if (desired.Bytes is null)
            {
                staged?.Invoke();
                using (var file = OpenTarget(directory, target, mutate: true))
                {
                    Match(ReadHandle(directory, file, maximum, isJournal), expected);
                    if (file is not null)
                    {
                        CheckNamedTarget(directory, target, expected.File);
                        Delete(file);
                    }
                }
                published?.Invoke();
            }
            else
            {
                var privateStage = PrivateSecurity;
                if (directory.AllowAdminOwner && new RawSecurityDescriptor(desired.Security!, 0).Owner == AdministratorsSid)
                {
                    // Preserve the original owner on replacement. Only the current user can read staged data.
                    privateStage = Descriptor(new RawSecurityDescriptor($"O:{AdministratorsSid}D:P(A;;FA;;;{user})"));
                }
                using var stageFile = OpenRelative(directory.Handle, stage, FileAccess | GenericWrite | DeleteAccess | WriteDac,
                    ShareRead | ShareWrite | ShareDelete, Create, FileOption | WriteThrough, privateStage)!;
                bool moved = false;
                try
                {
                    _ = CheckFile(stageFile, isJournal: true, directory.AllowAdminOwner);
                    RandomAccess.Write(stageFile, desired.Bytes, 0);
                    RandomAccess.FlushToDisk(stageFile);
                    staged?.Invoke();
                    // Keep the observed destination open without FILE_SHARE_WRITE until after the rename.
                    using (var file = OpenTarget(directory, target, mutate: true))
                    {
                        Match(ReadHandle(directory, file, maximum, isJournal), expected);
                        // The staged file stays private until the version checks have passed.
                        if (!SameSecurity(privateStage, desired.Security)) SetDacl(stageFile, desired.Security!, directory.AllowAdminOwner);
                        if (!SameSecurity(CheckFile(stageFile, isJournal, directory.AllowAdminOwner).Security, desired.Security))
                            throw new RouteConflictException("配置文件的访问权限已发生变化。");
                        publishedId = Id(GetInfo(stageFile));
                        CheckNamedTarget(directory, stage, publishedId, isStage: true);
                        CheckNamedTarget(directory, target, expected.File);
                        Rename(stageFile, target, replacing);
                        moved = true;
                    }
                    published?.Invoke();
                    RandomAccess.FlushToDisk(stageFile);
                }
                finally { if (!moved) TryDelete(stageFile); }
            }
            var readback = ReadAt(directory, target, maximum, isJournal);
            if (readback.File != publishedId || !SameVersion(readback.Version, desired))
                throw new RouteConflictException("配置写入后的核对失败，恢复记录仍保留。");
            return readback;
        }
        finally { if (!isJournal) directory.Dispose(); }
    }

    internal void CleanStage(string path, FileId parent, string name)
    {
        using var directory = OpenParent(path, isJournal: false, allowMissing: true);
        if (directory is not null && directory.Id == parent) DeleteStage(directory, name, isJournal: false);
    }

    internal void CleanJournalStage(string name)
    {
        if (journalDirectory is not null) DeleteStage(journalDirectory, name, isJournal: true);
    }

    private void DeleteStage(DirectoryChain directory, string name, bool isJournal)
    {
        using var file = OpenTarget(directory, name, mutate: true);
        if (file is null) return;
        _ = CheckFile(file, isJournal, directory.AllowAdminOwner);
        CheckNamedTarget(directory, name, Id(GetInfo(file)));
        Delete(file);
    }

    private DirectoryChain? OpenParent(string path, bool isJournal, bool allowMissing = false)
    {
        if (isJournal) return journalDirectory;
        string parent = Path.GetDirectoryName(path)!;
        bool allowAdminOwner = administratorProfile is not null &&
            parent.StartsWith(administratorProfile, StringComparison.OrdinalIgnoreCase) &&
            (Path.GetFileName(path).Equals("config.toml", StringComparison.OrdinalIgnoreCase) ||
                IsClaudeLibrary(parent) && (Path.GetFileName(path) == ClaudeGatewayFiles.MetadataName ||
                    Path.GetExtension(path) == ".json" && Guid.TryParseExact(Path.GetFileNameWithoutExtension(path), "D", out _)));
        return OpenDirectories(parent, create: false, journal: false, allowMissing, allowAdminOwner);
    }

    private static bool IsClaudeLibrary(string parent)
    {
        var folders = new ClaudeGatewayFiles(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData));
        return parent.Equals(folders.Library(ClaudeLibraryLocation.Local), StringComparison.OrdinalIgnoreCase) ||
            parent.Equals(folders.Library(ClaudeLibraryLocation.PackagedLocal), StringComparison.OrdinalIgnoreCase);
    }

    internal void CreateConfigDirectory(string directory)
    {
        using var chain = OpenDirectories(directory, create: true, journal: false,
            allowAdminOwner: administratorProfile is not null && directory.StartsWith(administratorProfile, StringComparison.OrdinalIgnoreCase)
                && IsClaudeLibrary(directory));
    }

    internal static SecurityIdentifier? ClaudeCacheWriter(string path, string localAppData, int remaining)
    {
        // Only the package's own LocalCache and its descendants may grant write access to this SID.
        if (remaining > 3 || !Path.IsPathFullyQualified(localAppData)) return null;
        string library = new ClaudeGatewayFiles(localAppData, "").Library(ClaudeLibraryLocation.PackagedLocal);
        return path.Equals(library, StringComparison.OrdinalIgnoreCase) ? ClaudeSid.Value : null;
    }

    private DirectoryChain? OpenDirectories(string path, bool create, bool journal, bool allowMissing = false, bool allowAdminOwner = false)
    {
        string volume = Path.GetPathRoot(path)!;
        if (GetDriveType(volume) != 3) throw UnsafePath(); // DRIVE_FIXED
        var drive = CreateFile(volume, DirectoryAccess, ShareRead | ShareWrite, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero);
        if (drive.IsInvalid)
        {
            int error = Marshal.GetLastPInvokeError();
            drive.Dispose();
            throw Failure(error);
        }
        var chain = new DirectoryChain(drive, allowAdminOwner);
        try
        {
            _ = CheckDirectory(drive, requireOwner: false, strict: false, isAncestor: true, volumeRoot: true);
            var parts = path[volume.Length..].Split('\\', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length == 0) throw UnsafePath();
            for (int i = 0; i < parts.Length; i++)
            {
                bool leaf = i == parts.Length - 1;
                var next = OpenRelative(chain.Handle, parts[i], DirectoryAccess | (leaf && journal ? ListDirectory : 0),
                    ShareRead | ShareWrite, Open, DirectoryOption, null, allowMissing: true);
                if (next is null)
                {
                    if (!create)
                    {
                        if (!journal && !allowMissing) throw new DirectoryNotFoundException("配置文件的上级目录不存在。");
                        chain.Dispose();
                        return null;
                    }
                    next = OpenRelative(chain.Handle, parts[i], DirectoryAccess | (leaf ? ListDirectory : 0),
                        ShareRead | ShareWrite, OpenIf, DirectoryOption, PrivateSecurity)!;
                }
                chain.Handles.Add(next);
                var writer = journal ? null : ClaudeCacheWriter(path, Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    parts.Length - i - 1);
                var info = CheckDirectory(next, requireOwner: leaf, strict: leaf && journal, isAncestor: !leaf, volumeRoot: false,
                    allowAdminOwner: leaf && allowAdminOwner, writer);
                chain.Id = Id(info);
            }
            return chain;
        }
        catch
        {
            chain.Dispose();
            throw;
        }
    }

    private Snapshot ReadAt(DirectoryChain? directory, string name, int maximum, bool isJournal)
    {
        using var file = directory is null ? null : OpenTarget(directory, name, mutate: false);
        return ReadHandle(directory, file, maximum, isJournal);
    }

    private Snapshot ReadHandle(DirectoryChain? directory, SafeFileHandle? file, int maximum, bool isJournal)
    {
        if (file is null) return new(directory?.Id ?? default, null, 0, 0, new(null, null));
        var (info, security) = CheckFile(file, isJournal, directory!.AllowAdminOwner);
        long size = RandomAccess.GetLength(file);
        if (size > maximum) throw new IOException("配置文件或恢复记录超过大小限制。");
        byte[] bytes = new byte[(int)size];
        int offset = 0;
        while (offset < bytes.Length)
        {
            int read = RandomAccess.Read(file, bytes.AsSpan(offset), offset);
            if (read == 0) throw new RouteConflictException();
            offset += read;
        }
        var end = GetInfo(file);
        if (end.WriteTime != info.WriteTime || RandomAccess.GetLength(file) != size) throw new RouteConflictException();
        return new(directory!.Id, Id(info), info.WriteTime, info.Attributes, new(bytes, security));
    }

    private static SafeFileHandle? OpenTarget(DirectoryChain directory, string name, bool mutate) =>
        OpenRelative(directory.Handle, name, FileAccess | (mutate ? DeleteAccess : 0), ShareRead | ShareDelete,
            Open, FileOption, null, allowMissing: true);

    private static void CheckNamedTarget(DirectoryChain directory, string name, FileId? expected, bool isStage = false)
    {
        // A stage is currently open for writing, so identify it with a metadata-only handle.
        using var named = isStage
            ? OpenRelative(directory.Handle, name, ReadAttributes | Synchronize, ShareRead | ShareWrite | ShareDelete, Open, FileOption, null, allowMissing: true)
            : OpenTarget(directory, name, mutate: false);
        if (named is null ? expected is not null : Id(GetInfo(named)) != expected) throw new RouteConflictException();
    }

    private (HandleInformation Info, byte[] Security) CheckFile(SafeFileHandle file, bool isJournal, bool allowAdminOwner = false)
    {
        var info = GetInfo(file);
        if ((info.Attributes & (DirectoryAttribute | DeviceAttribute | ReparseAttribute)) != 0 ||
            info.LinkCount != 1 || GetFileType(file) != 1) throw UnsafePath();
        if ((info.Attributes & ReadOnlyAttribute) != 0)
            throw new UnauthorizedAccessException("配置文件或恢复记录为只读。");
        var security = CheckSecurity(file, requireOwner: true, strict: isJournal, isAncestor: false, volumeRoot: false, allowAdminOwner);
        return (info, Descriptor(security));
    }

    private HandleInformation CheckDirectory(SafeFileHandle directory, bool requireOwner, bool strict, bool isAncestor, bool volumeRoot,
        bool allowAdminOwner = false, SecurityIdentifier? packageWriter = null)
    {
        var info = GetInfo(directory);
        if ((info.Attributes & (DirectoryAttribute | ReparseAttribute)) != DirectoryAttribute || GetFileType(directory) != 1)
            throw UnsafePath();
        if (!GetFileInformationByHandleEx(directory, 23, out uint caseSensitive, sizeof(uint))) // FileCaseSensitiveInfo
            throw Failure(Marshal.GetLastPInvokeError());
        if (caseSensitive != 0) throw UnsafePath();
        _ = CheckSecurity(directory, requireOwner, strict, isAncestor, volumeRoot, allowAdminOwner, packageWriter);
        return info;
    }

    private RawSecurityDescriptor CheckSecurity(SafeFileHandle file, bool requireOwner, bool strict, bool isAncestor, bool volumeRoot,
        bool allowAdminOwner, SecurityIdentifier? packageWriter = null)
    {
        uint result = GetSecurityInfo(file, 1, OwnerInformation | DaclInformation, out _, out _, out _, out _, out var descriptor);
        if (result != 0) throw Failure((int)result);
        try
        {
            var bytes = new byte[GetSecurityDescriptorLength(descriptor)];
            Marshal.Copy(descriptor, bytes, 0, bytes.Length);
            var security = new RawSecurityDescriptor(bytes, 0);
            if (requireOwner && security.Owner != user && !(allowAdminOwner && security.Owner == AdministratorsSid))
                throw new UnauthorizedAccessException("配置或恢复记录必须由当前 Windows 用户所有。");
            if (security.Owner is null || !Trusted(security.Owner))
                throw new UnauthorizedAccessException("配置路径的上级目录所有者不受信任。");
            if (security.DiscretionaryAcl is null || !security.ControlFlags.HasFlag(ControlFlags.DiscretionaryAclPresent))
                throw new UnauthorizedAccessException("配置路径缺少有效的访问控制列表。");
            foreach (GenericAce entry in security.DiscretionaryAcl)
            {
                if ((entry.AceFlags & AceFlags.InheritOnly) != 0) continue;
                if (entry is not QualifiedAce ace) throw UnsafePath();
                if (ace.AceQualifier == AceQualifier.AccessDenied) continue;
                if (ace is not CommonAce || ace.IsCallback || ace.AceQualifier != AceQualifier.AccessAllowed) throw UnsafePath();
                if (Trusted(ace.SecurityIdentifier) || ace.SecurityIdentifier == packageWriter) continue;
                // A pinned, trusted child cannot be replaced by rights that only add siblings.
                int rights = isAncestor ? UnsafeRights & ~6 : UnsafeRights;
                // Windows drive roots can grant Authenticated Users DELETE on the root itself.
                // The volume root cannot be deleted. DELETE_CHILD still applies to its entries.
                if (volumeRoot) rights &= ~(int)DeleteAccess;
                if (strict || (ace.AccessMask & rights) != 0) throw UnsafePath();
            }
            return security;
        }
        finally { LocalFree(descriptor); }
    }

    private bool Trusted(SecurityIdentifier sid) => sid == user || sid == SystemSid || sid == AdministratorsSid || sid == TrustedInstallerSid;

    internal bool CanAdoptCreatedCodexSecurity(byte[]? current, byte[]? recorded, bool legacy)
    {
        // Read has already validated the current owner and pinned directory. A new
        // file may inherit the profile ACL or carry equivalent explicit file ACEs.
        if (current is null || !SameSecurity(recorded, PrivateSecurity, legacy)) return false;
        var acl = new RawSecurityDescriptor(current, 0).DiscretionaryAcl;
        if (acl is not { Count: > 0 }) return false;
        const int fileRights = (int)FileSystemRights.FullControl | unchecked((int)0xf0000000); // Includes generic mappings.
        const int readOnly = (int)(FileSystemRights.ReadAndExecute | FileSystemRights.Synchronize);
        foreach (GenericAce entry in acl)
        {
            if (entry is not CommonAce { AceQualifier: AceQualifier.AccessAllowed, IsCallback: false } ace ||
                ace.AceFlags is not (AceFlags.None or AceFlags.Inherited) || (ace.AccessMask & ~fileRights) != 0)
                return false;
            if (ace.SecurityIdentifier == user || ace.SecurityIdentifier == SystemSid || ace.SecurityIdentifier == AdministratorsSid) continue;
            // A desktop rewrite can inherit a read-only rule from the user profile.
            if (!ace.IsInherited || (ace.AccessMask & ~readOnly) != 0) return false;
        }
        return true;
    }

    private static byte[] Descriptor(RawSecurityDescriptor security)
    {
        var bytes = new byte[security.BinaryLength];
        security.GetBinaryForm(bytes, 0);
        return bytes;
    }

    internal static bool SameSecurity(byte[]? current, byte[]? expected, bool allowExtraAutoInherited = false)
    {
        if (Equal(current, expected)) return true;
        if (current is null || expected is null) return false;
        var first = new RawSecurityDescriptor(current, 0);
        var second = new RawSecurityDescriptor(expected, 0);
        var differences = (first.ControlFlags ^ second.ControlFlags) & DaclInheritance;
        // SetSecurityInfo can add AI. Its presence never excuses an owner, ACE or protection change.
        if (allowExtraAutoInherited && differences == ControlFlags.DiscretionaryAclAutoInherited &&
            first.ControlFlags.HasFlag(ControlFlags.DiscretionaryAclAutoInherited)) differences = ControlFlags.None;
        if (first.Owner != second.Owner || differences != ControlFlags.None) return false;
        var firstAcl = first.DiscretionaryAcl;
        var secondAcl = second.DiscretionaryAcl;
        if (firstAcl is null || secondAcl is null || firstAcl.Revision != secondAcl.Revision || firstAcl.Count != secondAcl.Count)
            return false;
        for (int i = 0; i < firstAcl.Count; i++)
            if (!firstAcl[i].Equals(secondAcl[i])) return false;
        return true;
    }

    private void SetDacl(SafeFileHandle file, byte[] securityBytes, bool allowAdminOwner)
    {
        var desired = new RawSecurityDescriptor(securityBytes, 0);
        var acl = desired.DiscretionaryAcl;
        if (acl is null || !desired.ControlFlags.HasFlag(ControlFlags.DiscretionaryAclPresent)) throw UnsafePath();
        if (!desired.ControlFlags.HasFlag(ControlFlags.DiscretionaryAclProtected))
        {
            // Let Windows derive inherited ACEs from the staged file's current parent. A parent ACL
            // change must not resurrect obsolete inherited rights from a journal.
            var explicitRules = new RawAcl(acl.Revision, acl.Count);
            foreach (GenericAce ace in acl)
                if (!ace.AceFlags.HasFlag(AceFlags.Inherited)) explicitRules.InsertAce(explicitRules.Count, ace);
            byte[] bytes = new byte[explicitRules.BinaryLength];
            explicitRules.GetBinaryForm(bytes, 0);
            uint result = SetSecurityInfo(file, 1, DaclInformation | UnprotectDacl, IntPtr.Zero, IntPtr.Zero, bytes, IntPtr.Zero);
            if (result != 0) throw Failure((int)result);
            var inherited = CheckFile(file, isJournal: false, allowAdminOwner).Security;
            if (SameSecurity(inherited, securityBytes)) return;
            if (!SameSecurity(inherited, securityBytes, allowExtraAutoInherited: true))
                throw new RouteConflictException("上级目录当前继承的权限与配置恢复记录不符。");
        }
        // SetKernelObjectSecurity takes the complete descriptor, preserving inherited ACE markers
        // without opting a legacy DACL into auto-inheritance. On input AI also needs the request bit.
        if (desired.ControlFlags.HasFlag(ControlFlags.DiscretionaryAclAutoInherited))
            desired.SetFlags(desired.ControlFlags | ControlFlags.DiscretionaryAclAutoInheritRequired);
        if (!SetKernelObjectSecurity(file, DaclInformation, Descriptor(desired)))
            throw Failure(Marshal.GetLastPInvokeError());
    }

    internal static void Match(Snapshot current, Snapshot expected)
    {
        if (current.Parent != expected.Parent || current.File != expected.File || current.WriteTime != expected.WriteTime ||
            current.Attributes != expected.Attributes || !SameVersion(current.Version, expected.Version))
            throw new RouteConflictException();
    }

    private static HandleInformation GetInfo(SafeFileHandle handle) => GetFileInformationByHandle(handle, out var info)
        ? info : throw Failure(Marshal.GetLastPInvokeError());
    private static FileId Id(HandleInformation info) => new(info.VolumeSerial, ((ulong)info.IndexHigh << 32) | info.IndexLow);

    private static void Rename(SafeFileHandle source, string leaf, bool replace)
    {
        // A simple filename and a null RootDirectory rename within the staged file's directory.
        // The POSIX flag permits replacement while the verified destination is still open.
        int lengthOffset = Marshal.OffsetOf<RenameHeader>(nameof(RenameHeader.NameLength)).ToInt32();
        int nameOffset = lengthOffset + sizeof(int);
        byte[] name = System.Text.Encoding.Unicode.GetBytes(leaf);
        var buffer = new byte[Math.Max(Marshal.SizeOf<RenameHeader>(), nameOffset + name.Length + sizeof(char))];
        BitConverter.TryWriteBytes(buffer.AsSpan(), replace ? 3 : 0);
        BitConverter.TryWriteBytes(buffer.AsSpan(lengthOffset), name.Length);
        name.CopyTo(buffer, nameOffset);
        SetInformation(source, 65, buffer); // FileRenameInformationEx
    }

    private static void Delete(SafeFileHandle handle)
    {
        // DELETE | POSIX_SEMANTICS removes the directory entry without following another path.
        SetInformation(handle, 64, BitConverter.GetBytes(3)); // FileDispositionInformationEx
    }

    private static void TryDelete(SafeFileHandle handle)
    {
        try { Delete(handle); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static void SetInformation(SafeFileHandle handle, int informationClass, byte[] buffer)
    {
        int status = NtSetInformationFile(handle, out _, buffer, (uint)buffer.Length, informationClass);
        if (status < 0) throw Failure((int)RtlNtStatusToDosError(status));
    }

    private static SafeFileHandle? OpenRelative(SafeFileHandle parent, string leaf, uint access, uint share,
        uint disposition, uint options, byte[]? security, bool allowMissing = false)
    {
        // A single component opened relative to a pinned directory cannot escape through an ancestor reparse point.
        IntPtr characters = Marshal.StringToHGlobalUni(leaf);
        IntPtr name = Marshal.AllocHGlobal(Marshal.SizeOf<UnicodeString>());
        GCHandle securityPin = default;
        try
        {
            int length = checked(leaf.Length * sizeof(char));
            Marshal.StructureToPtr(new UnicodeString((ushort)length, (ushort)(length + sizeof(char)), characters), name, false);
            if (security is not null) securityPin = GCHandle.Alloc(security, GCHandleType.Pinned);
            var attributes = new ObjectAttributes
            {
                Length = Marshal.SizeOf<ObjectAttributes>(),
                Parent = parent.DangerousGetHandle(),
                Name = name,
                Attributes = 0x40 | 0x1000, // OBJ_CASE_INSENSITIVE | OBJ_DONT_REPARSE
                Security = securityPin.IsAllocated ? securityPin.AddrOfPinnedObject() : IntPtr.Zero
            };
            int status = NtCreateFile(out var handle, access, ref attributes, out _, IntPtr.Zero, 0, share, disposition,
                options | 0x20 | 0x00200000, IntPtr.Zero, 0); // FILE_SYNCHRONOUS_IO_NONALERT | FILE_OPEN_REPARSE_POINT
            if (status >= 0) return handle;
            handle?.Dispose();
            int error = (int)RtlNtStatusToDosError(status);
            if (allowMissing && error is ErrorNotFound or ErrorPathNotFound) return null;
            if (status == FollowedReparsePoint) throw UnsafePath();
            throw Failure(error);
        }
        finally
        {
            if (securityPin.IsAllocated) securityPin.Free();
            Marshal.FreeHGlobal(name);
            Marshal.FreeHGlobal(characters);
        }
    }

    private static UnauthorizedAccessException UnsafePath() => new("配置路径、文件所有者或访问权限不符合安全要求。");

    private static Exception Failure(int error) => error switch
    {
        5 or 267 or 1920 or 4390 or 4392 or 4393 or 4394 => UnsafePath(),
        ErrorSharingViolation => new IOException("配置或恢复记录正在使用，请关闭相关程序后重试。", new Win32Exception(error)),
        80 or ErrorAlreadyExists => new RouteConflictException(),
        _ => new IOException("无法安全访问配置文件或恢复记录。", new Win32Exception(error))
    };

    public void Dispose()
    {
        journalLock?.Dispose();
        journalDirectory?.Dispose();
    }

    private sealed class DirectoryChain(SafeFileHandle volume, bool allowAdminOwner) : IDisposable
    {
        internal bool AllowAdminOwner => allowAdminOwner;
        internal List<SafeFileHandle> Handles { get; } = [volume];
        internal SafeFileHandle Handle => Handles[^1];
        internal FileId Id { get; set; }
        public void Dispose()
        {
            for (int i = Handles.Count - 1; i >= 0; i--) Handles[i].Dispose();
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly struct UnicodeString(ushort length, ushort capacity, IntPtr text)
    {
        public readonly ushort Length = length;
        public readonly ushort Capacity = capacity;
        public readonly IntPtr Text = text;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ObjectAttributes
    {
        public int Length;
        public IntPtr Parent;
        public IntPtr Name;
        public uint Attributes;
        public IntPtr Security;
        public IntPtr SecurityQualityOfService;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IoStatus
    {
        public IntPtr Status;
        public UIntPtr Information;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RenameHeader
    {
        public uint Flags;
        public IntPtr Parent;
        public int NameLength;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct HandleInformation
    {
        public uint Attributes;
        public uint CreationLow, CreationHigh;
        public uint AccessLow, AccessHigh;
        public uint WriteLow, WriteHigh;
        public uint VolumeSerial;
        public uint SizeHigh, SizeLow;
        public uint LinkCount;
        public uint IndexHigh, IndexLow;
        public readonly ulong WriteTime => ((ulong)WriteHigh << 32) | WriteLow;
    }

    [DllImport("kernel32.dll", EntryPoint = "CreateFileW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr security,
        uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", EntryPoint = "GetDriveTypeW", CharSet = CharSet.Unicode)]
    private static extern uint GetDriveType(string path);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern uint GetFileType(SafeFileHandle file);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandle(SafeFileHandle file, out HandleInformation info);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int informationClass, out uint information, uint length);

    [DllImport("ntdll.dll", ExactSpelling = true)]
    private static extern int NtCreateFile(out SafeFileHandle file, uint access, ref ObjectAttributes attributes,
        out IoStatus status, IntPtr allocation, uint fileAttributes, uint share, uint disposition, uint options, IntPtr ea, uint eaLength);

    [DllImport("ntdll.dll", ExactSpelling = true)]
    private static extern int NtSetInformationFile(SafeFileHandle file, out IoStatus status, byte[] buffer, uint length, int informationClass);

    [DllImport("ntdll.dll", ExactSpelling = true)]
    private static extern uint RtlNtStatusToDosError(int status);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern uint GetSecurityInfo(SafeFileHandle file, uint type, uint information, out IntPtr owner,
        out IntPtr group, out IntPtr dacl, out IntPtr sacl, out IntPtr descriptor);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern uint SetSecurityInfo(SafeFileHandle file, uint type, uint information, IntPtr owner,
        IntPtr group, byte[] dacl, IntPtr sacl);

    [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetKernelObjectSecurity(SafeFileHandle file, uint information, byte[] descriptor);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern int GetSecurityDescriptorLength(IntPtr descriptor);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern IntPtr LocalFree(IntPtr pointer);

    [DllImport("userenv.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int DeriveAppContainerSidFromAppContainerName(string name, out IntPtr sid);

    [DllImport("advapi32.dll", ExactSpelling = true)]
    private static extern IntPtr FreeSid(IntPtr sid);
}
