using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using BeeBridge.Core;

namespace BeeBridge.Platform;

public enum CodexRouteSource { Unknown, Official, Other, BeeBridge, OtherBeeBridgeChannel }

public sealed record CodexRouteStatus(CodexRouteSource Source, bool CanRestore = false, string? Notice = null)
{
    public string? ManagedConfig { get; init; }
    public ToolBindingStatus? WorkspaceBinding { get; init; }

    public string Label => Source switch
    {
        CodexRouteSource.Official => "OpenAI 官方",
        CodexRouteSource.Other => "其他服务",
        CodexRouteSource.BeeBridge => "蜂桥",
        CodexRouteSource.OtherBeeBridgeChannel => "其他蜂桥安装",
        _ => "配置未确认"
    };
}

public sealed record CodexRouteChange(string Field, string? Before, string? After);

public sealed class CodexRoutePreview
{
    internal CodexRoutePreview(CodexRouteManager owner, string scope, CodexPaths.Target target, string? model,
        RouteFileEdit snapshot, bool restoring, Guid? binding, IReadOnlyList<CodexRouteChange> changes,
        string provider, bool preserveModel = false, string? fixedModel = null)
    {
        Owner = owner;
        Scope = scope;
        Context = target;
        Model = model;
        Snapshot = snapshot;
        Restoring = restoring;
        BindingId = binding;
        Changes = changes;
        Provider = provider;
        PreserveModel = preserveModel;
        FixedModel = fixedModel;
    }

    public string Target => Context.Config;
    public string Scope { get; }
    public bool Restoring { get; }
    public string? FixedModel { get; }
    public bool PreservesOriginalBeeBridge => Provider == CodexRouteManager.IndependentProvider;
    public IReadOnlyList<CodexRouteChange> Changes { get; }
    internal CodexRouteManager Owner { get; }
    internal CodexPaths.Target Context { get; }
    internal string? Model { get; }
    internal RouteFileEdit Snapshot { get; }
    internal Guid? BindingId { get; }
    internal string Provider { get; }
    internal bool PreserveModel { get; }
}

[SupportedOSPlatform("windows")]
public sealed class CodexRouteManager
{
    internal const string Gateway = "https://api.beeaicloud.com/v1";
    internal const string DefaultProvider = "beebridge";
    internal const string IndependentProvider = "beebridge_desktop";
    private const string Prefix = "codex-";
    private const string OtherChannel = "该 Codex 配置由其他蜂桥安装管理。请通过原安装恢复后重试。";
    private const string MissingHistory = "无法核对现有蜂桥配置的恢复记录。请使用原管理入口恢复。";
    private static readonly Regex SecretLike = new(@"(?:sk-|nap_)[A-Za-z0-9_-]{8,}", RegexOptions.CultureInvariant);
    private const string UnverifiedLegacyRoute = "无法安全核对旧 beebridge 的网关、协议、认证方式或当前默认路由，请检查 Codex 配置后重试。";
    private const string OccupiedAlias = "Codex 已有 beebridge_desktop，无法安全新增蜂桥接入项。";
    private const string PreserveLegacy = "可保留原 beebridge 配置，并新增独立的 BeeBridge Desktop 接入项。";
    private static string[] ProviderPath(string provider) => ["model_providers", provider];
    private static string[] CommandPath(string provider) => [.. ProviderPath(provider), "auth", "command"];
    private readonly RouteTransaction transactions;
    private readonly RouteTransaction? otherChannelTransactions;
    private readonly ISecretStore secrets;
    private readonly Func<string> verifiedHelperPath;
    private readonly string installedHelperPath;
    private readonly CodexPaths paths;
    private readonly object gate = new();

    public CodexRouteManager(RouteTransaction transactions, ISecretStore secrets, Func<string> verifiedHelperPath,
        string? installedHelperPath = null, RouteTransaction? otherChannelTransactions = null)
        : this(transactions, secrets, verifiedHelperPath, installedHelperPath ??
            Path.Combine(AppContext.BaseDirectory, "Helpers", "BeeBridgeCredential.exe"), CodexPaths.System(), otherChannelTransactions) { }

