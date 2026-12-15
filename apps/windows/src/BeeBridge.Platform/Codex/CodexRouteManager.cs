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
        RouteFileEdit snapshot, bool restoring, Guid? binding, IReadOnlyList<CodexRouteChange> changes)
    {
        Owner = owner;
        Scope = scope;
        Context = target;
        Model = model;
        Snapshot = snapshot;
        Restoring = restoring;
        BindingId = binding;
        Changes = changes;
    }

    public string Target => Context.Config;
    public string Scope { get; }
    public bool Restoring { get; }
    public IReadOnlyList<CodexRouteChange> Changes { get; }
    internal CodexRouteManager Owner { get; }
    internal CodexPaths.Target Context { get; }
    internal string? Model { get; }
    internal RouteFileEdit Snapshot { get; }
    internal Guid? BindingId { get; }
}

[SupportedOSPlatform("windows")]
public sealed class CodexRouteManager
{
    internal const string Gateway = "https://api.beeaicloud.com/v1";
    private const string Prefix = "codex-";
    private const string OtherChannel = "该 Codex 配置由其他蜂桥安装管理。请通过原安装恢复后重试。";
    private const string MissingHistory = "无法核对现有蜂桥配置的恢复记录。请使用原管理入口恢复。";
    private static readonly Regex SecretLike = new(@"(?:sk-|nap_)[A-Za-z0-9_-]{8,}", RegexOptions.CultureInvariant);
    private static readonly string[] ProviderPath = ["model_providers", "beebridge"];
    private static readonly string[] CommandPath = [.. ProviderPath, "auth", "command"];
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
                if (active) _ = BuildRestore(scope, target);
                else if (document.Get(ProviderPath) is not null || source == CodexRouteSource.BeeBridge)
                    return new(CodexRouteSource.Unknown, Notice: MissingHistory);
                return new(source, CanRestore: active)
                {
                    ManagedConfig = active && source == CodexRouteSource.BeeBridge ? target.Config : null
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

    public void ConfirmConnect(CodexRoutePreview preview, string modelKey)
    {
        CheckPreview(preview, restoring: false);
        if (modelKey is null || modelKey.Length is < 8 or > 2560 || modelKey.Any(c => c is < '!' or > '~'))
            throw new ArgumentException("请选择有效的 Codex 模型 Key。", nameof(modelKey));
        var bareKey = modelKey.StartsWith("sk-", StringComparison.Ordinal) ? modelKey[3..] : modelKey;
        if (preview.Model is not null && (preview.Model.Contains(modelKey, StringComparison.Ordinal) ||
            bareKey.Length >= 8 && preview.Model.Contains(bareKey, StringComparison.Ordinal))) throw InvalidModel();

        lock (gate)
        {
            using var lease = new ScopeLease(preview.Scope);
            paths.ValidateManagement(preview.Context);
            var current = BuildConnect(preview.Context, preview.Model);
            CheckSnapshot(preview, current);

            string helper = NormalizeHelper(verifiedHelperPath());
            if (!CodexPaths.SamePath(helper, installedHelperPath))
                throw new InvalidOperationException("蜂桥凭据助手路径与当前安装不一致。");
            var binding = Guid.NewGuid();
            var before = new CodexToml(current.Snapshot.Expected);
            var baseline = new CodexToml(current.Snapshot.Desired);
            var after = ApplyToml(before, baseline, preview.Model, installedHelperPath, binding, current.BindingId is not null);
            if (ManagedBinding(new CodexToml(after)) != binding) throw CodexToml.Invalid();
            // Creating the user config directory is part of the confirmed operation.
            Directory.CreateDirectory(preview.Context.Home);
            paths.ValidateManagement(preview.Context);
            string name = Binding(binding);
            try
            {
                secrets.Write(name, modelKey);
                if (!string.Equals(secrets.Read(name), modelKey, StringComparison.Ordinal))
                    throw new IOException("无法核对已保存的 Codex 凭据。");
            }
            catch
            {
                TryDiscardUnusedBinding(preview, name);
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
                TryDiscardUnusedBinding(preview, name);
                throw;
            }
            if (current.BindingId is Guid previous) secrets.Delete(Binding(previous));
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
            if (current.BindingId is Guid binding) secrets.Delete(Binding(binding));
        }
    }

    private CodexRoutePreview BuildConnect(CodexPaths.Target target, string? model)
    {
        string scope = ScopeFor(target.Config);
        var bytes = CodexPaths.ReadConfig(target.Config);
        var document = new CodexToml(bytes);
        CheckProfile(document);
        if (OtherHelper(document) || OtherChannelOwns(scope)) throw new InvalidOperationException(OtherChannel);
        Guid? binding = null;
        var snapshot = new RouteFileEdit(target.Config, bytes, bytes);
        if (ActiveScopes().Contains(scope, StringComparer.Ordinal))
        {
            snapshot = RestoreEdit(scope, target, requireSettled: true);
            if (!RouteTransaction.Equal(snapshot.Expected, bytes)) throw new RouteConflictException();
            binding = ManagedBinding(document) ?? throw new InvalidOperationException(MissingHistory);
        }
        var source = Source(document);
        if (binding is null && (document.Get(ProviderPath) is not null || source == CodexRouteSource.BeeBridge))
            throw new InvalidOperationException(MissingHistory);
        if (source == CodexRouteSource.Unknown)
            throw new InvalidOperationException("当前 Codex 路由不明确，请检查配置后重试。");
        var original = new CodexToml(snapshot.Desired);
        // Use the fixed path and a throwaway binding to validate the exact edit shape without accessing the helper or vault.
        var prospective = new CodexToml(ApplyToml(document, original, model, installedHelperPath, Guid.Empty, binding is not null));
        if (ReadText(prospective.Get("model_provider")) != "beebridge" || ReadText(prospective.Get(CommandPath)) != installedHelperPath)
            throw CodexToml.Invalid();
        return new(this, scope, target, model, snapshot, restoring: false,
            binding, Changes(document, prospective, rotatesCredential: binding is not null));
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
        if (after.Get(ProviderPath) is not null || Source(after) is CodexRouteSource.BeeBridge or CodexRouteSource.Unknown)
            throw new InvalidOperationException(MissingHistory);
        var binding = ManagedBinding(before);
        // A prepared operation may be recovered when the file still equals the original.
        if (binding is null && !RouteTransaction.Equal(edit.Expected, edit.Desired)) throw new InvalidOperationException(MissingHistory);
        return new(this, scope, target, null, edit, restoring: true, binding, Changes(before, after, rotatesCredential: false));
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
        if (!CodexToml.SameValue(recorded.Get("model_provider"), live.Get("model_provider")) ||
            !CodexToml.SameValue(recorded.Get(ProviderPath), live.Get(ProviderPath)) || ManagedBinding(recorded) is null)
            return false;

        var original = new CodexToml(baseline);
        // Existing journals describe model ownership through the change made at connection time.
        var appliedModel = recorded.Get("model");
        bool managedModel = !CodexToml.SameValue(original.Get("model"), appliedModel);
        if (managedModel && !CodexToml.SameValue(appliedModel, live.Get("model"))) return false;

        var editor = new CodexRouteTomlEditor(live);
        editor.RestoreRootString("model_provider", original);
        if (managedModel) editor.RestoreRootString("model", original);
        editor.RemoveProvider(hadProviders: original.Get("model_providers") is not null);
        byte[] merged = editor.Finish();
        var result = new CodexToml(merged);
        if (result.Get(ProviderPath) is not null || Source(result) is CodexRouteSource.BeeBridge or CodexRouteSource.Unknown)
            return false;
        restored = baseline is null && string.IsNullOrWhiteSpace(result.Text) ? null : merged;
        return true;
    }

    private bool OtherChannelOwns(string scope) => otherChannelTransactions?.ActiveScopes().Contains(scope, StringComparer.Ordinal) == true;

    private static string ScopeFor(string path)
    {
        string normalized = path.ToUpperInvariant();
        return Prefix + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(normalized))).ToLowerInvariant();
    }

    private bool OtherHelper(CodexToml document)
    {
        var command = ReadText(document.Get(CommandPath));
        return command is not null && !CodexPaths.SamePath(NormalizeCommand(command), installedHelperPath);
    }

    private Guid? ManagedBinding(CodexToml document)
    {
        var provider = document.Get(ProviderPath);
        if (provider is null) return null;
        var auth = provider.Children.GetValueOrDefault("auth");
        if (ReadText(document.Get("model_provider")) != "beebridge" || !provider.IsTable || provider.Children.Count != 4 ||
            ReadText(provider.Children.GetValueOrDefault("name")) != "BeeBridge" ||
            ReadText(provider.Children.GetValueOrDefault("base_url")) != Gateway ||
            ReadText(provider.Children.GetValueOrDefault("wire_api")) != "responses" || auth is null ||
            !auth.IsTable || auth.Children.Count != 4 || !CodexPaths.SamePath(NormalizeCommand(ReadText(document.Get(CommandPath))), installedHelperPath) ||
            auth.Children.GetValueOrDefault("timeout_ms")?.Value is not 5000L ||
            auth.Children.GetValueOrDefault("refresh_interval_ms")?.Value is not 0L ||
            auth.Children.GetValueOrDefault("args")?.Value is not IReadOnlyList<CodexToml.Node> { Count: 3 } args ||
            args[0].Value is not "credential" || args[1].Value is not "--id" || args[2].Value is not string text ||
            !Guid.TryParseExact(text, "D", out var id) || text != id.ToString("D") || id == Guid.Empty)
            throw new InvalidOperationException(MissingHistory);
        return id;
    }

    private static string Binding(Guid id) => $"route/{id:D}";

    private void TryDiscardUnusedBinding(CodexRoutePreview preview, string name)
    {
        try
        {
            // An active or pending journal may hold the only recovery material for a partially published route.
            if (!RouteTransaction.Equal(CodexPaths.ReadConfig(preview.Target), preview.Snapshot.Expected)) return;
            if (ActiveScopes().Contains(preview.Scope, StringComparer.Ordinal) &&
                !RouteTransaction.Equal(RestoreEdit(preview.Scope, preview.Context).Expected, preview.Snapshot.Expected)) return;
            secrets.Delete(name);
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
        if (preview.BindingId != current.BindingId || !RouteTransaction.Equal(preview.Snapshot.Expected, current.Snapshot.Expected) ||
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

    private static string? ReadText(CodexToml.Node? node) => node is null ? null : node.Value as string ?? throw CodexToml.Invalid();

    private static CodexRouteSource Source(CodexToml document)
    {
        _ = ReadText(document.Get("model"));
        var providers = document.Get("model_providers");
        if (providers is not null && !providers.IsTable) return CodexRouteSource.Unknown;
        string provider = ReadText(document.Get("model_provider")) ?? "openai";
        if (provider == "openai")
        {
            if (providers?.Children.ContainsKey("openai") == true) return CodexRouteSource.Unknown;
            var endpoints = new[] { "openai_base_url", "chatgpt_base_url" }.Select(key => ReadText(document.Get(key)))
                .Where(value => value is not null).Select(value => Endpoint(value!)).ToArray();
            if (endpoints.Contains(CodexRouteSource.Unknown) ||
                endpoints.Contains(CodexRouteSource.BeeBridge) && endpoints.Contains(CodexRouteSource.Other)) return CodexRouteSource.Unknown;
            if (endpoints.Contains(CodexRouteSource.BeeBridge)) return CodexRouteSource.BeeBridge;
            return endpoints.Contains(CodexRouteSource.Other) ? CodexRouteSource.Other : CodexRouteSource.Official;
        }
        var custom = providers?.Children.GetValueOrDefault(provider);
        if (custom?.IsTable == true && ReadText(custom.Children.GetValueOrDefault("base_url")) is string baseUrl)
            return Endpoint(baseUrl);
        return provider is "ollama" or "lmstudio" or "ollama-chat" ? CodexRouteSource.Other : CodexRouteSource.Unknown;
    }

    private static CodexRouteSource Endpoint(string value)
    {
        if (!Uri.TryCreate(value, UriKind.Absolute, out var uri) || uri.Host.Length == 0 || uri.Scheme is not ("https" or "http"))
            return CodexRouteSource.Unknown;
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

    private static byte[] ApplyToml(CodexToml before, CodexToml baseline, string? model, string helper, Guid binding, bool active)
    {
        var editor = new CodexRouteTomlEditor(before);
        if (model is not null) editor.RootString("model", model);
        else if (active) editor.RestoreRootString("model", baseline);
        editor.RootString("model_provider", "beebridge");
        string args = $"[\"credential\", \"--id\", \"{binding:D}\"]";
        if (active)
        {
            editor.Replace(before.Get(CommandPath)!, CodexToml.Quote(helper));
            editor.Replace(before.Get([.. ProviderPath, "auth", "args"])!, args);
        }
        else editor.AddProvider(helper, args);
        return editor.Finish();
    }

    private static IReadOnlyList<CodexRouteChange> Changes(CodexToml before, CodexToml after, bool rotatesCredential)
    {
        var changes = new List<CodexRouteChange>();
        string[][] fields = [["model_provider"], ["model"], [.. ProviderPath, "name"], [.. ProviderPath, "base_url"],
            [.. ProviderPath, "wire_api"], CommandPath, [.. ProviderPath, "auth", "args"],
            [.. ProviderPath, "auth", "timeout_ms"], [.. ProviderPath, "auth", "refresh_interval_ms"]];
        foreach (var field in fields)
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
        long number => FormattableString.Invariant($"{number}"),
        IReadOnlyList<CodexToml.Node> => "本机凭据绑定",
        _ => null
    };
}
