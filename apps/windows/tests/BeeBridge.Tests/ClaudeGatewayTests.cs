using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using BeeBridge.Core;
using BeeBridge.Platform;
using Microsoft.Win32;
using Xunit;

namespace BeeBridge.Tests;

public sealed class ClaudeGatewayTests : IDisposable
{
    private readonly string root = StorageTestDirectory.Create("BeeBridge-ClaudeFixture-");
    private readonly MemorySecrets secrets = new();
    private static readonly Guid OriginalId = Guid.Parse("12345678-aaaa-bbbb-cccc-123456789012");
    private static readonly ClaudeDesktopInstallation Fixture = new(new Version(99, 1, 2), "fixture-msix", Architecture.Arm64);
    private const string Key = "sk-synthetic-claude-fixture-only";
    private ClaudePolicySource policy;
    private bool running;

    [Fact]
    public void ProductionUsesTheOfficialImportForAnUnverifiedCombination()
    {
        Assert.Empty(ClaudeGatewayService.SupportedInstallations);
        var emptyCatalog = Create();
        Assert.False(emptyCatalog.Inspect(Fixture).CanApplyAutomatically);
        Assert.Throws<InvalidOperationException>(() => emptyCatalog.PreviewApply(Fixture));
    }

    [Fact]
    public void AVersionKnownToStoreKeysInPlaintextPromptsForAnUpdate()
    {
        var service = Create();
        var old = Fixture with { Version = new Version(4, 29, 0) };
        Assert.Equal(ClaudeGatewayStage.Unavailable, service.Inspect(old).Stage);
        var path = Path.Combine(root, "requires-update.json");
        Assert.Throws<InvalidOperationException>(() => service.SaveImport(path, installation: old));
        Assert.False(File.Exists(path));
        Assert.Equal(ClaudeGatewayStage.ManualImport,
            service.SaveImport(path, installation: Fixture with { Version = new Version(4, 4212, 0) }).Stage);
    }

    [Theory]
    [InlineData(19043, (int)ClaudeLibraryLocation.PackagedLocal)]
    [InlineData(19044, (int)ClaudeLibraryLocation.Local)]
    [InlineData(22621, (int)ClaudeLibraryLocation.Local)]
    public void PreviewSelectsTheMsixLibraryWithoutCreatingIt(int build, int expected)
    {
        var files = new ClaudeGatewayFiles(Path.Combine(root, "local"), Path.Combine(root, "roaming"));
        Assert.Equal((ClaudeLibraryLocation)expected, files.ResolveMsixLibrary(build));
        Assert.False(Directory.Exists(Path.Combine(root, "local")));
        SeedLibrary(ClaudeLibraryLocation.PackagedLocal);
        if (build < 22000) Assert.Equal(ClaudeLibraryLocation.PackagedLocal, files.ResolveMsixLibrary(build));
        else Assert.Null(files.ResolveMsixLibrary(build));
        SeedLibrary(ClaudeLibraryLocation.Local);
        Assert.Null(files.ResolveMsixLibrary(build));
    }

    [WindowsFact]
    public void TheClaudePackageSidAppliesOnlyWithinItsOwnMsixCache()
    {
        string library = FixtureLibrary(ClaudeLibraryLocation.PackagedLocal);
        var sid = WindowsRouteFiles.ClaudeCacheWriter(library, root + "\\local", 3);
        Assert.NotNull(sid);
        Assert.StartsWith("S-1-15-2-", sid.Value);
        Assert.Null(WindowsRouteFiles.ClaudeCacheWriter(library, root + "\\local", 4));
        Assert.Null(WindowsRouteFiles.ClaudeCacheWriter(library, root + "\\another", 3));
        Assert.Null(WindowsRouteFiles.ClaudeCacheWriter(library + "-other", root + "\\local", 3));
    }