    internal CodexRouteManager(RouteTransaction transactions, ISecretStore secrets, Func<string> verifiedHelperPath,
        string installedHelperPath, CodexPaths paths, RouteTransaction? otherChannelTransactions = null)
    {
        this.transactions = transactions;
        this.secrets = secrets;
        this.verifiedHelperPath = verifiedHelperPath;
        this.installedHelperPath = NormalizeHelper(installedHelperPath);
        this.paths = paths;
        this.otherChannelTransactions = otherChannelTransactions;
    }

    public CodexRouteStatus Inspect(CodexContext context)
    {
        lock (gate)
        {
            var target = paths.Resolve(context, managing: false);
            var document = new CodexToml(CodexPaths.ReadConfig(target.Config));
            string scope = ScopeFor(target.Config);
            if (OtherHelper(document) || OtherChannelOwns(scope))
                return new(CodexRouteSource.OtherBeeBridgeChannel, Notice: OtherChannel);
            bool active = ActiveScopes().Contains(scope, StringComparer.Ordinal);
            var source = Source(document);
            try
            {
                paths.ValidateManagement(target);
                var route = active ? BuildRestore(scope, target) : null;
                if (!active)
                {
                    if (ReadText(document.Get("model_provider")) == IndependentProvider)
                        return new(CodexRouteSource.Unknown, Notice: MissingHistory);
                    if (LegacyBeeBridge(document))
                    {
                        CheckAliasAvailable(document);
                        CheckIndependentProfiles(document, changesModel: false);
                        return new(source, Notice: PreserveLegacy);
                    }
                    if (document.Get(ProviderPath(DefaultProvider)) is not null)
                        return new(CodexRouteSource.Unknown, Notice: UnverifiedLegacyRoute);
                    if (source == CodexRouteSource.BeeBridge) return new(CodexRouteSource.Unknown, Notice: MissingHistory);
                }
                return new(source, CanRestore: active)
                {
                    ManagedConfig = active && source == CodexRouteSource.BeeBridge ? target.Config : null,
                    WorkspaceBinding = route?.BindingId is Guid id && source == CodexRouteSource.BeeBridge
                        ? RouteBindings.Inspect(secrets, scope, id) : null
                };
            }
            catch (Exception error) when (error is InvalidOperationException or IOException or UnauthorizedAccessException)
            {
                return new(source, Notice: error.Message);
            }
        }
    }

    /// <summary>Lists this installation's Codex recovery scopes, including interrupted operations.</summary>
    public IReadOnlyList<string> ActiveScopes() => Array.AsReadOnly(transactions.ActiveScopes()
        .Where(scope => scope.StartsWith(Prefix, StringComparison.Ordinal)).ToArray());

    /// <summary>Checks a known configuration for a reference to the installed helper, independent of journal state.</summary>
    public bool ReferencesInstalledHelper(CodexContext context)
    {
        var home = paths.ConfigHome(context.CodexHome);
        var document = new CodexToml(CodexPaths.ReadConfig(Path.Combine(home, "config.toml")));
        var providers = document.Get("model_providers");
        if (providers is null) return false;
        if (!providers.IsTable) throw CodexToml.Invalid();
        return providers.Children.Keys.Any(provider =>
            ReadText(document.Get("model_providers", provider, "auth", "command")) is string command &&
            CodexPaths.SamePath(NormalizeCommand(command), installedHelperPath));
    }

    /// <summary>Reads the binding IDs of the current channel's recoverable Codex routes for credential cleanup.</summary>
    public IReadOnlyList<Guid> ReferencedBindings()
    {
        lock (gate)
        {
            var bindings = ActiveScopes().Select(scope => BuildRestore(scope, target: null).BindingId)
                .OfType<Guid>().Distinct().ToArray();
            return Array.AsReadOnly(bindings);
        }
    }

    public CodexRoutePreview PreviewConnect(CodexContext context, string? model = null)
    {
        lock (gate)
        {
            ValidateModel(model);
            return BuildConnect(paths.Resolve(context, managing: true), model);
        }
    }

    public CodexRoutePreview PreviewBinding(CodexContext context)
    {
        lock (gate) return BuildConnect(paths.Resolve(context, managing: true), model: null, preserveModel: true);
    }

