using System.Reflection.Metadata;
using System.Reflection.Metadata.Ecma335;
using System.Reflection.PortableExecutable;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Text.Json.Nodes;
using BeeBridge.Core;
using BeeBridge.Platform;
using Xunit;

namespace BeeBridge.Tests;

public sealed class CodexRouteTests : IDisposable
{
    private const string Key = "sk-synthetic-windows-codex-fixture";
    private const string NextKey = "sk-synthetic-windows-second-fixture";
    private const AccessControlSections OwnerAndDacl = AccessControlSections.Owner | AccessControlSections.Access;
    private readonly string Root = StorageTestDirectory.Create("BeeBridge-CodexFixture-");
    private readonly Dictionary<string, string> environment = new(StringComparer.OrdinalIgnoreCase);
    private readonly MemorySecrets secrets = new();
    private int helperLookups;

    private string DefaultHome => Path.Combine(Root, ".codex");
    private string Config => Path.Combine(DefaultHome, "config.toml");
    private string MachineData => Path.Combine(Root, "machine");
    private string Helper(string channel) => Path.Combine(Root, channel, "蜂桥 Helper", "BeeBridgeCredential.exe");
    private CodexPaths Paths => new(Root, MachineData, name => environment.GetValueOrDefault(name));

    [Fact]
    public void ContextUsesDefaultInheritedAndExplicitHomeAndPreservesCliProfile()
    {
        Assert.Equal(DefaultHome, Paths.Resolve(new(), managing: false).Home);
        var inheritedHome = Path.Combine(Root, "inherited home");
        environment["CODEX_HOME"] = inheritedHome;
        environment["CODEX_PROFILE"] = "team-default";
        var inherited = Paths.Resolve(new(), managing: false);
        Assert.Equal(inheritedHome, inherited.Home);
        Assert.Equal("team-default", inherited.Profile);
        var project = Directory.CreateDirectory(Path.Combine(Root, "project with spaces")).FullName;
        var explicitTarget = Paths.Resolve(new(DefaultHome, project, "dev_2"), managing: false);
        Assert.Equal(DefaultHome, explicitTarget.Home);
        Assert.Equal(project, explicitTarget.WorkingDirectory);
        Assert.Equal("dev_2", explicitTarget.Profile);
        Assert.Throws<InvalidOperationException>(() => Paths.Resolve(new(DefaultHome, project, "../escape"), managing: false));
        Assert.False(Directory.Exists(DefaultHome));
    }

    [Theory]
    [InlineData("model = 'x'\nmodel = 'y'\n")]
    [InlineData("model = 'x'\n'model' = 'y'\n")]
    [InlineData("model = 'x'\n[model]\nname = 'y'\n")]
    [InlineData("model = bare_word\n")]
    [InlineData("model = 'x'\nunknown = 01\n")]
    [InlineData("[model_providers]\na = { name = 'A', name = 'B' }\n")]
    [InlineData("a.b = 1\n[a]\nb = 2\n")]
    [InlineData("foo = [1 # unterminated\n")]
    [InlineData("foo = \"\\uD800\"\n")]
    [InlineData("[broken\nmodel='x'\n")]
    public void MalformedOrAmbiguousTomlIsRejected(string content) =>
        Assert.Throws<InvalidOperationException>(() => new CodexToml(Utf8(content)));

    [Fact]
    public void EditorPreservesBomCrLfAndUnrelatedBytesWithInlineProviders()
    {
        const string original = "# 用户注释\r\n'model' \t= 'old-model' # keep note\r\n" +
            "model_providers = { 'other.service' = { base_url = 'https://proxy.example/v1', ext = [10_000,true] } } # third party\r\n" +
            "[projects.'C:\\Work']\r\ntrust_level = 'trusted'\r\nunknown = \"\"\"\r\n[model_providers.fake]\r\n# 文本\r\n\"\"\"\r\n" +
            "[[some_future_array]]\r\nwhen = 1987-07-05 17:45:00Z\r\n[[some_future_array]]\r\nwhen = 12:55:00";
        var document = new CodexToml(Bom(original));
        var editor = new CodexRouteTomlEditor(document);
        editor.RootString("model", "new-model");
        editor.RootString("model_provider", "beebridge");
        string helper = Helper("release");
        const string args = "[\"credential\", \"--id\", \"73137c4b-ceed-4163-b3ed-c8d9d2648be5\"]";
        editor.AddProvider(helper, args);
        byte[] changed = editor.Finish();
        Assert.Equal(new byte[] { 0xef, 0xbb, 0xbf }, changed[..3]);
        string addedMember = " beebridge = { name = \"BeeBridge\", base_url = \"https://api.beeaicloud.com/v1\", " +
            "wire_api = \"responses\", " +
            "requires_openai_auth = false, http_headers = { \"x-openai-actor-authorization\" = \"local-image-extension\" }, " +
            "auth = { command = " + CodexToml.Quote(helper) + ", args = " + args +
            ", timeout_ms = 5000, refresh_interval_ms = 0 } }, ";
        var expected = original.Replace("'old-model'", "\"new-model\"", StringComparison.Ordinal)
            .Replace("model_providers = {", "model_providers = {" + addedMember, StringComparison.Ordinal)
            .Replace("[projects.", "model_provider = \"beebridge\"\r\n[projects.", StringComparison.Ordinal);
        Assert.Equal(Bom(expected), changed);
        var parsed = new CodexToml(changed);
        Assert.Equal(helper, parsed.Get("model_providers", "beebridge", "auth", "command")?.Value);
        Assert.Equal("https://proxy.example/v1", parsed.Get("model_providers", "other.service", "base_url")?.Value);
        Assert.Equal(2, Assert.IsType<List<CodexToml.Node>>(parsed.Get("some_future_array")?.Value).Count);
    }

    [Fact]
    public void NativeCliUsesConsolePeAndDoesNotRunTheNpmShimOrTouchTheRoute()
    {
        var app = Directory.CreateDirectory(Path.Combine(Root, "WindowsApps")).FullName;
        var desktop = Directory.CreateDirectory(Path.Combine(Root, "desktop")).FullName;
        var npm = Directory.CreateDirectory(Path.Combine(Root, "npm")).FullName;
        const string triple = "aarch64-pc-windows-msvc";
        var payload = Directory.CreateDirectory(Path.Combine(npm, "node_modules", "@openai", "codex-win32-arm64", "vendor", triple, "bin")).FullName;
        string cli = Path.Combine(payload, "codex.exe");
        WritePe(Path.Combine(app, "codex.exe"), console: true);
        WritePe(Path.Combine(desktop, "codex.exe"), console: false);
        File.WriteAllText(Path.Combine(npm, "codex.cmd"), "fixture shim that must not execute");
        WritePe(cli, console: true);
        environment["PATH"] = string.Join(';', "relative-bin", app, desktop, npm);
        environment["CODEX_HOME"] = Path.Combine(Root, "explicit fixture home");
        environment["CODEX_PROFILE"] = "inherited";
        var project = Directory.CreateDirectory(Path.Combine(Root, "项目 & space")).FullName;
        var auth = Path.Combine(DefaultHome, "auth.json");
        Directory.CreateDirectory(DefaultHome);
        File.WriteAllBytes(auth, [1, 3, 5]);
        File.WriteAllText(Config, "an invalid configuration is still the user's file\n");
        CodexCli.Launch? launched = null;
        var launcher = new CodexCli(Paths, name => environment.GetValueOrDefault(name), Root, Root, Root,
            Architecture.Arm64, request => launched = request);
        Assert.Equal(cli, launcher.Detect()?.ExecutablePath);
        launcher.OpenTerminal(new(ProjectDirectory: project, Profile: "my-team"));
        Assert.NotNull(launched);
        Assert.Equal(cli, launched.Executable);
        Assert.Equal(project, launched.WorkingDirectory);
        Assert.Equal(environment["CODEX_HOME"], launched.Home);
        Assert.Equal($"\"{cli}\" --profile=my-team", launched.CommandLine);
        Assert.Equal("an invalid configuration is still the user's file\n", File.ReadAllText(Config));
        Assert.Equal(new byte[] { 1, 3, 5 }, File.ReadAllBytes(auth));
        Assert.False(Directory.Exists(environment["CODEX_HOME"]));
    }

