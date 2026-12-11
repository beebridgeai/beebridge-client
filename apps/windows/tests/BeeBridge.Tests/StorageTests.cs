using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using BeeBridge.Platform;
using Xunit;

namespace BeeBridge.Tests;

public sealed class StorageTests
{
    private const string Scope = "storage-fixture";
    private static readonly byte[] Original = [0xEF, 0xBB, 0xBF, .. "[route]\r\n# original\r\n"u8];
    private static readonly byte[] Applied = "[route]\r\n# sk-synthetic-storage-fixture-key\r\n"u8.ToArray();

    [Fact]
    public void RejectsAmbiguousAndNonLocalPathsBeforeNativeAccess()
    {
        foreach (string path in new[] { "relative", @"C:relative", @"C:\", @"\\server\share\file", @"\\?\C:\file",
                     @"C:\file:stream", @"C:\path\AUX.txt", @"C:\path\.\file", @"C:\path\..\file", @"C:\path\file.",
                     @"C:\PROGRA~1\file" })
            Assert.Throws<ArgumentException>(() => new RouteTransaction(path));
    }

    [WindowsFact]
    public void RotationPreservesOriginalFilesAndDaclAcrossInstances() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        string originalDacl = Dacl(fixture.Main);
        fixture.Transaction.Apply(Scope, fixture.Edits());
        Assert.Equal(Applied, File.ReadAllBytes(fixture.Main));
        Assert.Empty(File.ReadAllBytes(fixture.Second));
        Assert.Equal(originalDacl, Dacl(fixture.Main));
        Assert.Equal(new[] { Scope }, fixture.Transaction.ActiveScopes());
        string journal = Assert.Single(Directory.GetFiles(fixture.JournalRoot, "*.journal"));
        Assert.DoesNotContain("sk-synthetic-storage-fixture-key", Encoding.UTF8.GetString(File.ReadAllBytes(journal)));