    public void ConfirmConnect(CodexRoutePreview preview, string modelKey, ToolWorkspaceBinding? workspace = null)
    {
        CheckPreview(preview, restoring: false);
        if (modelKey is null || modelKey.Length is < 8 or > 2560 || modelKey.Any(c => c is < '!' or > '~'))
            throw new ArgumentException("请选择有效的 Codex 模型 Key。", nameof(modelKey));
        var bareKey = modelKey.StartsWith("sk-", StringComparison.Ordinal) ? modelKey[3..] : modelKey;
        if (preview.FixedModel is { } model && (model.Contains(modelKey, StringComparison.Ordinal) ||
            bareKey.Length >= 8 && model.Contains(bareKey, StringComparison.Ordinal))) throw InvalidModel();

        lock (gate)
        {
            using var lease = new ScopeLease(preview.Scope);
            paths.ValidateManagement(preview.Context);
            var current = BuildConnect(preview.Context, preview.Model, preview.PreserveModel);
            CheckSnapshot(preview, current);

            string helper = NormalizeHelper(verifiedHelperPath());
            if (!CodexPaths.SamePath(helper, installedHelperPath))
                throw new InvalidOperationException("蜂桥凭据助手路径与当前安装不一致。");
            var binding = Guid.NewGuid();
            var before = new CodexToml(current.Snapshot.Expected);
            var baseline = new CodexToml(current.Snapshot.Desired);
            var after = ApplyToml(before, baseline, preview.Model, installedHelperPath, binding,
                current.BindingId is not null, preview.PreserveModel, current.Provider);
            if (ManagedBinding(new CodexToml(after), current.Provider) != binding) throw CodexToml.Invalid();
            // Creating the user config directory is part of the confirmed operation.
            Directory.CreateDirectory(preview.Context.Home);
            paths.ValidateManagement(preview.Context);
            var previous = current.BindingId;
            bool retainPrevious = workspace is not null || previous is Guid previousId && RouteBindings.HasPrevious(secrets, preview.Scope, previousId);
            try
            {
                RouteBindings.Write(secrets, preview.Scope, binding, modelKey, workspace, retainPrevious ? previous : null);
            }
            catch
            {
                TryDiscardUnusedBinding(preview, binding);
                throw;
            }

            // Keep the new key if the transaction failed after publication or could not be inspected.
            try
            {
                paths.ValidateManagement(preview.Context);
                transactions.Apply(preview.Scope, [current.Snapshot with { Desired = after }], MergeFor(preview.Scope));
            }
            catch
            {
                TryDiscardUnusedBinding(preview, binding);
                throw;
            }
            if (!retainPrevious && previous is Guid oldBinding) RouteBindings.Delete(secrets, oldBinding);
        }
    }

    public CodexRoutePreview PreviewRestore(CodexContext context)
    {
        lock (gate)
        {
            var target = paths.Resolve(context, managing: true);
            return BuildRestore(ScopeFor(target.Config), target);
        }
    }

    public CodexRoutePreview PreviewRestore(string scope)
    {
        lock (gate) return BuildRestore(scope, target: null);
    }

    public void ConfirmRestore(CodexRoutePreview preview)
    {
        CheckPreview(preview, restoring: true);
        lock (gate)
        {
            using var lease = new ScopeLease(preview.Scope);
            var current = BuildRestore(preview.Scope, preview.Context);
            CheckSnapshot(preview, current);
            transactions.Restore(preview.Scope, [current.Snapshot], MergeFor(preview.Scope));
            if (current.BindingId is Guid binding) RouteBindings.DeleteChain(secrets, preview.Scope, binding);
        }
    }