    [Fact]
    public void TheLegacyNativePayloadCanBeFoundWithoutInvokingItsWrapper()
    {
        var shim = Directory.CreateDirectory(Path.Combine(Root, ".local", "bin")).FullName;
        const string version = "0.174.0-windows-arm64-fixture";
        var install = Directory.CreateDirectory(Path.Combine(Root, ".beebridge", "connect", "clients", "codex", version, "payload", "bin")).FullName;
        var executable = Path.Combine(install, "codex.exe");
        WritePe(executable, console: true);
        var script = Path.Combine(shim, "codex.cmd");
        const string wrapper = "@echo off\r\n\"%USERPROFILE%\\.beebridge\\connect\\clients\\codex\\" + version + "\\payload\\bin\\codex.exe\" %*\r\n";
        File.WriteAllText(script, wrapper);
        var launcher = new CodexCli(Paths, name => environment.GetValueOrDefault(name), Root, Root, Root,
            Architecture.Arm64, _ => throw new InvalidOperationException("Detection must not launch a process."));
        Assert.Equal(executable, launcher.Detect()?.ExecutablePath);
        File.AppendAllText(script, "another-command\r\n");
        Assert.Null(launcher.Detect());
    }

    [Fact]
    public void ManagedFilesProfilesAndEnvironmentBlockManagementWithoutChangingFiles()
    {
        var context = new CodexContext();
        Assert.Throws<InvalidOperationException>(() => Paths.Resolve(new(Profile: "team"), managing: true));
        environment["CODEX_PROFILE"] = "inherited";
        Assert.Throws<InvalidOperationException>(() => Paths.Resolve(context, managing: true));
        environment.Clear();
        foreach (var name in new[] { "CODEX_MODEL_PROVIDER", "CODEX_MODEL", "OPENAI_BASE_URL", "WSL_DISTRO_NAME", "WSL_INTEROP" })
        {
            environment[name] = "override";
            Assert.Throws<InvalidOperationException>(() => Paths.Resolve(context, managing: true));
            environment.Clear();
        }
        var policy = Directory.CreateDirectory(Path.Combine(MachineData, "OpenAI", "Codex")).FullName;
        var requirements = Path.Combine(policy, "requirements.toml");
        File.WriteAllText(requirements, "# managed\n");
        Assert.Throws<InvalidOperationException>(() => Paths.Resolve(context, managing: true));
        File.Delete(requirements);
        Directory.CreateDirectory(DefaultHome);
        var managed = Path.Combine(DefaultHome, "managed_config.toml");
        File.WriteAllText(managed, "# managed\n");
        Assert.Throws<InvalidOperationException>(() => Paths.Resolve(context, managing: true));
        File.Delete(managed);
        var projectHome = Directory.CreateDirectory(Path.Combine(Root, "repo", ".codex")).FullName;
        var projectConfig = Path.Combine(projectHome, "config.toml");
        File.WriteAllText(projectConfig, "model = 'override'\n");
        var nested = Directory.CreateDirectory(Path.Combine(Root, "repo", "src")).FullName;
        Assert.Throws<InvalidOperationException>(() => Paths.Resolve(new(ProjectDirectory: nested), managing: true));
        Assert.Equal("model = 'override'\n", File.ReadAllText(projectConfig));
        Assert.False(File.Exists(Config));
        Assert.Empty(secrets.Values);
        Assert.Equal(0, helperLookups);
    }

    [Theory]
    [InlineData("https://api.beeaicloud.com/v1", true)]
    [InlineData("https://api.beeaicloud.com:443/v1/", true)]
    [InlineData("http://api.beeaicloud.com/v1", false)]
    [InlineData("https://api.beeaicloud.com:444/v1", false)]
    [InlineData("https://user@api.beeaicloud.com/v1", false)]
    [InlineData("https://api.beeaicloud.com/v1?trace=1", false)]
    [InlineData("https://api.beeaicloud.com/alt/../v1", false)]
    [InlineData("https://api.beeaicloud.com.invalid/v1", false)]
    public void IndependentConnectRequiresTheBeeBridgeGateway(string url, bool allowed)
    {
        var route = new CodexToml(Utf8(LegacyRoute(false).Replace(CodexRouteManager.Gateway, url, StringComparison.Ordinal)));
        Assert.Equal(allowed, CodexRouteManager.LegacyBeeBridge(route));
    }

    [Theory]
    [InlineData(null, true)]
    [InlineData("openai", true)]
    [InlineData("third", true)]
    [InlineData("unconfigured", false)]
    public void IndependentConnectRecognizesAValidDormantLegacyEntry(string? selectedProvider, bool allowed)
    {
        var route = new CodexToml(Utf8(LegacyRoute(inline: false, selectedProvider: selectedProvider)));
        Assert.Equal(allowed, CodexRouteManager.LegacyBeeBridge(route));
    }

    [Theory]
    [InlineData("http://proxy.example/v1")]
    [InlineData("https://user@proxy.example/v1")]
    [InlineData("https://proxy.example/v1?unexpected=1")]
    public void DormantLegacyEntryDoesNotEnableAnAbnormalActiveRoute(string url)
    {
        var route = new CodexToml(Utf8(LegacyRoute(inline: false, selectedProvider: "third").Replace("https://proxy.example/v1", url, StringComparison.Ordinal)));
        Assert.False(CodexRouteManager.LegacyBeeBridge(route));
    }

    [Theory]
    [InlineData("env_key = 'BEEBRIDGE_API_KEY'", true)]
    [InlineData("env_key = 'BEEBRIDGE_API_KEY'\nrequires_openai_auth = false", true)]
    [InlineData("env_key = 'BEEBRIDGE_API_KEY'\nhttp_headers = { 'X-Client' = 'fixture' }", true)]
    [InlineData("auth = { command = $HELPER, args = ['credential', '--id', '73137c4b-ceed-4163-b3ed-c8d9d2648be5'] }", true)]
    [InlineData("env_key = 'BEEBRIDGE_API_KEY'\nauth = { command = $HELPER }", false)]
    [InlineData("env_key = 'BEEBRIDGE_API_KEY'\nexperimental_bearer_token = 'synthetic'", false)]
    [InlineData("auth = { command = $HELPER }\nrequires_openai_auth = true", false)]
    [InlineData("env_key = 'BEEBRIDGE_API_KEY'\nenv_http_headers = { 'aUtHoRiZaTiOn' = 'SECOND_AUTH' }", false)]
    [InlineData("auth = { command = 'relative.exe' }", false)]
    [InlineData("auth = { command = $HELPER, args = [false] }", false)]
    public void LegacyProviderRequiresCompatibleAuthentication(string auth, bool allowed)
    {
        string original = LegacyRoute(false).Replace("env_key = 'LEGACY_BEEBRIDGE_API_KEY'", auth, StringComparison.Ordinal)
            .Replace("$HELPER", CodexToml.Quote(Helper("release")), StringComparison.Ordinal);
        Assert.Equal(allowed, CodexRouteManager.LegacyBeeBridge(new CodexToml(Utf8(original))));
    }