        byte[] rotated = "rotated fixture"u8.ToArray();
        fixture.Transaction.Apply(Scope, [new(fixture.Main, Applied, rotated)]);
        var preview = fixture.Transaction.PreviewRestore(Scope);
        var main = Assert.Single(preview, edit => edit.Path == fixture.Main);
        Assert.Equal(rotated, main.Expected);
        Assert.Equal(Original, main.Desired);
        fixture.Transaction.Restore(Scope, preview);
        Assert.Equal(Original, File.ReadAllBytes(fixture.Main));
        Assert.Equal(originalDacl, Dacl(fixture.Main));
        Assert.False(File.Exists(fixture.Second));
        Assert.Empty(fixture.Transaction.ActiveScopes());
        Assert.Empty(Directory.GetFiles(fixture.JournalRoot, "*.journal"));
    });

    [WindowsTheory]
    [InlineData(true)]
    [InlineData(false)]
    public void PreservesDaclWithExplicitAccessAndInheritedOrProtectedRules(bool protect) => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        var file = new FileInfo(fixture.Main);
        var acl = file.GetAccessControl();
        acl.SetAccessRuleProtection(protect, preserveInheritance: true);
        acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
            FileSystemRights.Read, AccessControlType.Allow));
        file.SetAccessControl(acl);
        var original = file.GetAccessControl(AccessControlSections.Access);
        Assert.Equal(protect, original.AreAccessRulesProtected);
        if (!protect)
        {
            var descriptor = new RawSecurityDescriptor(original.GetSecurityDescriptorBinaryForm(), 0);
            Assert.True(descriptor.ControlFlags.HasFlag(ControlFlags.DiscretionaryAclAutoInherited));
            Assert.Contains(descriptor.DiscretionaryAcl!.Cast<GenericAce>(), ace => ace.AceFlags.HasFlag(AceFlags.Inherited));
        }
        string sddl = original.GetSecurityDescriptorSddlForm(AccessControlSections.Access);
        fixture.Transaction.Apply(Scope, fixture.Edits());
        Assert.Equal(sddl, Dacl(fixture.Main));
        fixture.Transaction.Restore(Scope, fixture.Transaction.PreviewRestore(Scope));
        Assert.Equal(sddl, Dacl(fixture.Main));
    });

    [WindowsFact]
    public void LegacyJournalRestoresTheOriginalDaclAfterTheOldWriterAddedAutoInheritance() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        string originalDacl = Dacl(fixture.Main);
        fixture.Transaction.Apply(Scope, fixture.Edits());
        var file = new FileInfo(fixture.Main);
        var security = file.GetAccessControl();
        var explicitRule = new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null),
            FileSystemRights.Read, AccessControlType.Allow);
        security.AddAccessRule(explicitRule);
        file.SetAccessControl(security);
        security = file.GetAccessControl();
        security.RemoveAccessRuleSpecific(explicitRule);
        file.SetAccessControl(security);
        Assert.NotEqual(originalDacl, Dacl(fixture.Main));
        Assert.Throws<RouteConflictException>(() => fixture.Transaction.PreviewRestore(Scope));

        // The schema 1 fixture has the same authenticated snapshots and the extra AI on disk.
        string path = Assert.Single(Directory.GetFiles(fixture.JournalRoot, "*.journal"));
        string context = path.ToUpperInvariant();
        byte[] plaintext = RouteDpapi.Unprotect(File.ReadAllBytes(path), context);
        var journal = System.Text.Json.Nodes.JsonNode.Parse(plaintext)!.AsObject();
        journal["Schema"] = 1;
        File.WriteAllBytes(path, RouteDpapi.Protect(Encoding.UTF8.GetBytes(journal.ToJsonString()), context));
        fixture.Transaction.Restore(Scope, fixture.Transaction.PreviewRestore(Scope));
        Assert.Equal(originalDacl, Dacl(fixture.Main));
        Assert.Equal(Original, File.ReadAllBytes(fixture.Main));
        Assert.Empty(fixture.Transaction.ActiveScopes());
    });

    [WindowsFact]
    public void RecreatesDeletedFilesWithTheirOriginalDacl() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        string originalDacl = Dacl(fixture.Main);
        fixture.Transaction.Apply(Scope, [new(fixture.Main, Original, null)]);
        Assert.False(File.Exists(fixture.Main));
        fixture.Transaction.Restore(Scope, fixture.Transaction.PreviewRestore(Scope));
        Assert.Equal(Original, File.ReadAllBytes(fixture.Main));
        Assert.Equal(originalDacl, Dacl(fixture.Main));
    });

    [WindowsTheory]
    [InlineData((int)RouteCheckpoint.Prepared, -1, false, false)]
    [InlineData((int)RouteCheckpoint.Staged, 0, false, false)]
    [InlineData((int)RouteCheckpoint.Published, 0, true, false)]
    [InlineData((int)RouteCheckpoint.Verified, 0, true, false)]
    [InlineData((int)RouteCheckpoint.Published, 1, true, true)]
    [InlineData((int)RouteCheckpoint.BeforeFinalize, -1, true, true)]
    public void InterruptedApplyCanBeRecoveredFromASeparateInstance(int stage, int index, bool mainChanged, bool secondExists) => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        var interrupted = fixture.Interrupt((RouteCheckpoint)stage, index);
        Assert.Throws<SimulatedInterruption>(() => interrupted.Apply(Scope, fixture.Edits()));
        Assert.Equal(mainChanged ? Applied : Original, File.ReadAllBytes(fixture.Main));
        Assert.Equal(secondExists, File.Exists(fixture.Second));

        var transaction = fixture.Transaction;
        Assert.Equal(mainChanged ? [Scope] : Array.Empty<string>(), transaction.ActiveScopes());
        var preview = transaction.PreviewRestore(Scope);
        if (mainChanged)
        {
            Assert.Equal(2, preview.Count);
            transaction.Restore(Scope, preview);
        }
        else Assert.Empty(preview);
        Assert.Equal(Original, File.ReadAllBytes(fixture.Main));
        Assert.False(File.Exists(fixture.Second));
        Assert.Empty(transaction.ActiveScopes());
        Assert.Empty(Directory.GetFiles(fixture.ConfigRoot, "*.stage"));
    });

    [WindowsFact]
    public void InterruptedRestoreReconcilesAnAlreadyRestoredSubset() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        fixture.Transaction.Apply(Scope, fixture.Edits());
        var preview = fixture.Transaction.PreviewRestore(Scope);
        var interrupted = fixture.Interrupt(RouteCheckpoint.Published, 0);
        Assert.Throws<SimulatedInterruption>(() => interrupted.Restore(Scope, preview));
        Assert.False(File.Exists(fixture.Second));
        Assert.Equal(Applied, File.ReadAllBytes(fixture.Main));
        Assert.Equal(new[] { Scope }, fixture.Transaction.ActiveScopes());
        Assert.Throws<RouteConflictException>(() => fixture.Transaction.Restore(Scope, preview));
        fixture.Transaction.Restore(Scope, fixture.Transaction.PreviewRestore(Scope));
        Assert.Equal(Original, File.ReadAllBytes(fixture.Main));
        Assert.Empty(fixture.Transaction.ActiveScopes());
    });

    [WindowsFact]
    public void RetainsThePartialApplyWhenItsFirstRestoreIsInterruptedBeforeWriting() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        Assert.Throws<SimulatedInterruption>(() => fixture.Interrupt(RouteCheckpoint.Published, 0).Apply(Scope, fixture.Edits()));
        var preview = fixture.Transaction.PreviewRestore(Scope);
        Assert.Throws<SimulatedInterruption>(() => fixture.Interrupt(RouteCheckpoint.Prepared, -1).Restore(Scope, preview));
        Assert.Equal(new[] { Scope }, fixture.Transaction.ActiveScopes());
        var retry = fixture.Transaction.PreviewRestore(Scope);
        Assert.Equal(2, retry.Count);
        Assert.Equal(preview.Select(edit => edit.Path), retry.Select(edit => edit.Path));
        var retriedMain = Assert.Single(retry, edit => edit.Path == fixture.Main);
        Assert.Equal(Applied, retriedMain.Expected);
        Assert.Equal(Original, retriedMain.Desired);
        fixture.Transaction.Restore(Scope, retry);
        Assert.Equal(Original, File.ReadAllBytes(fixture.Main));
        Assert.False(File.Exists(fixture.Second));
        Assert.Empty(fixture.Transaction.ActiveScopes());
    });

    [WindowsFact]
    public void ExternalChangeRetainsJournalAndBlocksStaleRestore() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        fixture.Transaction.Apply(Scope, fixture.Edits());
        var preview = fixture.Transaction.PreviewRestore(Scope);
        File.WriteAllText(fixture.Main, "externally edited fixture");
        Assert.Throws<RouteConflictException>(() => fixture.Transaction.Restore(Scope, preview));
        Assert.Throws<RouteConflictException>(() => fixture.Transaction.PreviewRestore(Scope));
        Assert.Equal("externally edited fixture", File.ReadAllText(fixture.Main));
        Assert.True(File.Exists(fixture.Second));
        Assert.Equal(new[] { Scope }, fixture.Transaction.ActiveScopes());
        File.WriteAllBytes(fixture.Main, Applied);
        fixture.Transaction.Restore(Scope, fixture.Transaction.PreviewRestore(Scope));
        Assert.Equal(Original, File.ReadAllBytes(fixture.Main));
    });

    [WindowsFact]
    public void StagingRechecksVersionBeforePublication() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        var transaction = new RouteTransaction(fixture.JournalRoot, (stage, index) =>
        {
            if (stage == RouteCheckpoint.Staged && index == 0)
            {
                string replaced = fixture.Main + ".replaced";
                File.Move(fixture.Main, replaced);
                File.Copy(replaced, fixture.Main);
            }
        });
        Assert.Throws<RouteConflictException>(() => transaction.Apply(Scope, fixture.Edits()));
        Assert.Equal(Original, File.ReadAllBytes(fixture.Main));
        Assert.False(File.Exists(fixture.Second));
    });

    [WindowsFact]
    public void RefusesPublicWriteAndMultipleNamesForOneFile() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        var main = new FileInfo(fixture.Main);
        var acl = main.GetAccessControl();
        acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null),
            FileSystemRights.WriteData, AccessControlType.Allow));
        main.SetAccessControl(acl);
        Assert.Throws<UnauthorizedAccessException>(() => fixture.Transaction.Apply(Scope, fixture.Edits()));
        File.Delete(fixture.Main);
        File.WriteAllBytes(fixture.Main, Original);
        Assert.True(CreateHardLink(fixture.Second, fixture.Main, IntPtr.Zero));
        Assert.Throws<UnauthorizedAccessException>(() => fixture.Transaction.Apply(Scope, [new(fixture.Main, Original, Applied)]));
        Assert.Equal(Original, File.ReadAllBytes(fixture.Second));
    });

    [WindowsFact]
    public void RefusesAReparsePointInTheTargetPath() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        string alias = Path.Combine(fixture.ConfigRoot, "directory junction");
        using var command = new System.Diagnostics.Process
        {
            StartInfo = new(Path.Combine(Environment.SystemDirectory, "cmd.exe"),
                $"/d /c mklink /J \"{alias}\" \"{fixture.ConfigRoot}\"")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            }
        };
        Assert.True(command.Start());
        Assert.True(command.WaitForExit(10000));
        Assert.Equal(0, command.ExitCode);
        try
        {
            Assert.Throws<UnauthorizedAccessException>(() => fixture.Transaction.Apply(Scope,
                [new(Path.Combine(alias, Path.GetFileName(fixture.Main)), Original, Applied)]));
            Assert.Equal(Original, File.ReadAllBytes(fixture.Main));
        }
        finally { Directory.Delete(alias); }
    });

    [WindowsFact]
    public void RefusesATamperedJournal() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        fixture.Transaction.Apply(Scope, fixture.Edits());
        var journal = Assert.Single(Directory.GetFiles(fixture.JournalRoot, "*.journal"));
        byte[] ciphertext = File.ReadAllBytes(journal);
        ciphertext[^1] ^= 1;
        File.WriteAllBytes(journal, ciphertext);
        Assert.Throws<CryptographicException>(() => fixture.Transaction.ActiveScopes());
        Assert.Equal(Applied, File.ReadAllBytes(fixture.Main));
        Assert.True(File.Exists(journal));
    });

    [WindowsFact]
    public void FixtureChildrenAreUserOwnedWithPrivateInheritedAccess() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        using var identity = WindowsIdentity.GetCurrent();
        var sections = AccessControlSections.Owner | AccessControlSections.Access;
        foreach (FileSystemSecurity security in new FileSystemSecurity[] {
            new DirectoryInfo(fixture.ConfigRoot).GetAccessControl(sections), new FileInfo(fixture.Main).GetAccessControl(sections) })
        {
            Assert.Equal(identity.User, security.GetOwner(typeof(SecurityIdentifier)));
            var rule = Assert.Single(security.GetAccessRules(true, true, typeof(SecurityIdentifier)).Cast<FileSystemAccessRule>());
            Assert.Equal(identity.User, rule.IdentityReference);
            Assert.Equal(AccessControlType.Allow, rule.AccessControlType);
            Assert.Equal(FileSystemRights.FullControl, rule.FileSystemRights);
            Assert.True(rule.IsInherited);
        }
    });

    [WindowsFact]
    public void RejectsOverlappingScopesAndCompetingJournalAccess() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        using var fixture = new Fixture();
        var transaction = new RouteTransaction(fixture.JournalRoot, (stage, _) =>
        {
            if (stage == RouteCheckpoint.Prepared)
                Assert.Throws<IOException>(() => fixture.Transaction.ActiveScopes());
        });
        transaction.Apply(Scope, fixture.Edits());
        Assert.Throws<RouteConflictException>(() => fixture.Transaction.Apply("other-fixture", [new(fixture.Main, Applied, Original)]));
    });

    [WindowsFact]
    public void CredentialCleanupIsolatesChannelsAndKeepsReferencedBindings()
    {
        string application = $"BeeBridge/Tests/{Guid.NewGuid():D}";
        var preview = new CredentialManager("preview", application);
        var release = new CredentialManager("release", application);
        var retained = Guid.NewGuid();
        string kept = $"route/{retained:D}";
        string unused = $"route/{Guid.NewGuid():D}";
        const string account = "account/pat/1/fixture";
        const string preferences = "preferences/codex";
        const string accountFixture = "synthetic-account-fixture";
        const string previewFixture = "sk-synthetic-preview-fixture";
        const string releaseFixture = "sk-synthetic-release-fixture";
        try
        {
            preview.Write(account, accountFixture);
            preview.Write(preferences, "synthetic preference");
            preview.Write(kept, previewFixture);
            preview.Write(unused, previewFixture);
            release.Write(account, accountFixture);
            release.Write(unused, releaseFixture);
            Assert.Equal(previewFixture, new CredentialManager("preview", application).Read(kept));
            Assert.Equal(releaseFixture, release.Read(unused));
            Assert.Null(release.Read(kept));
            Assert.Throws<ArgumentException>(() => preview.Read(kept.ToUpperInvariant()));
            string modelScope = $"account/model/101/{Guid.NewGuid():D}/";
            string otherGrant = $"account/model/101/{Guid.NewGuid():D}/1";
            preview.Write(modelScope + "1", previewFixture);
            preview.Write(otherGrant, previewFixture);
            release.Write(modelScope + "1", releaseFixture);
            Assert.Throws<ArgumentException>(() => preview.DeletePrefix("account/model/101/"));
            preview.DeletePrefix(modelScope);
            Assert.Null(preview.Read(modelScope + "1"));
            Assert.Equal(previewFixture, preview.Read(otherGrant));
            Assert.Equal(releaseFixture, release.Read(modelScope + "1"));
            preview.CleanupForUninstall([retained]);
            preview.CleanupForUninstall([retained]);
            Assert.Equal(previewFixture, preview.Read(kept));
            Assert.Null(preview.Read(unused));
            Assert.Null(preview.Read(account));
            Assert.Equal("synthetic preference", preview.Read(preferences));
            Assert.Equal(accountFixture, release.Read(account));
            Assert.Equal(releaseFixture, release.Read(unused));
        }
        finally
        {
            preview.CleanupForUninstall([]);
            release.CleanupForUninstall([]);
            preview.Delete(preferences);
        }
    }

    private static string Dacl(string path) => new FileInfo(path).GetAccessControl(AccessControlSections.Access)
        .GetSecurityDescriptorSddlForm(AccessControlSections.Access);

    [DllImport("kernel32.dll", EntryPoint = "CreateHardLinkW", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateHardLink(string newPath, string existing, IntPtr reserved);

    private sealed class Fixture : IDisposable
    {
        private readonly string root = StorageTestDirectory.Create("BeeBridge-StorageFixture-");

        internal Fixture()
        {
            Directory.CreateDirectory(ConfigRoot);
            File.WriteAllBytes(Main, Original);
        }

        internal string ConfigRoot => Path.Combine(root, "配置 文件");
        internal string JournalRoot => Path.Combine(root, "Routes");
        internal string Main => Path.Combine(ConfigRoot, "_meta.json");
        internal string Second => Path.Combine(ConfigRoot, "new profile.json");
        internal RouteTransaction Transaction => new(JournalRoot);
        internal RouteFileEdit[] Edits() => [new(Main, Original, Applied), new(Second, null, [])];
        internal RouteTransaction Interrupt(RouteCheckpoint expected, int expectedIndex) => new(JournalRoot, (stage, index) =>
        {
            if (stage == expected && index == expectedIndex) throw new SimulatedInterruption();
        });
        public void Dispose() => Directory.Delete(root, recursive: true);
    }

    private sealed class SimulatedInterruption : IOException;


}