    private CodexRoutePreview BuildConnect(CodexPaths.Target target, string? model, bool preserveModel = false)
    {
        string scope = ScopeFor(target.Config);
        var bytes = CodexPaths.ReadConfig(target.Config);
        var document = new CodexToml(bytes);
        CheckProfile(document);
        if (OtherHelper(document) || OtherChannelOwns(scope)) throw new InvalidOperationException(OtherChannel);
        Guid? binding = null;
        string provider = DefaultProvider;
        var snapshot = new RouteFileEdit(target.Config, bytes, bytes);
        var source = Source(document);
        if (ActiveScopes().Contains(scope, StringComparer.Ordinal))
        {
            snapshot = RestoreEdit(scope, target, requireSettled: true);
            if (!RouteTransaction.Equal(snapshot.Expected, bytes)) throw new RouteConflictException();
            provider = RecoveryProvider(new CodexToml(snapshot.Desired));
            binding = ManagedBinding(document, provider) ?? throw new InvalidOperationException(MissingHistory);
        }
        else if (LegacyBeeBridge(document))
        {
            CheckAliasAvailable(document);
            provider = IndependentProvider;
            var observed = transactions.ReadConfigSnapshot(target.Config);
            if (!RouteTransaction.Equal(observed.Version.Bytes, bytes)) throw new RouteConflictException();
            snapshot = snapshot with { ExpectedSnapshot = observed };
        }
        else if (document.Get(ProviderPath(DefaultProvider)) is not null)
            throw new InvalidOperationException(UnverifiedLegacyRoute);
        else if (source == CodexRouteSource.BeeBridge || ReadText(document.Get("model_provider")) == IndependentProvider)
            throw new InvalidOperationException(MissingHistory);
        if (source == CodexRouteSource.Unknown)
            throw new InvalidOperationException("当前 Codex 路由不明确，请检查配置后重试。");
        var original = new CodexToml(snapshot.Desired);
        // Validate the edit shape without accessing the helper or credentials.
        var prospective = new CodexToml(ApplyToml(document, original, model, installedHelperPath, Guid.Empty,
            binding is not null, preserveModel, provider));
        if (provider == IndependentProvider)
            CheckIndependentProfiles(document, !CodexToml.SameValue(document.Get("model"), prospective.Get("model")));
        if (ReadText(prospective.Get("model_provider")) != provider || ReadText(prospective.Get(CommandPath(provider))) != installedHelperPath)
            throw CodexToml.Invalid();
        return new(this, scope, target, model, snapshot, restoring: false,
            binding, Changes(document, prospective, provider, rotatesCredential: binding is not null), provider, preserveModel,
            ReadText(prospective.Get("model")));
    }

    private CodexRoutePreview BuildRestore(string scope, CodexPaths.Target? target)
    {
        var edit = RestoreEdit(scope, target);
        // The journal fixes the target independently of the current CODEX_HOME selection.
        if (target is null)
        {
            var home = Path.GetDirectoryName(edit.Path)!;
            target = paths.Resolve(new CodexContext(home), managing: false);
        }
        paths.ValidateManagement(target);
        if (!RouteTransaction.Equal(CodexPaths.ReadConfig(edit.Path), edit.Expected)) throw new RouteConflictException();
        var before = new CodexToml(edit.Expected);
        var after = new CodexToml(edit.Desired);
        CheckProfile(before);
        if (OtherHelper(before) || OtherChannelOwns(scope)) throw new InvalidOperationException(OtherChannel);
        string provider = RecoveryProvider(after);
        // A prepared operation may be recovered when the file still equals the original.
        Guid? binding = null;
        if (!RouteTransaction.Equal(edit.Expected, edit.Desired))
            binding = ManagedBinding(before, provider) ?? throw new InvalidOperationException(MissingHistory);
        return new(this, scope, target, null, edit, restoring: true, binding,
            Changes(before, after, provider, rotatesCredential: false), provider);
    }

    private RouteFileEdit RestoreEdit(string scope, CodexPaths.Target? target, bool requireSettled = false)
    {
        if (!scope.StartsWith(Prefix, StringComparison.Ordinal) || !ActiveScopes().Contains(scope, StringComparer.Ordinal))
            throw new InvalidOperationException("此范围没有可恢复的 Codex 配置。");
        var edits = transactions.PreviewRestore(scope, MergeFor(scope), requireSettled);
        if (edits.Count != 1 || !IsRoutePath(scope, edits[0].Path) ||
            target is not null && !CodexPaths.SamePath(target.Config, edits[0].Path))
            throw new RouteConflictException();
        return edits[0];
    }

    internal static bool IsRoutePath(string scope, string path) =>
        CodexPaths.SamePath(Path.GetFileName(path), "config.toml") && ScopeFor(path) == scope;

    private RouteTransaction.MergeRestore MergeFor(string scope) =>
        (string path, byte[]? baseline, byte[]? applied, byte[]? current, out byte[]? restored) =>
        {
            restored = null;
            return IsRoutePath(scope, path) && TryMergeRoute(baseline, applied, current, out restored);
        };