    [WindowsFact]
    public void FirstLaunchPublishesAHelperProfileAndRestoresAnAbsentIndex() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        Directory.CreateDirectory(Path.GetDirectoryName(HelperPath)!);
        File.WriteAllText(HelperPath, "fixture helper is never executed");
        var installation = new ClaudeDesktopInstallation(new Version(19, 9903, 1, 0), "msix", Architecture.X64);
        var service = new ClaudeGatewayService(NewJournal, secrets, () => HelperPath, Path.Combine(root, "local"),
            Path.Combine(root, "roaming"), [], () => policy, () => running, previewBuild: 19043);
        var library = FixtureLibrary(ClaudeLibraryLocation.PackagedLocal);
        Assert.False(service.Inspect(installation with { Architecture = Architecture.Arm64 }).CanApplyAutomatically);
        Assert.False(service.Inspect(installation with { Channel = "win32" }).CanApplyAutomatically);
        Assert.False(service.Inspect(installation with { Version = new Version(19, 9903, 2, 0) }).CanApplyAutomatically);
        Assert.True(service.Inspect(installation).CanApplyAutomatically);
        var plan = service.PreviewApply(installation);
        Assert.Contains(library, plan.Summary);
        Assert.False(Directory.Exists(library));
        running = true;
        Assert.Throws<InvalidOperationException>(() => service.Apply(plan, installation, Key));
        Assert.False(Directory.Exists(library));
        running = false;
        var state = service.Apply(plan, installation, Key);
        Assert.Equal(ClaudeGatewayStage.RestartRequired, state.Stage);
        var index = ClaudeGatewayFiles.ReadIndex(Path.Combine(library, "_meta.json"));
        Assert.Equal(plan.Id.ToString("D"), index.AppliedId);
        var profile = Path.Combine(library, $"{plan.Id:D}.json");
        Assert.DoesNotContain(Key, File.ReadAllText(profile));
        Assert.Equal(Key, secrets.Read($"route/{plan.Id:D}"));
        Assert.True(service.Inspect(installation).CanRestoreAutomatically);
        service.Restore(service.PreviewRestore(installation), installation);
        Assert.Empty(Directory.GetFiles(library));
        Assert.Equal(ClaudeGatewayStage.Idle, service.MarkRelaunched(plan.Id).Stage);
        Assert.Empty(secrets.Values);
    });

    [WindowsFact]
    public void WorkKeyRotationKeepsTheClaudeProfileAndOfflineRestore() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        Directory.CreateDirectory(Path.GetDirectoryName(HelperPath)!);
        File.WriteAllText(HelperPath, "fixture helper is never executed");
        var installation = new ClaudeDesktopInstallation(new Version(19, 9903, 1, 0), "msix", Architecture.X64);
        var service = new ClaudeGatewayService(NewJournal, secrets, () => HelperPath, Path.Combine(root, "local"),
            Path.Combine(root, "roaming"), [], () => policy, () => running, previewBuild: 19043);
        var library = FixtureLibrary(ClaudeLibraryLocation.PackagedLocal);
        var personal = new ToolWorkspaceBinding(123, "42", "个人 Key · ****1111");
        var team = Binding();
        var first = service.PreviewApply(installation, "claude-sonnet-fixture");
        service.Apply(first, installation, Key, personal);
        var indexPath = Path.Combine(library, "_meta.json");
        var indexBytes = File.ReadAllBytes(indexPath);
        var profilePath = Path.Combine(library, $"{first.Id:D}.json");
        var preview = service.PreviewBinding(installation);
        Assert.Equal(new[] { "claude-sonnet-fixture" }, preview.FixedModels);
        running = true;
        Assert.Throws<InvalidOperationException>(() => service.ApplyBinding(preview, installation, Key, team));
        running = false;
        const string next = "sk-synthetic-claude-work-fixture";
        Assert.Equal(ClaudeGatewayStage.RestartRequired, service.ApplyBinding(preview, installation, next, team).Stage);
        Assert.Equal(indexBytes, File.ReadAllBytes(indexPath));
        using var document = JsonDocument.Parse(File.ReadAllBytes(profilePath));
        var profile = document.RootElement;
        Assert.Equal("claude-sonnet-fixture", profile.GetProperty("inferenceModels")[0].GetProperty("name").GetString());
        var credential = profile.GetProperty("inferenceCredentialHelperArgs")[2].GetString();
        Assert.NotEqual(first.Id.ToString("D"), credential);
        Assert.DoesNotContain(next, File.ReadAllText(profilePath));
        Assert.Equal(next, secrets.Read($"route/{credential}"));
        Assert.Equal(Key, secrets.Read($"route/{first.Id:D}"));
        Assert.Equal(team, service.InspectBinding()?.Current);
        Assert.Equal(personal, service.InspectBinding()?.Previous);
        Assert.Throws<InvalidOperationException>(() => service.ApplyBinding(preview, installation, Key, personal));
        service.Restore(service.PreviewRestore(installation), installation);
        Assert.Empty(Directory.GetFiles(library));
        Assert.Equal(ClaudeGatewayStage.Idle, service.MarkRelaunched(first.Id).Stage);
        Assert.Empty(secrets.Values);
    });

    [Fact]
    public void RebindingReadsAllFixedModelsAndRejectsAmbiguousProfileModels()
    {
        static JsonObject Profile(string json) => JsonNode.Parse(json)!.AsObject();
        Assert.Empty(ClaudeGatewayService.ReadFixedModels(Profile("{}")));
        Assert.Equal(new[] { "model-a", "model-b" }, ClaudeGatewayService.ReadFixedModels(Profile(
            """{"inferenceModels":[{"name":"model-a","label":"test"},{"name":"model-b"}]}""")));
        Assert.Throws<InvalidOperationException>(() => ClaudeGatewayService.ReadFixedModels(Profile(
            """{"inferenceModels":[{"label":"missing-id"}]}""")));
        Assert.Throws<InvalidOperationException>(() => ClaudeGatewayService.ReadFixedModels(Profile(
            """{"inferenceModels":"unknown-shape"}""")));
    }

    [Fact]
    public void WorkImportStoresTheIntentSeparatelyAndRemainsPendingVerification()
    {
        var path = Path.Combine(root, "workspace-import.json");
        var workspace = Binding();
        var state = Create().SaveImport(path, workspace: workspace);
        Assert.False(state.IsAutomatic);
        Assert.Equal(workspace, Create().Inspect().ManualWorkspace);
        Assert.Null(Create().InspectBinding());
        using var document = JsonDocument.Parse(File.ReadAllBytes(path));
        Assert.False(document.RootElement.TryGetProperty("inferenceGatewayApiKey", out _));
        Assert.DoesNotContain(workspace.KeyId!, File.ReadAllText(path));
        var operation = state.OperationId!.Value;
        var service = Create();
        service.MarkApplied(operation);
        Assert.Equal(ClaudeGatewayStage.AwaitingVerification, service.MarkRelaunched(operation).Stage);
        Assert.Null(service.InspectBinding());
    }

    [Fact]
    public void DefaultWorkImportCanBeExportedWithoutAKeyAndRemainsUnverifiedAfterRecordingTheRealKey()
    {
        var path = Path.Combine(root, "default-workspace-import.json");
        var selection = Binding();
        var pending = selection with { KeyId = null, KeyVersion = null, Label = "默认工作 Key" };
        var service = Create();
        var state = service.SaveImport(path, workspace: pending);
        Assert.Equal(pending, Create().Inspect().ManualWorkspace);
        var bytes = File.ReadAllBytes(path);
        using var json = JsonDocument.Parse(bytes);
        Assert.False(json.RootElement.TryGetProperty("inferenceGatewayApiKey", out _));
        Assert.Throws<InvalidOperationException>(() => service.RecordManualWorkKey(selection with { WorkUserId = "999" }));
        Assert.Equal(pending, Create().Inspect().ManualWorkspace);

        service.RecordManualWorkKey(selection);
        Assert.Equal(bytes, File.ReadAllBytes(path));
        Assert.Equal(selection, Create().Inspect().ManualWorkspace);
        Assert.Equal(ClaudeGatewayStage.ManualImport, Create().Inspect().Stage);
        Assert.Null(service.InspectBinding());
        var operation = state.OperationId!.Value;
        service.MarkApplied(operation);
        Assert.Equal(ClaudeGatewayStage.AwaitingVerification, service.MarkRelaunched(operation).Stage);
        Assert.Throws<InvalidOperationException>(() => service.RecordManualWorkKey(selection with { KeyId = Guid.NewGuid().ToString("D") }));
    }

    private static ToolWorkspaceBinding Binding() => new(123, Guid.NewGuid().ToString("D"), "研发 · ****2222", Guid.NewGuid().ToString("D"),
        Guid.NewGuid().ToString("D"), "246", "澄光科技", new string('a', 32));

    [Fact]
    public void ExportWritesImportableJsonAndNeverPersistsTheSelectedKey()
    {
        var service = Create();
        var path = Path.Combine(root, ClaudeGatewayService.ImportFileName);
        var state = service.SaveImport(path, "claude-sonnet-5", Key);
        Assert.Equal(ClaudeGatewayStage.ManualImport, state.Stage);
        Assert.Equal(path, state.ImportPath);
        Assert.False(state.IsAutomatic);
        string json = File.ReadAllText(path);
        Assert.DoesNotContain(Key, json);
        Assert.DoesNotContain(Key, string.Join(" ", secrets.Values.Values));
        using var parsed = JsonDocument.Parse(json);
        var profile = parsed.RootElement;
        Assert.Equal("gateway", profile.GetProperty("inferenceProvider").GetString());
        Assert.Equal("static", profile.GetProperty("inferenceCredentialKind").GetString());
        Assert.Equal("https://api.beeaicloud.com", profile.GetProperty("inferenceGatewayBaseUrl").GetString());
        Assert.Equal("x-api-key", profile.GetProperty("inferenceGatewayAuthScheme").GetString());
        Assert.Equal("claude-sonnet-5", profile.GetProperty("inferenceModels")[0].GetProperty("name").GetString());
        Assert.False(profile.TryGetProperty("inferenceGatewayApiKey", out _));
        Assert.False(profile.TryGetProperty("inferenceCredentialHelper", out _));
        Assert.False(Directory.Exists(Path.Combine(root, "local", "Claude-3p")));
        Assert.Contains("Import configuration…", ClaudeGatewayService.ImportInstructions);
        Assert.Contains("Relaunch now", ClaudeGatewayService.ImportInstructions);
        Assert.Contains("Claude.ai", ClaudeGatewayService.RestoreInstructions);
    }

    [Fact]
    public void ExportHandlesTheFilePickerAndDoesNotReplaceAnotherFile()
    {
        var service = Create();
        var path = Path.Combine(root, "save dialog.json");
        File.WriteAllBytes(path, []);
        service.SaveImport(path);
        using var parsed = JsonDocument.Parse(File.ReadAllBytes(path));
        Assert.False(parsed.RootElement.TryGetProperty("inferenceModels", out _));
        service.SaveImport(path);
        Assert.Throws<IOException>(() => service.SaveImport(path, "claude-sonnet-5"));
        Assert.Throws<InvalidOperationException>(() => service.SaveImport(Path.Combine(root, "key.json"), Key));
        Assert.Throws<InvalidOperationException>(() => service.SaveImport(Path.Combine(root, "unusual-key.json"), "unusual-key", "unusual-key"));
        var library = FixtureLibrary(ClaudeLibraryLocation.Local);
        Directory.CreateDirectory(library);
        Assert.Throws<InvalidOperationException>(() => service.SaveImport(Path.Combine(library, "import.json")));
    }

    [Fact]
    public void TheAutomaticProfilePassesOnlyAnOpaqueBindingToThePublicHelperContract()
    {
        Guid binding = Guid.NewGuid();
        const string helper = @"C:\Users\Fixture\蜂桥 Helper\BeeBridgeCredential.exe";
        var bytes = ClaudeGatewayFiles.CreateProfile(null, helper, binding);
        using var parsed = JsonDocument.Parse(bytes);
        var config = parsed.RootElement;
        Assert.Equal("helper-script", config.GetProperty("inferenceCredentialKind").GetString());
        Assert.Equal(helper, config.GetProperty("inferenceCredentialHelper").GetString());
        Assert.Equal(new[] { "credential", "--id", binding.ToString("D") },
            config.GetProperty("inferenceCredentialHelperArgs").EnumerateArray().Select(arg => arg.GetString()).ToArray());
        Assert.False(config.TryGetProperty("inferenceGatewayApiKey", out _));
    }

    [Fact]
    public void TheKnownIndexPreservesOtherEntriesAndRejectsAmbiguousOrEnterpriseMetadata()
    {
        var fixture = SeedLibrary(ClaudeLibraryLocation.Local);
        var original = ClaudeGatewayFiles.ParseIndex(fixture.IndexBytes);
        var id = Guid.NewGuid();
        var applied = ClaudeGatewayFiles.ParseIndex(original.Adding(id));
        Assert.Equal(id.ToString("D"), applied.AppliedId);
        Assert.Equal("value", applied.Document["keep"]!.GetValue<string>());
        Assert.Equal(4, applied.Document["entries"]![0]!["other"]!.GetValue<int>());
        Assert.Equal(fixture.IndexBytes[..3], applied.Bytes![..3]);
        Assert.Throws<InvalidOperationException>(() => ClaudeGatewayFiles.ParseIndex(
            """{"appliedId":"","appliedId":"other","entries":[]}"""u8.ToArray()));
        Assert.Throws<InvalidOperationException>(() => ClaudeGatewayFiles.ParseIndex(
            """{"appliedId":"","entries":[],"enterpriseConfig":{"id":"organization"}}"""u8.ToArray()));
    }

    [Fact]
    public void ManualProgressSurvivesAServiceRestartAndRemainsUnverifiedUntilEvidenceArrives()
    {
        var service = Create();
        var path = Path.Combine(root, "Claude.json");
        var operation = service.SaveImport(path).OperationId!.Value;
        service = Create();
        Assert.Equal(operation, service.Inspect().OperationId);
        Assert.Throws<InvalidOperationException>(() => service.MarkRelaunched(operation));
        Assert.Equal(ClaudeGatewayStage.RestartRequired, service.MarkApplied(operation).Stage);
        Assert.Equal(ClaudeGatewayStage.AwaitingVerification, service.MarkRelaunched(operation).Stage);
        Assert.Throws<InvalidOperationException>(() => service.RecordVerifiedRequest(
            new(operation, Fixture, DateTimeOffset.UtcNow.AddDays(-1), "msg_stale")));
        Assert.Throws<InvalidOperationException>(() => service.RecordVerifiedRequest(
            new(Guid.NewGuid(), Fixture, DateTimeOffset.UtcNow, "msg_other_operation")));
        Assert.Equal(ClaudeGatewayStage.AwaitingVerification, Create().Inspect().Stage);
        Assert.Equal(ClaudeGatewayStage.Verified,
            service.RecordVerifiedRequest(new(operation, Fixture, DateTimeOffset.UtcNow, "msg_fixture_success")).Stage);
        Assert.Equal(ClaudeGatewayStage.Verified, Create().Inspect(Fixture).Stage);
        Assert.Equal(ClaudeGatewayStage.AwaitingVerification, Create().Inspect().Stage);
        Assert.Equal(ClaudeGatewayStage.AwaitingVerification, Create().Inspect(Fixture with { Channel = "store" }).Stage);
        Assert.Equal(ClaudeGatewayStage.ManualRestore, service.BeginManualRestore(operation).Stage);
        Assert.Equal(ClaudeGatewayStage.ManualRestore, Create().Inspect().Stage);
        Assert.Equal(ClaudeGatewayStage.Idle, Create().MarkRestored(operation).Stage);
        Assert.True(File.Exists(path));
        Assert.Empty(secrets.Values);
    }

    [Fact]
    public void ManagedPolicyDisablesImportAndStopsAFollowUp()
    {
        var service = Create();
        var path = Path.Combine(root, "managed.json");
        var id = service.SaveImport(path).OperationId!.Value;
        policy = ClaudePolicySource.Machine;
        var managed = service.Inspect(Fixture);
        Assert.Equal(ClaudeGatewayStage.Managed, managed.Stage);
        Assert.Contains("HKLM", managed.Detail);
        Assert.Throws<InvalidOperationException>(() => service.MarkApplied(id));
        Assert.Throws<InvalidOperationException>(() => service.BeginManualRestore(id));
        Assert.Throws<InvalidOperationException>(() => service.SaveImport(Path.Combine(root, "denied.json")));
        Assert.False(File.Exists(Path.Combine(root, "denied.json")));
        policy = ClaudePolicySource.None;
        Assert.Equal(ClaudeGatewayStage.ManualImport, service.Inspect().Stage);
    }

    [Fact]
    public void PolicyPrecedenceUsesEffectiveHiveAndDocumentedAppBehaviorKeys()
    {
        ClaudePolicyValue[] user = [new("deploymentMode", RegistryValueKind.String)];
        Assert.Equal(ClaudePolicySource.User, ClaudeGatewayPolicy.Evaluate([], user));
        Assert.Equal(ClaudePolicySource.Machine, ClaudeGatewayPolicy.Evaluate([new("", RegistryValueKind.String)], user));
        Assert.Equal(ClaudePolicySource.Machine, ClaudeGatewayPolicy.Evaluate([new("proxy", RegistryValueKind.ExpandString)], user));
        Assert.Equal(ClaudePolicySource.User, ClaudeGatewayPolicy.Evaluate([new("inferenceProvider", RegistryValueKind.Binary)], user));
        Assert.Equal(ClaudePolicySource.None, ClaudeGatewayPolicy.Evaluate(
            [new("disableAutoUpdates", RegistryValueKind.DWord), new("egressProxyPacUrl", RegistryValueKind.String)], user));
        Assert.Equal(ClaudePolicySource.Machine, ClaudeGatewayPolicy.Evaluate(
            [new("disableAutoUpdates", RegistryValueKind.DWord), new("coworkEgressAllowedHosts", RegistryValueKind.String)], []));
        Assert.Equal(ClaudePolicySource.None, ClaudeGatewayPolicy.Evaluate([], [new("inferenceProvider", RegistryValueKind.MultiString)]));
        Assert.Equal(ClaudePolicySource.User, ClaudeGatewayPolicy.Evaluate([], [new("developerModeEnabled", RegistryValueKind.DWord)]));
    }

    [Theory]
    [InlineData((int)ClaudeLibraryLocation.Local, "local/Claude-3p/configLibrary")]
    [InlineData((int)ClaudeLibraryLocation.Roaming, "roaming/Claude-3p/configLibrary")]
    [InlineData((int)ClaudeLibraryLocation.PackagedLocal, "local/Packages/Claude_pzs8sxrjxfjjc/LocalCache/Local/Claude-3p/configLibrary")]
    [InlineData((int)ClaudeLibraryLocation.PackagedRoaming, "local/Packages/Claude_pzs8sxrjxfjjc/LocalCache/Roaming/Claude-3p/configLibrary")]
    public void ResolvesTheDocumentedLibraryLocations(int location, string expected)
    {
        Assert.Equal(Path.Combine(root, expected.Replace('/', Path.DirectorySeparatorChar)), FixtureLibrary((ClaudeLibraryLocation)location));
    }

    [WindowsFact]
    public void AutomaticCapabilityNeedsExactVersionChannelArchitectureAndAnExistingRecognizedIndex()
    {
        var service = Create(ClaudeLibraryLocation.PackagedLocal);
        SeedLibrary(ClaudeLibraryLocation.Local);
        Assert.False(service.Inspect(Fixture).CanApplyAutomatically);
        SeedLibrary(ClaudeLibraryLocation.PackagedLocal);
        Assert.True(service.Inspect(Fixture).CanApplyAutomatically);
        Assert.False(service.Inspect(Fixture with { Version = new Version(99, 1, 3) }).CanApplyAutomatically);
        Assert.False(service.Inspect(Fixture with { Channel = "store" }).CanApplyAutomatically);
        Assert.False(service.Inspect(Fixture with { Architecture = Architecture.X64 }).CanApplyAutomatically);
        Assert.False(service.Inspect(Fixture with { Architecture = null }).CanApplyAutomatically);
    }

    [WindowsFact]
    public void UnknownOrEnterpriseIndexFallsBackToTheManualPath()
    {
        var service = Create(ClaudeLibraryLocation.Local);
        var fixture = SeedLibrary(ClaudeLibraryLocation.Local);
        File.WriteAllText(fixture.Index, """{"appliedId":"","entries":[],"enterpriseConfig":{"id":"organization"}}""");
        Assert.False(service.Inspect(Fixture).CanApplyAutomatically);
        Assert.Throws<InvalidOperationException>(() => service.PreviewApply(Fixture));
        File.WriteAllText(fixture.Index, """{"appliedId":"","appliedId":"other","entries":[]}""");
        Assert.False(service.Inspect(Fixture).CanApplyAutomatically);
        Assert.Throws<InvalidOperationException>(() => service.PreviewApply(Fixture));
    }

    [WindowsFact]
    public void AutomaticPreviewHasNoWritesAndPolicyOrRunningProcessRefusesApply()
    {
        var service = Create(ClaudeLibraryLocation.Local);
        var fixture = SeedLibrary(ClaudeLibraryLocation.Local);
        var plan = service.PreviewApply(Fixture, "claude-sonnet-5");
        Assert.Equal(fixture.IndexBytes, File.ReadAllBytes(fixture.Index));
        Assert.Empty(secrets.Values);
        Assert.Equal(2, Directory.GetFiles(Path.GetDirectoryName(fixture.Index)!).Length);
        running = true;
        Assert.Throws<InvalidOperationException>(() => service.Apply(plan, Fixture, Key));
        running = false;
        policy = ClaudePolicySource.User;
        Assert.Throws<InvalidOperationException>(() => service.Apply(plan, Fixture, Key));
        Assert.Empty(secrets.Values);
    }

    [WindowsFact]
    public void AFixtureAdapterUsesTheCredentialHelperAndRestoresOfflineAfterAClientUpgrade() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var service = Create(ClaudeLibraryLocation.Local);
        var fixture = SeedLibrary(ClaudeLibraryLocation.Local);
        var state = service.Apply(service.PreviewApply(Fixture, "claude-sonnet-5"), Fixture, Key);
        var id = state.OperationId!.Value;
        var binding = $"route/{id:D}";
        var profile = Path.Combine(Path.GetDirectoryName(fixture.Index)!, $"{id:D}.json");
        using var parsed = JsonDocument.Parse(File.ReadAllBytes(profile));
        var config = parsed.RootElement;
        Assert.True(state.IsAutomatic);
        Assert.Equal(ClaudeGatewayStage.RestartRequired, state.Stage);
        Assert.Equal(Key, secrets.Read(binding));
        Assert.Equal("helper-script", config.GetProperty("inferenceCredentialKind").GetString());
        Assert.Equal(HelperPath, config.GetProperty("inferenceCredentialHelper").GetString());
        Assert.Equal(new[] { "credential", "--id", id.ToString("D") },
            config.GetProperty("inferenceCredentialHelperArgs").EnumerateArray().Select(arg => arg.GetString()).ToArray());
        Assert.False(config.TryGetProperty("inferenceGatewayApiKey", out _));
        Assert.DoesNotContain(Key, File.ReadAllText(profile));
        Assert.Equal(fixture.OriginalBytes, File.ReadAllBytes(fixture.Original));
        service = Create();
        Assert.Equal(ClaudeGatewayStage.RestartRequired, service.Inspect().Stage);
        Assert.Equal(ClaudeGatewayStage.AwaitingVerification, service.MarkRelaunched(id).Stage);
        var restore = service.PreviewRestore();
        var restored = service.Restore(restore);
        Assert.Equal(ClaudeGatewayStage.RestoreRestartRequired, restored.Stage);
        Assert.Equal(fixture.IndexBytes, File.ReadAllBytes(fixture.Index));
        Assert.Equal(fixture.OriginalBytes, File.ReadAllBytes(fixture.Original));
        Assert.False(File.Exists(profile));
        Assert.Null(secrets.Read(binding));
        Assert.Equal(ClaudeGatewayStage.Idle, Create().MarkRelaunched(id).Stage);
    });

    [WindowsFact]
    public void AnInterruptedAutomaticApplyRollsBackOfflineWithoutAbandoningTheBinding() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var journal = new RouteTransaction(Path.Combine(root, "routes"), (stage, file) =>
        {
            if (stage == RouteCheckpoint.Verified && file == 0) throw new IOException("Interrupted after publishing the helper profile.");
        });
        var service = Create(ClaudeLibraryLocation.Local, journal);
        var fixture = SeedLibrary(ClaudeLibraryLocation.Local);
        var plan = service.PreviewApply(Fixture);
        Assert.Throws<IOException>(() => service.Apply(plan, Fixture, Key));
        var binding = $"route/{plan.Id:D}";
        Assert.Equal(Key, secrets.Read(binding));
        Assert.Equal(fixture.IndexBytes, File.ReadAllBytes(fixture.Index));
        var recovered = Create();
        Assert.True(recovered.Inspect().CanRestoreAutomatically);
        Assert.Equal(ClaudeGatewayStage.RestoreRestartRequired, recovered.Restore(recovered.PreviewRestore()).Stage);
        Assert.Equal(fixture.IndexBytes, File.ReadAllBytes(fixture.Index));
        Assert.Null(secrets.Read(binding));
        Assert.Equal(2, Directory.GetFiles(Path.GetDirectoryName(fixture.Index)!).Length);
    });

    [WindowsFact]
    public void AnExternalIndexEditOrMissingOriginalPreservesTheActiveBinding() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var service = Create(ClaudeLibraryLocation.Local);
        var fixture = SeedLibrary(ClaudeLibraryLocation.Local);
        var state = service.Apply(service.PreviewApply(Fixture), Fixture, Key);
        var appliedBytes = File.ReadAllBytes(fixture.Index);
        var plan = service.PreviewRestore(Fixture);
        File.AppendAllText(fixture.Index, "\n");
        Assert.ThrowsAny<Exception>(() => service.Restore(plan, Fixture));
        Assert.Equal(ClaudeGatewayStage.Unavailable, service.Inspect(Fixture).Stage);
        Assert.Equal(Key, secrets.Read($"route/{state.OperationId!.Value:D}"));
        File.WriteAllBytes(fixture.Index, appliedBytes);
        File.Delete(fixture.Original);
        Assert.False(service.Inspect(Fixture).CanRestoreAutomatically);
        Assert.ThrowsAny<IOException>(() => service.PreviewRestore(Fixture));
        Assert.Equal(Key, secrets.Read($"route/{state.OperationId!.Value:D}"));
    });

    private string HelperPath => Path.Combine(root, "蜂桥 Helper", "BeeBridgeCredential.exe");
    private RouteTransaction NewJournal() => new(Path.Combine(root, "routes"));

    private ClaudeGatewayService Create(ClaudeLibraryLocation? location = null, RouteTransaction? journal = null) =>
        new(() => journal ?? NewJournal(), secrets, () => HelperPath, Path.Combine(root, "local"), Path.Combine(root, "roaming"),
            location is { } library ? [new(Fixture, library)] : [], () => policy, () => running);

    private string FixtureLibrary(ClaudeLibraryLocation location) =>
        new ClaudeGatewayFiles(Path.Combine(root, "local"), Path.Combine(root, "roaming")).Library(location);

    private (string Index, string Original, byte[] IndexBytes, byte[] OriginalBytes) SeedLibrary(ClaudeLibraryLocation location)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(HelperPath)!);
        File.WriteAllText(HelperPath, "fixture helper is never executed");
        var library = FixtureLibrary(location);
        Directory.CreateDirectory(library);
        var index = Path.Combine(library, "_meta.json");
        var original = Path.Combine(library, $"{OriginalId:D}.json");
        byte[] indexBytes = [0xef, 0xbb, 0xbf, .. Encoding.UTF8.GetBytes($$"""
            {"entries":[{"id":"{{OriginalId:D}}","name":"原配置","other":4}],"appliedId":"{{OriginalId:D}}","keep":"value"}
            """)];
        // Treat a pre-existing profile as opaque; its bytes are never loaded by the service.
        byte[] originalBytes = [1, 30, 8, 5, 7];
        File.WriteAllBytes(index, indexBytes);
        File.WriteAllBytes(original, originalBytes);
        return (index, original, indexBytes, originalBytes);
    }

    public void Dispose() => Directory.Delete(root, recursive: true);

    private sealed class MemorySecrets : ISecretStore
    {
        public Dictionary<string, string> Values { get; } = [];
        public string? Read(string name) => Values.GetValueOrDefault(name);
        public void Write(string name, string value) => Values[name] = value;
        public void Delete(string name) => Values.Remove(name);
    }
}