    [Theory]
    [InlineData("model = 'pinned'", false, false)]
    [InlineData("model_provider = 'beebridge_desktop'", false, false)]
    [InlineData("model_provider = 'beebridge'", true, false)]
    [InlineData("model_provider = 'beebridge'", false, true)]
    [InlineData("model_provider = 'beebridge'\nmodel = 'profile-model'", true, true)]
    public void IndependentConnectDoesNotChangeInheritedProfileRouting(string profile, bool changesModel, bool allowed)
    {
        var document = new CodexToml(Utf8($"[profiles.team]\n{profile}\n"));
        if (allowed) CodexRouteManager.CheckIndependentProfiles(document, changesModel);
        else Assert.Throws<InvalidOperationException>(() => CodexRouteManager.CheckIndependentProfiles(document, changesModel));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AliasEditorKeepsLegacyProviderProfileMcpAndCommentsByteForByte(bool inline)
    {
        const string alias = CodexRouteManager.IndependentProvider;
        var original = new CodexToml(Bom(LegacyRoute(inline)));
        var editor = new CodexRouteTomlEditor(original);
        editor.RootString("model_provider", alias);
        editor.AddProvider(Helper("release"), "[\"credential\", \"--id\", \"73137c4b-ceed-4163-b3ed-c8d9d2648be5\"]", alias);
        var applied = new CodexToml(editor.Finish());
        Assert.Equal("BeeBridge Desktop", applied.Get("model_providers", alias, "name")?.Value);
        Assert.Null(applied.Get("model_providers", alias, "model_catalog_url"));
        Assert.Equal("LEGACY_BEEBRIDGE_API_KEY", applied.Get("model_providers", "beebridge", "env_key")?.Value);
        var restore = new CodexRouteTomlEditor(applied);
        restore.RestoreRootString("model_provider", original);
        restore.RemoveProvider(alias, hadProviders: true);
        // An appended section begins after the original newline. Only original bytes matter on an exact journal restore.
        var restored = new CodexToml(restore.Finish());
        Assert.Equal(original.Text, restored.Text);
    }

    [WindowsTheory]
    [InlineData(false, "beebridge")]
    [InlineData(true, "beebridge")]
    [InlineData(true, "openai")]
    [InlineData(false, null)]
    [InlineData(false, "third")]
    public void IndependentConnectionRotatesAndRestoresWithoutTouchingTheLegacyCredential(bool inline, string? selectedProvider) => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        Directory.CreateDirectory(DefaultHome);
        string baseline = LegacyRoute(inline, selectedProvider);
        byte[] original = Bom(baseline);
        File.WriteAllBytes(Config, original);
        var acl = ReadRouteOwnerAndDacl();
        var auth = Path.Combine(DefaultHome, "auth.json");
        File.WriteAllText(auth, "{\"fixture\":true}");
        string oldCredential = $"route/{Guid.NewGuid():D}";
        secrets.Write(oldCredential, "synthetic-legacy-credential");
        var manager = Manager("release", other: "preview");
        var work = new ToolWorkspaceBinding(123, Guid.NewGuid().ToString("D"), "默认工作 Key · ****2222",
            Guid.NewGuid().ToString("D"), Guid.NewGuid().ToString("D"), "246", "合成企业", new string('a', 32));

        var preview = manager.PreviewBinding(new());
        Assert.True(preview.PreservesOriginalBeeBridge);
        Assert.Equal("existing-model", preview.FixedModel);
        Assert.Contains(preview.Changes, item => item is { Field: "model_provider", After: "beebridge_desktop" } && item.Before == selectedProvider);
        Assert.DoesNotContain(preview.Changes, item => item.Field.StartsWith("model_providers.beebridge.", StringComparison.Ordinal));
        Assert.Equal(original, File.ReadAllBytes(Config));
        Assert.Equal(0, helperLookups);
        Assert.Single(secrets.Values);

        manager.ConfirmConnect(preview, Key, work);
        var status = manager.Inspect(new());
        Assert.True(status.CanRestore, status.Notice);
        Assert.Equal(work, status.WorkspaceBinding?.Current);
        Assert.Equal(acl, ReadRouteOwnerAndDacl());
        Assert.Equal(CodexRouteSource.OtherBeeBridgeChannel, Manager("preview", other: "release").Inspect(new()).Source);
        var first = Assert.Single(manager.ReferencedBindings());
        var rotate = manager.PreviewBinding(new());
        manager.ConfirmConnect(rotate, NextKey, work);
        Assert.NotEqual(first, Assert.Single(manager.ReferencedBindings()));
        Assert.Equal(NextKey, secrets.Read($"route/{manager.ReferencedBindings().Single():D}"));
        Assert.Equal(Key, secrets.Read($"route/{first:D}"));

        string addition = "\r\n[features.custom]\r\nnew_feature = true\r\n";
        File.AppendAllText(Config, addition);
        var offline = Manager("release", other: "preview");
        var restore = offline.PreviewRestore(preview.Scope);
        Assert.True(restore.PreservesOriginalBeeBridge);
        offline.ConfirmRestore(restore);
        Assert.Equal(Bom(baseline + addition), File.ReadAllBytes(Config));
        Assert.Equal(acl, ReadRouteOwnerAndDacl());
        Assert.Equal("{\"fixture\":true}", File.ReadAllText(auth));
        Assert.Empty(offline.ActiveScopes());
        Assert.Equal("synthetic-legacy-credential", Assert.Single(secrets.Values).Value);
        Assert.Equal("synthetic-legacy-credential", secrets.Read(oldCredential));
    });

    [WindowsFact]
    public void IndependentPreflightRejectsAnOccupiedAliasAndRechecksBeforeSaving() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        Directory.CreateDirectory(DefaultHome);
        const string occupied = "[model_providers.beebridge_desktop]\r\nname = 'personal'\r\n";
        string original = LegacyRoute(inline: false, selectedProvider: "openai");
        File.WriteAllText(Config, original);
        var manager = Manager();
        var preview = manager.PreviewBinding(new());
        File.AppendAllText(Config, "# 外部修改\r\n");
        Assert.Throws<RouteConflictException>(() => manager.ConfirmConnect(preview, Key));
        File.WriteAllText(Config, original + occupied);
        Assert.Contains("beebridge_desktop", Assert.Throws<InvalidOperationException>(() => manager.PreviewBinding(new())).Message);
        Assert.Throws<InvalidOperationException>(() => manager.ConfirmConnect(preview, Key));
        Assert.Equal(original + occupied, File.ReadAllText(Config));
        string conflictingAuth = original + "[model_providers.beebridge.auth]\r\ncommand = " + CodexToml.Quote(Helper("release")) + "\r\n";
        File.WriteAllText(Config, conflictingAuth);
        Assert.Contains("认证方式", Assert.Throws<InvalidOperationException>(() => manager.PreviewBinding(new())).Message);
        Assert.Throws<InvalidOperationException>(() => manager.ConfirmConnect(preview, Key));
        Assert.Equal(conflictingAuth, File.ReadAllText(Config));
        Assert.Empty(secrets.Values);
        Assert.Equal(0, helperLookups);
    });

    [WindowsFact]
    public void IndependentPreflightRejectsUnsafeOwnerOrAccessBeforeOpeningTheBrowser() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        Directory.CreateDirectory(DefaultHome);
        File.WriteAllText(Config, LegacyRoute(false));
        var file = new FileInfo(Config);
        var acl = file.GetAccessControl();
        acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null),
            FileSystemRights.WriteData, AccessControlType.Allow));
        file.SetAccessControl(acl);
        Assert.Throws<UnauthorizedAccessException>(() => Manager().PreviewBinding(new()));
        Assert.Equal(LegacyRoute(false), File.ReadAllText(Config));
        Assert.Empty(secrets.Values);
        Assert.Equal(0, helperLookups);
    });

    private static string LegacyRoute(bool inline, string? selectedProvider = "beebridge")
    {
        string selection = selectedProvider is null ? "" : $"model_provider = '{selectedProvider}' # 原接入\r\n";
        const string fields = "base_url = 'https://api.beeaicloud.com/v1', env_key = 'LEGACY_BEEBRIDGE_API_KEY', wire_api = 'responses'";
        const string third = "base_url = 'https://proxy.example/v1'";
        string providers = inline ? $"model_providers = {{ beebridge = {{ {fields} }}, third = {{ {third} }} }} # 保留表\r\n"
            : "[model_providers.beebridge]\r\n" + fields.Replace(", ", "\r\n", StringComparison.Ordinal) + $"\r\n[model_providers.third]\r\n{third}\r\n";
        return "# 保留原配置\r\n" + selection + "model = 'existing-model'\r\n" + providers +
            "[profiles.original]\r\nmodel_provider = 'beebridge'\r\n[mcp_servers.keep]\r\ncommand = 'keep'\r\n";
    }

    [WindowsFact]
    public void WorkKeyRotationPreservesAdvancedSettingsAndRestoresTheOriginalRoute()
    {
        Directory.CreateDirectory(DefaultHome);
        byte[] original = Bom("model = 'official-model' # keep\r\n[projects.'C:\\Work']\r\ntrust_level = 'trusted'\r\n");
        File.WriteAllBytes(Config, original);
        var manager = Manager();
        var personal = new ToolWorkspaceBinding(123, "42", "个人 Key · ****1111");
        var work = new ToolWorkspaceBinding(123, Guid.NewGuid().ToString("D"), "研发 · ****2222", Guid.NewGuid().ToString("D"),
            Guid.NewGuid().ToString("D"), "246", "澄光科技", new string('a', 32));

        manager.ConfirmConnect(manager.PreviewConnect(new(), "beebridge-model"), Key, personal);
        var before = File.ReadAllBytes(Config);
        var first = Assert.Single(secrets.Values.Keys, name => name.StartsWith("route/", StringComparison.Ordinal));
        var preview = manager.PreviewBinding(new());
        Assert.Equal("beebridge-model", preview.FixedModel);
        manager.ConfirmConnect(preview, NextKey, work);

        var status = manager.Inspect(new());
        Assert.Equal(work, status.WorkspaceBinding?.Current);
        Assert.Equal(personal, status.WorkspaceBinding?.Previous);
        Assert.Equal(Key, secrets.Read(first));
        var second = Assert.Single(secrets.Values.Keys, name => name.StartsWith("route/", StringComparison.Ordinal) && name != first);
        Assert.Equal(NextKey, secrets.Read(second));
        Assert.Equal(Encoding.UTF8.GetString(before).Replace(first[6..], second[6..], StringComparison.Ordinal),
            Encoding.UTF8.GetString(File.ReadAllBytes(Config)));

        Assert.Throws<RouteConflictException>(() => manager.ConfirmConnect(preview, Key, personal));
        manager.ConfirmRestore(manager.PreviewRestore(new CodexContext()));
        Assert.Equal(original, File.ReadAllBytes(Config));
        Assert.Empty(secrets.Values);
    }

    [WindowsFact]
    public void ForeignHelperIsRecognizedBeforeAnyJournalOrCredentialAccess()
    {
        Directory.CreateDirectory(DefaultHome);
        var existing = SeedForeignProvider("preview");
        var release = Manager();
        Assert.True(Manager("preview").ReferencesInstalledHelper(new CodexContext()));
        Assert.False(release.ReferencesInstalledHelper(new CodexContext()));
        Assert.Contains("其他蜂桥", Assert.Throws<InvalidOperationException>(() => release.PreviewConnect(new())).Message);
        Assert.Equal(existing, File.ReadAllText(Config));
        Assert.Equal(0, helperLookups);
        Assert.Empty(secrets.Values);
        File.WriteAllText(Config, "profile = 'legacy'\n");
        Assert.Throws<InvalidOperationException>(() => release.PreviewConnect(new()));
        Assert.Equal("profile = 'legacy'\n", File.ReadAllText(Config));
    }

    [WindowsFact]
    public void ConnectRotateFollowAndOfflineRestorePreserveTheOriginalConfigAndAuth() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        const string original = "# retained\r\nmodel = 'original-model'  # model note\r\nmodel_provider = 'third'\r\n" +
            "review_model = 'keep-review'\r\n[model_providers.third]\r\nbase_url = 'https://third.example/v1'\r\n" +
            "env_key = 'THIRD_PARTY_KEY'\r\nunknown_setting = { flag = true }";
        Directory.CreateDirectory(DefaultHome);
        File.WriteAllBytes(Config, Bom(original));
        string auth = Path.Combine(DefaultHome, "auth.json");
        File.WriteAllText(auth, "{\"fixture\":\"existing signed-in account\"}");
        var manager = Manager();
        Assert.Equal(CodexRouteSource.Other, manager.Inspect(new()).Source);
        Assert.Null(manager.Inspect(new()).ManagedConfig);
        var preview = manager.PreviewConnect(new(), "chosen-model");
        Assert.Contains(preview.Changes, change => change is { Field: "model", Before: "original-model", After: "chosen-model" });
        Assert.Contains(preview.Changes, change => change.Field.EndsWith(".auth.command", StringComparison.Ordinal) && change.After == Helper("release"));
        Assert.Equal(Bom(original), File.ReadAllBytes(Config));
        Assert.Empty(manager.ActiveScopes());
        Assert.Equal(0, helperLookups);
        Assert.Empty(secrets.Values);
        manager.ConfirmConnect(preview, Key);
        var previous = Assert.Single(secrets.Values);
        Assert.Equal(Key, previous.Value);
        Assert.True(Guid.TryParseExact(previous.Key[6..], "D", out _));
        Assert.StartsWith("route/", previous.Key);
        var applied = File.ReadAllBytes(Config);
        Assert.Equal(Bom(original)[..3], applied[..3]);
        string patched = Encoding.UTF8.GetString(applied[3..]);
        Assert.Contains("model = \"chosen-model\"  # model note\r\n", patched);
        Assert.Contains("review_model = 'keep-review'\r\n[model_providers.third]\r\nbase_url = 'https://third.example/v1'\r\n" +
            "env_key = 'THIRD_PARTY_KEY'\r\nunknown_setting = { flag = true }\r\n", patched);
        Assert.DoesNotContain(Key, patched);
        Assert.Equal(CodexRouteSource.BeeBridge, manager.Inspect(new()).Source);
        Assert.Equal(Config, manager.Inspect(new()).ManagedConfig);
        manager.ConfirmConnect(manager.PreviewConnect(new()), NextKey);
        Assert.Null(secrets.Read(previous.Key));
        Assert.Equal(NextKey, Assert.Single(secrets.Values).Value);
        Assert.Contains("model = 'original-model'  # model note\r\n", File.ReadAllText(Config));
        var offline = Manager();
        var scope = Assert.Single(offline.ActiveScopes());
        var restore = offline.PreviewRestore(scope);
        Assert.Equal(Config, restore.Target);
        Assert.Contains(restore.Changes, change => change is { Field: "model_provider", Before: "beebridge", After: "third" });
        offline.ConfirmRestore(restore);
        Assert.Equal(Bom(original), File.ReadAllBytes(Config));
        Assert.Equal("{\"fixture\":\"existing signed-in account\"}", File.ReadAllText(auth));
        Assert.Empty(offline.ActiveScopes());
        Assert.Empty(secrets.Values);
        Assert.Equal(2, helperLookups);
    });

    [WindowsTheory]
    [InlineData(false)]
    [InlineData(true)]
    public void InspectAndRestorePreserveDesktopChangesToAnExistingConfig(bool legacyJournal) => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        Directory.CreateDirectory(DefaultHome);
        const string original = "# 用户配置\r\nmodel = 'original-model'\r\nmodel_provider = 'openai'  # provider note\r\n";
        File.WriteAllBytes(Config, Bom(original));
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        if (legacyJournal)
        {
            string path = Assert.Single(Directory.GetFiles(Path.Combine(Root, "release", "routes"), "*.journal"));
            string context = path.ToUpperInvariant();
            var journal = JsonNode.Parse(RouteDpapi.Unprotect(File.ReadAllBytes(path), context))!.AsObject();
            journal["Schema"] = 1;
            File.WriteAllBytes(path, RouteDpapi.Protect(Utf8(journal.ToJsonString()), context));
        }

        const string rootSettings = "model_reasoning_effort = 'high'\r\n";
        const string desktopSettings = "[features.custom]\r\nnew_feature = true # keep this\r\n" +
            "[projects.'C:\\Example']\r\ntrust_level = 'trusted'\r\n";
        string edited = rootSettings + File.ReadAllText(Config)
            .Replace("'original-model'", "'desktop-model'", StringComparison.Ordinal)
            .Replace("model_provider = \"beebridge\"", "'model_provider' = 'beebridge'", StringComparison.Ordinal)
            .Replace("timeout_ms = 5000", "timeout_ms = 5_000", StringComparison.Ordinal) + desktopSettings;
        File.WriteAllBytes(Config, Bom(edited));

        Assert.Throws<RouteConflictException>(() => Journal("release").PreviewRestore(connect.Scope));
        var status = manager.Inspect(new());
        Assert.True(status.CanRestore, status.Notice);
        Assert.Equal(CodexRouteSource.BeeBridge, status.Source);
        Assert.Equal(Config, status.ManagedConfig);
        var offline = Manager();
        var restore = offline.PreviewRestore(connect.Scope);
        Assert.DoesNotContain(restore.Changes, change => change.Field == "model");
        offline.ConfirmRestore(restore);
        string restored = File.ReadAllText(Config);
        Assert.Contains(rootSettings + "# 用户配置\r\nmodel = 'desktop-model'\r\n'model_provider' = 'openai'  # provider note\r\n", restored);
        Assert.EndsWith(desktopSettings, restored);
        Assert.Equal(Bom(restored), File.ReadAllBytes(Config));
        Assert.Null(new CodexToml(File.ReadAllBytes(Config)).Get("model_providers", "beebridge"));
        Assert.Empty(offline.ActiveScopes());
        Assert.Empty(secrets.Values);
    });

    [WindowsFact]
    public void RotateAndRestoreFromAnOriginallyMissingConfigKeepTheNewModel() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var manager = Manager();
        var first = manager.PreviewConnect(new());
        manager.ConfirmConnect(first, Key);
        const string desktopModel = "model = 'desktop-model' # added by Codex\n";
        const string desktopSettings = "[windows]\nsandbox = 'elevated'\n";
        File.WriteAllText(Config, desktopModel + File.ReadAllText(Config) + desktopSettings);
        var previous = Assert.Single(secrets.Values);

        manager.ConfirmConnect(manager.PreviewConnect(new(), "pinned-model"), NextKey);
        Assert.Null(secrets.Read(previous.Key));
        Assert.Equal(NextKey, Assert.Single(secrets.Values).Value);
        Assert.Contains("model = \"pinned-model\" # added by Codex\n", File.ReadAllText(Config));

        var offline = Manager();
        var restore = offline.PreviewRestore(first.Scope);
        Assert.Contains(restore.Changes, change => change is { Field: "model", Before: "pinned-model", After: "desktop-model" });
        offline.ConfirmRestore(restore);
        var preserved = File.ReadAllBytes(Config);
        Assert.StartsWith(desktopModel, File.ReadAllText(Config));
        Assert.EndsWith(desktopSettings, File.ReadAllText(Config));

        offline.ConfirmConnect(offline.PreviewConnect(new()), Key);
        offline.ConfirmRestore(offline.PreviewRestore(first.Scope));
        Assert.Equal(preserved, File.ReadAllBytes(Config));
        Assert.Empty(offline.ActiveScopes());
        Assert.Empty(secrets.Values);
    });

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void RefreshRemovesOnlyTheOldManagedCatalog(bool inline)
    {
        const string original = "model_providers.user.model_catalog_url = 'https://example.org/mine'\n";
        const string catalog = "model_catalog_url = 'https://api.beeaicloud.com/v1/models'";
        string provider = inline ? "model_providers.beebridge = { " + catalog + ", requires_openai_auth = false }\n"
            : "[model_providers.beebridge]\n" + catalog + "\nrequires_openai_auth = false\n";
        var editor = new CodexRouteTomlEditor(new CodexToml(Utf8(original + provider)));
        editor.UpgradeProvider("beebridge");
        var updated = new CodexToml(editor.Finish());
        Assert.Null(updated.Get("model_providers", "beebridge", "model_catalog_url"));
        Assert.True(updated.Get("model_providers", "beebridge", "requires_openai_auth")!.Value is false);
        Assert.Equal("https://example.org/mine", updated.Get("model_providers", "user", "model_catalog_url")?.Value);
    }

    [WindowsFact]
    public void AddCodexOptionsPreservesExistingValuesAndLaterSearchEdits() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        Directory.CreateDirectory(DefaultHome);
        const string initial = "model = 'gpt-6.3-astra'\nreview_model = 'my-review'\nfeatures = { goals = false, other = 1 }\n" +
            "[sandbox_workspace_write]\nnetwork_access = false # keep\n";
        File.WriteAllText(Config, initial);
        var manager = Manager();
        manager.ConfirmConnect(manager.PreviewConnect(new()), Key);
        var applied = new CodexToml(File.ReadAllBytes(Config));
        Assert.Equal("my-review", applied.Get("review_model")!.Value);
        Assert.Equal("live", applied.Get("web_search")!.Value);
        Assert.True(applied.Get("sandbox_workspace_write", "network_access")!.Value is false);
        Assert.True(applied.Get("features", "goals")!.Value is false);
        Assert.True(applied.Get("features", "image_generation")!.Value is true);
        Assert.True(applied.Get("features", "api_key_model_discovery")!.Value is true);
        Assert.Null(applied.Get("model_providers", "http_headers"));
        Assert.Null(applied.Get("model_providers", "beebridge", "model_catalog_url"));
        Assert.True(applied.Get("model_providers", "beebridge", "requires_openai_auth")!.Value is false);
        Assert.Equal("local-image-extension", applied.Get("model_providers", "beebridge", "http_headers", "x-openai-actor-authorization")!.Value);
        File.WriteAllText(Config, applied.Text.Replace("web_search = \"live\"", "web_search = 'cached'", StringComparison.Ordinal));
        manager.ConfirmConnect(manager.PreviewConnect(new()), NextKey);
        manager.ConfirmRestore(manager.PreviewRestore(new CodexContext()));
        var restored = new CodexToml(File.ReadAllBytes(Config));
        Assert.Equal("cached", restored.Get("web_search")!.Value);
        Assert.Equal("gpt-6.3-astra", restored.Get("model")!.Value);
        Assert.True(CodexToml.SameValue(new CodexToml(Utf8(initial)).Get("features"), restored.Get("features")));
        Assert.Null(restored.Get("model_providers", "beebridge"));
    });

    [WindowsFact]
    public void RestoreRemovesAnInlineProviderWhileKeepingOtherEntriesVerbatim() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        Directory.CreateDirectory(DefaultHome);
        File.WriteAllText(Config, "model_providers = { first = { base_url = 'https://first.example/v1' } }\n");
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);

        var connected = new CodexToml(File.ReadAllBytes(Config));
        var provider = connected.Get("model_providers", "beebridge")!;
        Assert.Equal("gpt-6.2-sol", connected.Get("review_model")!.Value);
        Assert.True(connected.Get("sandbox_workspace_write", "network_access")!.Value is true);
        Assert.True(connected.Get("features", "goals")!.Value is true);
        const string retained = "first = { base_url = 'https://first.example/v1' }, 'second.provider' = { x = 1_000 }";
        File.WriteAllText(Config, "model_provider = 'beebridge'\nmodel_providers = { " + retained +
            ", 'beebridge' = " + connected.Raw(provider) + " } # keep\n");

        manager.ConfirmRestore(manager.PreviewRestore(connect.Scope));
        Assert.Equal("model_providers = { " + retained + " } # keep\n", File.ReadAllText(Config));
    });

    [WindowsTheory]
    [InlineData("model_provider = \"beebridge\"", "model_provider = 'openai'")]
    [InlineData("model = \"pinned-model\"", "model = 'different-model'")]
    [InlineData("name = \"BeeBridge\"", "name = 'Modified'")]
    [InlineData("base_url = \"https://api.beeaicloud.com/v1\"", "base_url = 'https://proxy.example/v1'")]
    [InlineData("wire_api = \"responses\"", "wire_api = 'chat'")]
    [InlineData("timeout_ms = 5000", "timeout_ms = 5000.0")]
    [InlineData("refresh_interval_ms = 0", "refresh_interval_ms = 0\nenv_key = 'FOREIGN_KEY'")]
    [InlineData("\"--id\"", "\"--other-id\"")]
    public void ManagedValueChangesStillBlockRestoreAndReconnect(string oldSetting, string changedSetting) => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var manager = Manager();
        var connect = manager.PreviewConnect(new(), "pinned-model");
        manager.ConfirmConnect(connect, Key);
        string bytes = File.ReadAllText(Config);
        Assert.Contains(oldSetting, bytes);
        string changed = bytes.Replace(oldSetting, changedSetting, StringComparison.Ordinal);
        File.WriteAllText(Config, changed);

        Assert.False(manager.Inspect(new()).CanRestore);
        Assert.Throws<RouteConflictException>(() => manager.PreviewRestore(connect.Scope));
        Assert.Throws<RouteConflictException>(() => manager.PreviewConnect(new()));
        Assert.Equal(changed, File.ReadAllText(Config));
        Assert.Equal(Key, Assert.Single(secrets.Values).Value);
        Assert.Equal(connect.Scope, Assert.Single(manager.ActiveScopes()));
    });

    [WindowsFact]
    public void AnOtherwiseValidBindingIdFromAnotherRouteIsRejected() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        var binding = Assert.Single(secrets.Values);
        string changed = File.ReadAllText(Config).Replace(binding.Key["route/".Length..], Guid.NewGuid().ToString("D"), StringComparison.Ordinal);
        File.WriteAllText(Config, changed);

        Assert.False(manager.Inspect(new()).CanRestore);
        Assert.Throws<RouteConflictException>(() => manager.PreviewRestore(connect.Scope));
        Assert.Throws<RouteConflictException>(() => manager.PreviewConnect(new()));
        Assert.Equal(changed, File.ReadAllText(Config));
        Assert.Equal(binding, Assert.Single(secrets.Values));
    });

    [WindowsTheory]
    [InlineData(true, false)]
    [InlineData(true, true)]
    [InlineData(false, false)]
    public void UnmanagedChangesCannotBypassParentOrAclChecks(bool replaceParent, bool newConfig) => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        Directory.CreateDirectory(DefaultHome);
        if (!newConfig) File.WriteAllText(Config, "model = 'existing'\n");
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        File.AppendAllText(Config, "[features.custom]\nnew_feature = true\n");
        var edited = File.ReadAllBytes(Config);
        if (replaceParent)
        {
            Directory.Move(DefaultHome, DefaultHome + "-previous");
            Directory.CreateDirectory(DefaultHome);
            File.WriteAllBytes(Config, edited);
        }
        else
        {
            var config = new FileInfo(Config);
            var acl = config.GetAccessControl();
            acl.SetAccessRuleProtection(isProtected: true, preserveInheritance: true);
            config.SetAccessControl(acl);
        }

        Assert.False(manager.Inspect(new()).CanRestore);
        Assert.Throws<RouteConflictException>(() => manager.PreviewRestore(connect.Scope));
        Assert.Throws<RouteConflictException>(() => manager.PreviewConnect(new()));
        Assert.Equal(edited, File.ReadAllBytes(Config));
        Assert.Equal(Key, Assert.Single(secrets.Values).Value);
    });

    [WindowsFact]
    public void MissingCustomConfigIsCreatedOnlyAtConfirmationAndUninstallRestoresTheRecordedScope() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var manager = Manager();
        var custom = Path.Combine(Root, "custom config");
        environment["CODEX_HOME"] = custom;
        var preview = manager.PreviewConnect(new());
        Assert.False(Directory.Exists(custom));
        Assert.Contains(preview.Changes, change => change.Field == "model_provider");
        Assert.DoesNotContain(preview.Changes, change => change.Field == "model");
        manager.ConfirmConnect(preview, Key);
        Assert.DoesNotContain("\nmodel =", File.ReadAllText(preview.Target));
        environment["CODEX_HOME"] = Path.Combine(Root, "new preference");
        var restore = Manager();
        string scope = Assert.Single(restore.ActiveScopes());
        Assert.Single(restore.ReferencedBindings());
        restore.ConfirmRestore(restore.PreviewRestore(scope));
        Assert.False(File.Exists(preview.Target));
        Assert.False(Directory.Exists(environment["CODEX_HOME"]));
        Assert.Empty(secrets.Values);
        Assert.Equal(1, helperLookups);
    });

    [WindowsFact]
    public void FreshConfigCanConnectRotateAndRestoreWithTheDefaultTokenOwner()
    {
        var manager = Manager();
        var preview = manager.PreviewConnect(new());
        Assert.False(Directory.Exists(DefaultHome));
        manager.ConfirmConnect(preview, Key);

        var createdSecurity = ReadRouteOwnerAndDacl();
        RotateAndAssertOnlyBindingChanges(manager);
        Assert.Equal(createdSecurity, ReadRouteOwnerAndDacl());

        var offline = Manager();
        offline.ConfirmRestore(offline.PreviewRestore(Assert.Single(offline.ActiveScopes())));
        Assert.False(File.Exists(Config));
        Assert.Empty(offline.ActiveScopes());
        Assert.Empty(secrets.Values);
    }

    [WindowsTheory]
    [InlineData(true)]
    [InlineData(false)]
    public void DesktopReplacementPreservesRestrictedSecurityForACreatedConfig(bool inherited)
    {
        using var identity = WindowsIdentity.GetCurrent();
        var user = Assert.IsType<SecurityIdentifier>(identity.User);
        var defaultOwner = Assert.IsType<SecurityIdentifier>(identity.Owner);
        var home = Directory.CreateDirectory(DefaultHome);
        var security = home.GetAccessControl(AccessControlSections.Access);
        foreach (var trustee in new[] { WellKnownSidType.LocalSystemSid, WellKnownSidType.BuiltinAdministratorsSid })
            security.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(trustee, null), FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        home.SetAccessControl(security);

        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        Assert.Equal(user, new FileInfo(Config).GetAccessControl(AccessControlSections.Owner).GetOwner(typeof(SecurityIdentifier)));
        var privateSecurity = ReadRouteOwnerAndDacl();
        const string desktopModel = "model = 'desktop-model' # retained\n";
        const string desktopSettings = "[windows]\nsandbox = 'elevated'\n";
        if (!inherited)
        {
            // Rebase before the ACL changes so the journal has a nonempty baseline and a private DACL.
            File.AppendAllText(Config, desktopSettings);
            manager.ConfirmConnect(manager.PreviewConnect(new()), NextKey);
        }

        string edited = desktopModel + File.ReadAllText(Config) + (inherited ? desktopSettings : "");
        ReplaceConfig(edited, inherited ? null : $"D:P(A;;FA;;;{user})(A;;FR;;;SY)(A;;FA;;;BA)");
        var replacementSecurity = ReadRouteOwnerAndDacl();
        Assert.NotEqual(privateSecurity.Config, replacementSecurity.Config);
        var replacement = new FileInfo(Config).GetAccessControl(OwnerAndDacl);
        Assert.Equal(defaultOwner, replacement.GetOwner(typeof(SecurityIdentifier)));
        Assert.Equal(!inherited, replacement.AreAccessRulesProtected);
        Assert.Throws<RouteConflictException>(() => Journal("release").PreviewRestore(connect.Scope));
        var status = manager.Inspect(new());
        Assert.True(status.CanRestore, status.Notice);

        if (!inherited)
        {
            manager.ConfirmConnect(manager.PreviewConnect(new(), "pinned-model"), Key);
            Assert.Equal(Key, Assert.Single(secrets.Values).Value);
            Assert.Equal(replacementSecurity, ReadRouteOwnerAndDacl());
        }

        var offline = Manager();
        offline.ConfirmRestore(offline.PreviewRestore(connect.Scope));
        Assert.StartsWith(desktopModel, File.ReadAllText(Config));
        Assert.EndsWith(desktopSettings, File.ReadAllText(Config));
        Assert.Null(new CodexToml(File.ReadAllBytes(Config)).Get("model_providers", "beebridge"));
        Assert.Equal(replacementSecurity, ReadRouteOwnerAndDacl());
        Assert.Empty(offline.ActiveScopes());
        Assert.Empty(secrets.Values);
    }

    [WindowsTheory]
    [InlineData(FileSystemRights.ReadData)]
    [InlineData(FileSystemRights.WriteData)]
    public void DesktopReplacementForACreatedConfigRejectsGrantsToEveryone(FileSystemRights grant)
    {
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        File.AppendAllText(Config, "[features.custom]\nnew_feature = true\n");
        var file = new FileInfo(Config);
        var acl = file.GetAccessControl();
        acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null), grant, AccessControlType.Allow));
        file.SetAccessControl(acl);
        byte[] edited = File.ReadAllBytes(Config);
        var error = grant == FileSystemRights.ReadData ? typeof(RouteConflictException) : typeof(UnauthorizedAccessException);

        Assert.False(manager.Inspect(new()).CanRestore);
        Assert.Throws(error, () => manager.PreviewRestore(connect.Scope));
        Assert.Throws(error, () => manager.PreviewConnect(new()));
        Assert.Equal(edited, File.ReadAllBytes(Config));
        Assert.Equal(Key, Assert.Single(secrets.Values).Value);
        Assert.Equal(connect.Scope, Assert.Single(manager.ActiveScopes()));
    }

    [WindowsFact]
    public void DesktopReplacementCanInheritReadAndExecuteFromTheProfile()
    {
        var home = Directory.CreateDirectory(DefaultHome);
        var security = home.GetAccessControl(AccessControlSections.Access);
        security.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier("S-1-5-21-11-22-33-1001"),
            FileSystemRights.ReadAndExecute, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
            PropagationFlags.None, AccessControlType.Allow));
        home.SetAccessControl(security);
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        ReplaceConfig(File.ReadAllText(Config) + "[windows]\nsandbox = 'elevated'\n");
        var expected = ReadRouteOwnerAndDacl();
        manager.ConfirmRestore(manager.PreviewRestore(connect.Scope));
        Assert.Equal(expected, ReadRouteOwnerAndDacl());
        Assert.Contains("[windows]", File.ReadAllText(Config));
        Assert.Empty(manager.ActiveScopes());
    }

    [WindowsFact]
    public void APreexistingPrivateConfigStillRejectsRestrictedAclChanges()
    {
        using var identity = WindowsIdentity.GetCurrent();
        var user = Assert.IsType<SecurityIdentifier>(identity.User);
        var security = new FileSecurity();
        security.SetSecurityDescriptorSddlForm($"O:{user}D:P(A;;FA;;;{user})", OwnerAndDacl);
        Directory.CreateDirectory(DefaultHome);
        using (var file = new FileInfo(Config).Create(FileMode.CreateNew, FileSystemRights.FullControl, FileShare.None, 4096,
            FileOptions.None, security))
            file.Write(Utf8("model = 'existing'\n"));
        var privateSecurity = ReadRouteOwnerAndDacl();
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        Assert.Equal(privateSecurity, ReadRouteOwnerAndDacl());
        string edited = File.ReadAllText(Config) + "[features.custom]\nnew_feature = true\n";
        ReplaceConfig(edited);
        Assert.NotEqual(privateSecurity, ReadRouteOwnerAndDacl());

        Assert.False(manager.Inspect(new()).CanRestore);
        Assert.Throws<RouteConflictException>(() => manager.PreviewRestore(connect.Scope));
        Assert.Throws<RouteConflictException>(() => manager.PreviewConnect(new()));
        Assert.Equal(edited, File.ReadAllText(Config));
        Assert.Equal(Key, Assert.Single(secrets.Values).Value);
    }

    [WindowsFact]
    public void SameBytesWithARestrictedReplacementInvalidateReviewedPreviews()
    {
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        File.AppendAllText(Config, "[features.custom]\nnew_feature = true\n");
        var reconnect = manager.PreviewConnect(new());
        var restore = manager.PreviewRestore(connect.Scope);
        string edited = File.ReadAllText(Config);
        ReplaceConfig(edited);

        Assert.True(manager.Inspect(new()).CanRestore);
        Assert.Throws<RouteConflictException>(() => manager.ConfirmConnect(reconnect, NextKey));
        Assert.Throws<RouteConflictException>(() => manager.ConfirmRestore(restore));
        Assert.Equal(edited, File.ReadAllText(Config));
        Assert.Equal(Key, Assert.Single(secrets.Values).Value);
        Assert.Equal(1, helperLookups);
        manager.ConfirmRestore(manager.PreviewRestore(connect.Scope));
        Assert.EndsWith("[features.custom]\nnew_feature = true\n", File.ReadAllText(Config));
    }

    [WindowsFact]
    public void DefaultTokenOwnerStillRejectsPublicWrite()
    {
        Directory.CreateDirectory(DefaultHome);
        File.WriteAllText(Config, "# local config");
        var file = new FileInfo(Config);
        var acl = file.GetAccessControl();
        acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null),
            FileSystemRights.WriteData, AccessControlType.Allow));
        file.SetAccessControl(acl);
        var manager = Manager();
        var preview = manager.PreviewConnect(new());
        Assert.Throws<UnauthorizedAccessException>(() => manager.ConfirmConnect(preview, Key));
        Assert.Equal("# local config", File.ReadAllText(Config));
        Assert.Empty(secrets.Values);
    }

    [WindowsFact]
    public void ExistingConfigPreservesItsDefaultTokenOwnerDaclAndContents()
    {
        // Children of the LocalAppData fixture use the token's default owner, which can be Administrators.
        using var identity = WindowsIdentity.GetCurrent();
        var defaultOwner = Assert.IsType<SecurityIdentifier>(identity.Owner);
        byte[] original = Bom("# 用户配置\r\nmodel = 'official-model' # retained\r\nreview_model = 'keep-review'\r\n");
        Directory.CreateDirectory(DefaultHome);
        File.WriteAllBytes(Config, original);
        Assert.Equal(defaultOwner, new DirectoryInfo(DefaultHome).GetAccessControl(AccessControlSections.Owner)
            .GetOwner(typeof(SecurityIdentifier)));
        Assert.Equal(defaultOwner, new FileInfo(Config).GetAccessControl(AccessControlSections.Owner)
            .GetOwner(typeof(SecurityIdentifier)));
        var originalSecurity = ReadRouteOwnerAndDacl();

        var manager = Manager();
        manager.ConfirmConnect(manager.PreviewConnect(new()), Key);
        Assert.Equal(original, File.ReadAllBytes(Config)[..original.Length]);
        Assert.Equal(originalSecurity, ReadRouteOwnerAndDacl());

        RotateAndAssertOnlyBindingChanges(manager);
        Assert.Equal(originalSecurity, ReadRouteOwnerAndDacl());

        var offline = Manager();
        offline.ConfirmRestore(offline.PreviewRestore(Assert.Single(offline.ActiveScopes())));
        Assert.Equal(original, File.ReadAllBytes(Config));
        Assert.Equal(originalSecurity, ReadRouteOwnerAndDacl());
        Assert.Empty(offline.ActiveScopes());
        Assert.Empty(secrets.Values);
    }

    [WindowsFact]
    public void ASecondChannelCannotTakeOverAnActiveOrDriftedScope() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var previewSecrets = new MemorySecrets();
        var release = Manager("release", other: "preview");
        var preview = Manager("preview", other: "release", vault: previewSecrets);
        Directory.CreateDirectory(DefaultHome);
        const string original = "model = 'official-model'\n";
        File.WriteAllText(Config, original);
        var stale = preview.PreviewConnect(new());
        var first = release.PreviewConnect(new());
        release.ConfirmConnect(first, Key);
        Assert.Throws<InvalidOperationException>(() => preview.ConfirmConnect(stale, NextKey));
        Assert.Equal(1, helperLookups);
        var applied = File.ReadAllBytes(Config);
        Assert.Equal(CodexRouteSource.OtherBeeBridgeChannel, preview.Inspect(new()).Source);
        Assert.Throws<InvalidOperationException>(() => preview.PreviewConnect(new()));
        Assert.Empty(preview.ActiveScopes());
        Assert.False(preview.ReferencesInstalledHelper(new CodexContext()));
        Assert.True(release.ReferencesInstalledHelper(new CodexContext()));
        File.WriteAllText(Config, original); // The other channel still owns the original recovery scope.
        Assert.Throws<InvalidOperationException>(() => preview.PreviewConnect(new()));
        Assert.ThrowsAny<IOException>(() => release.PreviewRestore(first.Scope));
        Assert.Empty(previewSecrets.Values);
        Assert.Single(secrets.Values);
        File.WriteAllBytes(Config, applied);
        release.ConfirmRestore(release.PreviewRestore(first.Scope));
        var takeOver = preview.PreviewConnect(new());
        preview.ConfirmConnect(takeOver, NextKey);
        Assert.True(preview.ReferencesInstalledHelper(new CodexContext()));
        Assert.Empty(release.ActiveScopes());
        Assert.Empty(secrets.Values);
        preview.ConfirmRestore(preview.PreviewRestore(takeOver.Scope));
        Assert.Empty(previewSecrets.Values);
        Assert.Equal(original, File.ReadAllText(Config));
    });

    [WindowsFact]
    public void ConfirmationRechecksReviewedBytesAndPoliciesBeforeReadingTheHelper() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var manager = Manager();
        Directory.CreateDirectory(DefaultHome);
        File.WriteAllText(Config, "model = 'x'\n");
        var first = manager.PreviewConnect(new());
        File.AppendAllText(Config, "# another editor\n");
        Assert.Throws<RouteConflictException>(() => manager.ConfirmConnect(first, Key));
        var second = manager.PreviewConnect(new());
        environment["CODEX_MODEL"] = "override";
        Assert.Throws<InvalidOperationException>(() => manager.ConfirmConnect(second, Key));
        environment.Clear();
        Assert.Empty(secrets.Values);
        Assert.Equal(0, helperLookups);
        manager.ConfirmConnect(second, Key);
        var restore = manager.PreviewRestore(second.Scope);
        File.AppendAllText(Config, "# edited after preview\n");
        Assert.Equal(Config, manager.Inspect(new()).ManagedConfig);
        Assert.ThrowsAny<IOException>(() => manager.ConfirmRestore(restore));
        Assert.Single(secrets.Values);
        manager.ConfirmRestore(manager.PreviewRestore(second.Scope));
        Assert.StartsWith("model = 'x'\n# another editor\n", File.ReadAllText(Config));
        Assert.EndsWith("# edited after preview\n", File.ReadAllText(Config));
    });

    [WindowsFact]
    public void RetryInterruptedRestorePreservesAnAdditionalConcurrentEdit() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        File.AppendAllText(Config, "\n[features.custom]\nnew_feature = true\n");

        var journal = new RouteTransaction(Path.Combine(Root, "release", "routes"), (checkpoint, _) =>
        {
            if (checkpoint == RouteCheckpoint.Staged) File.AppendAllText(Config, "another_feature = true\n");
        });
        var interrupted = Manager(transaction: journal);
        var restore = interrupted.PreviewRestore(connect.Scope);
        Assert.Throws<RouteConflictException>(() => interrupted.ConfirmRestore(restore));
        Assert.Equal(Key, Assert.Single(secrets.Values).Value);
        Assert.Contains("model_provider = \"beebridge\"", File.ReadAllText(Config));

        manager.ConfirmRestore(manager.PreviewRestore(connect.Scope));
        Assert.Equal("[features.custom]\nnew_feature = true\nanother_feature = true\n", File.ReadAllText(Config).TrimStart('\n'));
        Assert.Empty(manager.ActiveScopes());
        Assert.Empty(secrets.Values);
    });

    [WindowsFact]
    public void InterruptedRotationRecoversTheAclObservedBeforePublication()
    {
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        var binding = Assert.Single(secrets.Values);
        const string desktopSettings = "[windows]\nsandbox = 'elevated'\n";
        ReplaceConfig(File.ReadAllText(Config) + desktopSettings);
        var replacementSecurity = ReadRouteOwnerAndDacl();
        const string concurrentEdit = "[features.custom]\nnew_feature = true\n";
        var journal = new RouteTransaction(Path.Combine(Root, "release", "routes"), (checkpoint, _) =>
        {
            if (checkpoint == RouteCheckpoint.Staged) File.AppendAllText(Config, concurrentEdit);
        });
        var interrupted = Manager(transaction: journal);
        var rotate = interrupted.PreviewConnect(new());
        Assert.Throws<RouteConflictException>(() => interrupted.ConfirmConnect(rotate, NextKey));

        var offline = Manager();
        offline.ConfirmRestore(offline.PreviewRestore(connect.Scope));
        Assert.EndsWith(desktopSettings + concurrentEdit, File.ReadAllText(Config));
        Assert.Equal(replacementSecurity, ReadRouteOwnerAndDacl());
        Assert.Empty(offline.ActiveScopes());
        Assert.Null(secrets.Read(binding.Key));
    }

    [WindowsFact]
    public void InterruptedRotationUsesItsRebasedModelWhenRecoveryStartsAfterFurtherEdits() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var manager = Manager();
        var connect = manager.PreviewConnect(new());
        manager.ConfirmConnect(connect, Key);
        File.WriteAllText(Config, "model = 'desktop-model'\n" + File.ReadAllText(Config));
        var journal = new RouteTransaction(Path.Combine(Root, "release", "routes"), (checkpoint, _) =>
        {
            if (checkpoint == RouteCheckpoint.Published) throw new IOException("Synthetic interruption after publish.");
        });
        var interrupted = Manager(transaction: journal);
        var next = interrupted.PreviewConnect(new(), "pinned-model");
        Assert.Throws<IOException>(() => interrupted.ConfirmConnect(next, NextKey));
        Assert.Contains("model = \"pinned-model\"", File.ReadAllText(Config));
        File.AppendAllText(Config, "[features.custom]\nnew_feature = true\n");
        Assert.Contains("尚未完成", Assert.Throws<RouteConflictException>(() => manager.PreviewConnect(new())).Message);

        manager.ConfirmRestore(manager.PreviewRestore(connect.Scope));
        Assert.StartsWith("model = 'desktop-model'\n", File.ReadAllText(Config));
        Assert.EndsWith("[features.custom]\nnew_feature = true\n", File.ReadAllText(Config));
        Assert.Empty(manager.ActiveScopes());
        Assert.DoesNotContain(NextKey, secrets.Values.Values);
    });

    [WindowsFact]
    public void InterruptedApplyKeepsThePublishedBindingUntilOfflineRestore() => StorageTestDirectory.WithUserAsFileOwner(() =>
    {
        var journal = new RouteTransaction(Path.Combine(Root, "release", "routes"), (checkpoint, _) =>
        {
            if (checkpoint == RouteCheckpoint.Published) throw new IOException("Synthetic interruption after publish.");
        });
        var manager = Manager(transaction: journal);
        var preview = manager.PreviewConnect(new());
        Assert.Throws<IOException>(() => manager.ConfirmConnect(preview, Key));
        Assert.Equal(Key, Assert.Single(secrets.Values).Value);
        var offline = Manager();
        var plan = offline.PreviewRestore(preview.Scope);
        offline.ConfirmRestore(plan);
        Assert.False(File.Exists(preview.Target));
        Assert.Empty(secrets.Values);
        Assert.Empty(offline.ActiveScopes());
        Assert.Equal(1, helperLookups);
    });

    private (string Home, string Config) ReadRouteOwnerAndDacl() => (
        new DirectoryInfo(DefaultHome).GetAccessControl(OwnerAndDacl).GetSecurityDescriptorSddlForm(OwnerAndDacl),
        new FileInfo(Config).GetAccessControl(OwnerAndDacl).GetSecurityDescriptorSddlForm(OwnerAndDacl));

    private void ReplaceConfig(string contents, string? dacl = null)
    {
        string replacement = Path.Combine(DefaultHome, "desktop-config.tmp");
        File.WriteAllText(replacement, contents);
        if (dacl is not null)
        {
            var security = new FileSecurity();
            security.SetSecurityDescriptorSddlForm(dacl, AccessControlSections.Access);
            new FileInfo(replacement).SetAccessControl(security);
        }
        File.Move(replacement, Config, overwrite: true);
    }

    private void RotateAndAssertOnlyBindingChanges(CodexRouteManager manager)
    {
        const string bindingPrefix = "route/";
        var previous = Assert.Single(secrets.Values);
        Assert.Equal(Key, previous.Value);
        Assert.StartsWith(bindingPrefix, previous.Key);
        string previousId = $"\"{previous.Key[bindingPrefix.Length..]}\"";
        string connected = Encoding.UTF8.GetString(File.ReadAllBytes(Config));
        Assert.Contains("model_provider = \"beebridge\"", connected);
        Assert.Contains(previousId, connected);

        manager.ConfirmConnect(manager.PreviewConnect(new()), NextKey);
        var rotated = Assert.Single(secrets.Values);
        Assert.Equal(NextKey, rotated.Value);
        Assert.NotEqual(previous.Key, rotated.Key);
        Assert.StartsWith(bindingPrefix, rotated.Key);
        string rotatedId = $"\"{rotated.Key[bindingPrefix.Length..]}\"";
        Assert.Equal(Utf8(connected.Replace(previousId, rotatedId, StringComparison.Ordinal)), File.ReadAllBytes(Config));
    }

    private CodexRouteManager Manager(string channel = "release", string? other = null, MemorySecrets? vault = null, RouteTransaction? transaction = null) =>
        new(transaction ?? Journal(channel), vault ?? secrets, () => { helperLookups++; return Helper(channel); }, Helper(channel), Paths,
            other is null ? null : Journal(other));

    private RouteTransaction Journal(string channel) => new(Path.Combine(Root, channel, "routes"));

    private string SeedForeignProvider(string channel)
    {
        string content = "model_provider = 'beebridge'\n[model_providers.beebridge]\nbase_url = 'https://api.beeaicloud.com/v1'\n" +
            "[model_providers.beebridge.auth]\ncommand = " + CodexToml.Quote(Helper(channel)) + "\n";
        File.WriteAllText(Config, content);
        return content;
    }

    private static byte[] Utf8(string value) => Encoding.UTF8.GetBytes(value);
    private static byte[] Bom(string value) => [0xef, 0xbb, 0xbf, .. Utf8(value)];

    private static void WritePe(string path, bool console)
    {
        var pe = new ManagedPEBuilder(
            new PEHeaderBuilder(Machine.Arm64, subsystem: console ? Subsystem.WindowsCui : Subsystem.WindowsGui,
                imageCharacteristics: Characteristics.ExecutableImage),
            new MetadataRootBuilder(new MetadataBuilder()), new BlobBuilder());
        var bytes = new BlobBuilder();
        pe.Serialize(bytes);
        File.WriteAllBytes(path, bytes.ToArray());
    }

    public void Dispose() => Directory.Delete(Root, recursive: true);

    private sealed class MemorySecrets : ISecretStore
    {
        internal Dictionary<string, string> Values { get; } = [];
        public string? Read(string name) => Values.GetValueOrDefault(name);
        public void Write(string name, string value) => Values[name] = value;
        public void Delete(string name) => Values.Remove(name);
    }
}