    private bool TryMergeRoute(byte[]? baseline, byte[]? applied, byte[]? current, out byte[]? restored)
    {
        restored = null;
        if (applied is null || current is null) return false;
        var recorded = new CodexToml(applied);
        var live = new CodexToml(current);
        var original = new CodexToml(baseline);
        string provider = RecoveryProvider(original);
        var path = ProviderPath(provider);
        if (!CodexToml.SameValue(recorded.Get("model_provider"), live.Get("model_provider")) ||
            !CodexToml.SameValue(recorded.Get(path), live.Get(path)) || ManagedBinding(recorded, provider) is null)
            return false;
        // Existing journals describe model ownership through the change made at connection time.
        var appliedModel = recorded.Get("model");
        bool managedModel = !CodexToml.SameValue(original.Get("model"), appliedModel);
        if (managedModel && !CodexToml.SameValue(appliedModel, live.Get("model"))) return false;
        if (provider == IndependentProvider) CheckIndependentProfiles(live, managedModel);

        var editor = new CodexRouteTomlEditor(live);
        editor.RestoreRootString("model_provider", original);
        if (managedModel) editor.RestoreRootString("model", original);
        if (recorded.Get("model_providers", provider, "requires_openai_auth") is not null)
            editor.RestorePreferences(original, recorded);
        editor.RemoveProvider(provider, hadProviders: original.Get("model_providers") is not null);
        byte[] merged = editor.Finish();
        var result = new CodexToml(merged);
        if (RecoveryProvider(result) != provider) return false;
        restored = baseline is null && string.IsNullOrWhiteSpace(result.Text) ? null : merged;
        return true;
    }

    private bool OtherChannelOwns(string scope) => otherChannelTransactions?.ActiveScopes().Contains(scope, StringComparer.Ordinal) == true;

    private static string ScopeFor(string path)
    {
        string normalized = path.ToUpperInvariant();
        return Prefix + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(normalized))).ToLowerInvariant();
    }

    private bool OtherHelper(CodexToml document) => IsForeignHelper(document, DefaultProvider) ||
        ReadText(document.Get("model_provider")) == IndependentProvider && IsForeignHelper(document, IndependentProvider);

    private bool IsForeignHelper(CodexToml document, string provider) =>
        ReadText(document.Get(CommandPath(provider))) is string command &&
        !CodexPaths.SamePath(NormalizeCommand(command), installedHelperPath);

    private static bool ValidProviderOptions(CodexToml.Node provider)
    {
        // The original provider contained only name, base_url, wire_api and auth.
        if (provider.Children.Count == 4) return true;
        var catalog = provider.Children.GetValueOrDefault("model_catalog_url");
        return (catalog is null ? provider.Children.Count == 6 :
                provider.Children.Count == 7 && catalog.Value is string url && url == Gateway + "/models") &&
            provider.Children.GetValueOrDefault("requires_openai_auth")?.Value is false &&
            provider.Children.GetValueOrDefault("http_headers") is { IsTable: true, Children.Count: 1 } headers &&
            headers.Children.GetValueOrDefault(CodexRouteTomlEditor.ActorHeader)?.Value is CodexRouteTomlEditor.ActorValue;
    }

    private Guid? ManagedBinding(CodexToml document, string providerName)
    {
        var provider = document.Get(ProviderPath(providerName));
        if (provider is null) return null;
        var auth = provider.Children.GetValueOrDefault("auth");
        string name = providerName == IndependentProvider ? "BeeBridge Desktop" : "BeeBridge";
        if (ReadText(document.Get("model_provider")) != providerName || !provider.IsTable || !ValidProviderOptions(provider) ||
            ReadText(provider.Children.GetValueOrDefault("name")) != name ||
            ReadText(provider.Children.GetValueOrDefault("base_url")) != Gateway ||
            ReadText(provider.Children.GetValueOrDefault("wire_api")) != "responses" || auth is null ||
            !auth.IsTable || auth.Children.Count != 4 || !CodexPaths.SamePath(NormalizeCommand(ReadText(document.Get(CommandPath(providerName)))), installedHelperPath) ||
            auth.Children.GetValueOrDefault("timeout_ms")?.Value is not 5000L ||
            auth.Children.GetValueOrDefault("refresh_interval_ms")?.Value is not 0L ||
            auth.Children.GetValueOrDefault("args")?.Value is not IReadOnlyList<CodexToml.Node> { Count: 3 } args ||
            args[0].Value is not "credential" || args[1].Value is not "--id" || args[2].Value is not string text ||
            !Guid.TryParseExact(text, "D", out var id) || text != id.ToString("D") || id == Guid.Empty)
            throw new InvalidOperationException(MissingHistory);
        return id;
    }

    private void TryDiscardUnusedBinding(CodexRoutePreview preview, Guid binding)
    {
        try
        {
            // An active or pending journal may hold the only recovery material for a partially published route.
            if (!RouteTransaction.Equal(CodexPaths.ReadConfig(preview.Target), preview.Snapshot.Expected)) return;
            if (ActiveScopes().Contains(preview.Scope, StringComparer.Ordinal) &&
                !RouteTransaction.Equal(RestoreEdit(preview.Scope, preview.Context).Expected, preview.Snapshot.Expected)) return;
            RouteBindings.Delete(secrets, binding);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            // Keep uncertain bindings. The channel's uninstall cleanup can remove them after all routes have been restored.
        }
    }

    private void CheckPreview(CodexRoutePreview preview, bool restoring)
    {
        ArgumentNullException.ThrowIfNull(preview);
        if (preview.Owner != this || preview.Restoring != restoring) throw new RouteConflictException();
    }

    private static void CheckSnapshot(CodexRoutePreview preview, CodexRoutePreview current)
    {
        if (preview.Provider != current.Provider || preview.BindingId != current.BindingId ||
            !RouteTransaction.Equal(preview.Snapshot.Expected, current.Snapshot.Expected) ||
            !RouteTransaction.Equal(preview.Snapshot.Desired, current.Snapshot.Desired)) throw new RouteConflictException();
        if (preview.Snapshot.ExpectedSnapshot is { } reviewed)
        {
            if (current.Snapshot.ExpectedSnapshot is not { } observed) throw new RouteConflictException();
            WindowsRouteFiles.Match(observed, reviewed);
        }
    }

    private sealed class ScopeLease : IDisposable
    {
        private readonly Mutex mutex;
        internal ScopeLease(string scope)
        {
            mutex = new Mutex(false, @"Global\BeeBridge.Codex." + scope);
            try
            {
                if (!mutex.WaitOne(TimeSpan.FromSeconds(3)))
                    throw new RouteConflictException("另一个蜂桥安装正在处理此 Codex 配置。请稍后重新预览。");
            }
            catch (AbandonedMutexException) { }
            catch { mutex.Dispose(); throw; }
        }
        public void Dispose()
        {
            mutex.ReleaseMutex();
            mutex.Dispose();
        }
    }

    private static string NormalizeHelper(string path)
    {
        if (!Path.IsPathFullyQualified(path) || !CodexPaths.SamePath(Path.GetFileName(path), "BeeBridgeCredential.exe"))
            throw new InvalidOperationException("蜂桥凭据助手路径未通过核对。");
        return Path.Combine(CodexPaths.DirectoryPath(Path.GetDirectoryName(path)!), Path.GetFileName(path));
    }

    private static string? NormalizeCommand(string? path) => path is not null && Path.IsPathFullyQualified(path) && !path.Any(char.IsControl)
        ? Path.GetFullPath(path) : null;

    private static void ValidateModel(string? model)
    {
        if (model is not null && (Encoding.UTF8.GetByteCount(model) is < 1 or > 200 ||
            model.Any(c => char.IsWhiteSpace(c) || char.IsControl(c)) || SecretLike.IsMatch(model))) throw InvalidModel();
    }

    private static InvalidOperationException InvalidModel() => new("请选择有效的 Codex 模型 ID。");

    private static void CheckProfile(CodexToml document)
    {
        if (!string.IsNullOrEmpty(ReadText(document.Get("profile"))))
            throw new InvalidOperationException("Codex 用户配置选择了命名 Profile。请先取消该设置。");
    }

    internal static void CheckIndependentProfiles(CodexToml document, bool changesModel)
    {
        if (document.Get("profiles") is not { } profiles) return;
        if (!profiles.IsTable) throw CodexToml.Invalid();
        foreach (var profile in profiles.Children.Values)
        {
            string? provider = ReadText(profile.Children.GetValueOrDefault("model_provider"));
            if (!profile.IsTable || string.IsNullOrWhiteSpace(provider) || provider == IndependentProvider ||
                changesModel && string.IsNullOrWhiteSpace(ReadText(profile.Children.GetValueOrDefault("model"))))
                throw new InvalidOperationException("独立接入会影响 Codex Profile 继承的设置。请先核对 Profile 的服务商和模型。");
        }
    }

    internal static bool LegacyBeeBridge(CodexToml document)
    {
        if (document.Get(ProviderPath(DefaultProvider)) is not { IsTable: true } provider) return false;
        var value = ReadText(provider.Children.GetValueOrDefault("base_url"));
        if (value is null || !Regex.IsMatch(value, @"\A(?i:https://api\.beeaicloud\.com)(?::443)?/v1/?\z", RegexOptions.CultureInvariant) ||
            ReadText(provider.Children.GetValueOrDefault("wire_api")) is not (null or "responses") || !HasCompatibleLegacyAuth(provider)) return false;
        var active = Source(document, requireSafeEndpoint: true);
        return active is CodexRouteSource.Official or CodexRouteSource.Other ||
            active == CodexRouteSource.BeeBridge && ReadText(document.Get("model_provider")) == DefaultProvider;
    }

    private static bool HasCompatibleLegacyAuth(CodexToml.Node provider)
    {
        var fields = provider.Children;
        var modes = new[] { "auth", "env_key", "experimental_bearer_token", "aws", "gcp", "gateway_oauth" }
            .Where(fields.ContainsKey).ToArray();
        if (modes.Length > 1 || fields.TryGetValue("requires_openai_auth", out var account) &&
            (account.Value is not bool || account.Value is true && modes.Length != 0)) return false;
        foreach (var name in new[] { "http_headers", "env_http_headers" })
        {
            if (fields.GetValueOrDefault(name) is { } headers && (!headers.IsTable ||
                headers.Children.Keys.Any(key => string.Equals(key, "Authorization", StringComparison.OrdinalIgnoreCase)))) return false;
        }
        return modes.FirstOrDefault() switch
        {
            null => true,
            "env_key" or "experimental_bearer_token" => fields[modes[0]].Value is string value &&
                !string.IsNullOrWhiteSpace(value) && !value.Any(char.IsControl),
            "auth" => fields["auth"] is { IsTable: true } helper &&
                helper.Children.GetValueOrDefault("command")?.Value is string command && NormalizeCommand(command) is not null &&
                (helper.Children.GetValueOrDefault("args") is null ||
                    helper.Children["args"].Value is IReadOnlyList<CodexToml.Node> args && args.All(arg => arg.Value is string)),
            _ => false
        };
    }

    private static void CheckAliasAvailable(CodexToml document)
    {
        if (document.Get(ProviderPath(IndependentProvider)) is not null) throw new InvalidOperationException(OccupiedAlias);
    }

    private static string RecoveryProvider(CodexToml baseline)
    {
        if (LegacyBeeBridge(baseline))
        {
            CheckAliasAvailable(baseline);
            return IndependentProvider;
        }
        if (baseline.Get(ProviderPath(DefaultProvider)) is not null || Source(baseline) is CodexRouteSource.BeeBridge or CodexRouteSource.Unknown)
            throw new InvalidOperationException(MissingHistory);
        return DefaultProvider;
    }

    private static string? ReadText(CodexToml.Node? node) => node is null ? null : node.Value as string ?? throw CodexToml.Invalid();

    private static CodexRouteSource Source(CodexToml document, bool requireSafeEndpoint = false)
    {
        _ = ReadText(document.Get("model"));
        var providers = document.Get("model_providers");
        if (providers is not null && !providers.IsTable) return CodexRouteSource.Unknown;
        string provider = ReadText(document.Get("model_provider")) ?? "openai";
        if (provider == "openai")
        {
            if (providers?.Children.ContainsKey("openai") == true) return CodexRouteSource.Unknown;
            var endpoints = new[] { "openai_base_url", "chatgpt_base_url" }.Select(key => ReadText(document.Get(key)))
                .Where(value => value is not null).Select(value => Endpoint(value!, requireSafeEndpoint)).ToArray();
            if (endpoints.Contains(CodexRouteSource.Unknown) ||
                endpoints.Contains(CodexRouteSource.BeeBridge) && endpoints.Contains(CodexRouteSource.Other)) return CodexRouteSource.Unknown;
            if (endpoints.Contains(CodexRouteSource.BeeBridge)) return CodexRouteSource.BeeBridge;
            return endpoints.Contains(CodexRouteSource.Other) ? CodexRouteSource.Other : CodexRouteSource.Official;
        }
        var custom = providers?.Children.GetValueOrDefault(provider);
        if (custom?.IsTable == true && ReadText(custom.Children.GetValueOrDefault("base_url")) is string baseUrl)
            return Endpoint(baseUrl, requireSafeEndpoint);
        return provider is "ollama" or "lmstudio" or "ollama-chat" ? CodexRouteSource.Other : CodexRouteSource.Unknown;
    }

    private static CodexRouteSource Endpoint(string value, bool requireSafeEndpoint)
    {
        if (!Uri.TryCreate(value, UriKind.Absolute, out var uri) || uri.Host.Length == 0 || uri.Scheme is not ("https" or "http"))
            return CodexRouteSource.Unknown;
        if (requireSafeEndpoint && (uri.UserInfo.Length != 0 || uri.Query.Length != 0 || uri.Fragment.Length != 0 ||
            uri.Scheme == "http" && !uri.IsLoopback)) return CodexRouteSource.Unknown;
        if (uri.Host == "api.beeaicloud.com") return CodexRouteSource.BeeBridge;
        if (uri.Scheme == "https" && uri.IsDefaultPort && uri.UserInfo.Length == 0 && uri.Query.Length == 0 && uri.Fragment.Length == 0)
        {
            string path = uri.AbsolutePath.TrimEnd('/');
            if (uri.Host == "api.openai.com" && path is "" or "/v1" ||
                uri.Host is "chatgpt.com" or "chat.openai.com" && path is "" or "/backend-api" or "/backend-api/codex")
                return CodexRouteSource.Official;
        }
        return CodexRouteSource.Other;
    }

    private static byte[] ApplyToml(CodexToml before, CodexToml baseline, string? model, string helper, Guid binding,
        bool active, bool preserveModel, string provider)
    {
        var editor = new CodexRouteTomlEditor(before);
        editor.FillPreferences();
        if (model is not null) editor.RootString("model", model);
        else if (active && !preserveModel) editor.RestoreRootString("model", baseline);
        editor.RootString("model_provider", provider);
        string args = $"[\"credential\", \"--id\", \"{binding:D}\"]";
        if (active)
        {
            editor.UpgradeProvider(provider);
            editor.Replace(before.Get(CommandPath(provider))!, CodexToml.Quote(helper));
            editor.Replace(before.Get([.. ProviderPath(provider), "auth", "args"])!, args);
        }
        else editor.AddProvider(helper, args, provider);
        return editor.Finish();
    }

    private static IReadOnlyList<CodexRouteChange> Changes(CodexToml before, CodexToml after, string provider, bool rotatesCredential)
    {
        var changes = new List<CodexRouteChange>();
        var path = ProviderPath(provider);
        string[][] fields = [["model_provider"], ["model"], [.. path, "name"], [.. path, "base_url"],
            [.. path, "wire_api"], CommandPath(provider), [.. path, "auth", "args"],
            [.. path, "auth", "timeout_ms"], [.. path, "auth", "refresh_interval_ms"]];
        string[][] options = [[.. path, "model_catalog_url"], [.. path, "requires_openai_auth"],
            [.. path, "http_headers", CodexRouteTomlEditor.ActorHeader]];
        foreach (var field in fields.Concat(options).Concat(CodexRouteTomlEditor.Preferences.Select(p => p.Path)))
        {
            string? oldValue = Display(before.Get(field));
            string? newValue = Display(after.Get(field));
            if (oldValue != newValue || rotatesCredential && field[^1] == "args")
                changes.Add(new(string.Join('.', field), oldValue, newValue));
        }
        return Array.AsReadOnly(changes.ToArray());
    }

    private static string? Display(CodexToml.Node? node) => node?.Value switch
    {
        string text when text.Length > 512 || text.Any(char.IsControl) || SecretLike.IsMatch(text) => "已设置",
        string text => text,
        bool flag => flag ? "true" : "false",
        long number => FormattableString.Invariant($"{number}"),
        IReadOnlyList<CodexToml.Node> => "本机凭据绑定",
        _ => null
    };
}
