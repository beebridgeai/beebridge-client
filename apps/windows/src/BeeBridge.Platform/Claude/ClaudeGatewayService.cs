using BeeBridge.Core;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security;
using System.Text.Json;

namespace BeeBridge.Platform;

public sealed partial class ClaudeGatewayService
{
    public const string GatewayBaseUrl = "https://api.beeaicloud.com";
    private const string ProgressName = "claude/desktop-gateway-state-v1";
    private const string Conflict = "Claude 配置或操作已发生变化，请刷新后重新预览。";
    private const string SecureImportUpgrade = "当前 Claude 版本早于 4.4212.0。请先更新 Claude Desktop，再导入配置并填写 Key。";
    private static readonly Version SecureStorageVersion = new(4, 4212, 0);

    // A production row requires Windows evidence of profile selection, helper invocation,
    // a successful Messages request, and restoration for this exact installation combination.
    // The official configuration reference documents the storage paths and helper contract,
    // but does not define the version-specific JSON index shape used by the picker.
    internal static IReadOnlyList<ClaudeGatewaySupport> SupportedInstallations { get; } = [];
    private static readonly ClaudeDesktopInstallation PreviewMsix = new(new Version(19, 9903, 1, 0), "msix", Architecture.X64);
    private readonly int? previewBuild;

    private readonly Func<RouteTransaction> routeJournal;
    private readonly ISecretStore secrets;
    private readonly Func<string>? verifiedHelperPath;
    private readonly ClaudeGatewayFiles files;
    private readonly IReadOnlyList<ClaudeGatewaySupport> supports;
    private readonly Func<ClaudePolicySource> policy;
    private readonly Func<bool> isClaudeRunning;
    private static readonly object Gate = new();

    public ClaudeGatewayService(RouteTransaction routes, ISecretStore secrets, Func<string>? verifiedHelperPath = null,
        bool preview = false)
        : this(() => routes, secrets, verifiedHelperPath,
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            SupportedInstallations, ClaudeGatewayPolicy.Read, IsClaudeRunning, preview ? Environment.OSVersion.Version.Build : null) { }

    internal ClaudeGatewayService(Func<RouteTransaction> routeJournal, ISecretStore secrets, Func<string>? verifiedHelperPath,
        string localAppData, string roamingAppData, IReadOnlyList<ClaudeGatewaySupport> supports,
        Func<ClaudePolicySource> policy, Func<bool> isClaudeRunning, int? previewBuild = null)
    {
        this.routeJournal = routeJournal;
        this.secrets = secrets;
        this.verifiedHelperPath = verifiedHelperPath;
        files = new ClaudeGatewayFiles(localAppData, roamingAppData);
        this.supports = supports;
        this.policy = policy;
        this.isClaudeRunning = isClaudeRunning;
        this.previewBuild = previewBuild;
    }

    public ClaudeGatewayState Inspect(ClaudeDesktopInstallation? installation = null)
    {
        lock (Gate)
        {
            try
            {
                var managed = policy();
                if (managed != ClaudePolicySource.None)
                    return new(ClaudeGatewayStage.Managed, null, null, false, false, PolicyMessage(managed));
                var progress = ReadProgress();
                var support = FindSupport(installation);
                bool active = (progress?.Automatic == true || support is not null) && HasAutomaticRoute();
                if (active)
                {
                    try
                    {
                        var restore = BuildRestore(installation);
                        if (progress?.Id != restore.Id) progress = Progress.AutomaticApply(restore.Id);
                        if (!restore.ActiveSelection || progress.Stage == ClaudeGatewayStage.RestoreRestartRequired)
                            return new(ClaudeGatewayStage.Unavailable, progress.Id, null, false, true,
                                "上次配置切换尚未完成。请重新预览并还原原配置。") { IsAutomatic = true };
                        if (progress.Stage == ClaudeGatewayStage.Verified &&
                            (support is null || support.Installation != progress.Installation))
                            return new(ClaudeGatewayStage.AwaitingVerification, progress.Id, null, false, true,
                                "当前安装组合尚未验证，仍可离线恢复原配置。") { IsAutomatic = true };
                        return State(progress, canRestore: true);
                    }
                    catch (Exception error) when (IsInspectionFailure(error))
                    {
                        return new(ClaudeGatewayStage.Unavailable, progress?.Id, null, false, false,
                            "Claude 配置已经变动或无法安全读取。请在 Claude 中切回原配置。") { IsAutomatic = true };
                    }
                }

                if (!SupportsSecureImport(installation) && progress?.Stage != ClaudeGatewayStage.RestoreRestartRequired)
                    return new(ClaudeGatewayStage.Unavailable, progress?.Id, progress?.ImportPath, false, false, SecureImportUpgrade);
                bool canApply = support is not null && CanPreviewApply(support);
                if (progress is { Automatic: true } && progress.Stage != ClaudeGatewayStage.RestoreRestartRequired)
                    progress = null;
                if (progress is { Stage: ClaudeGatewayStage.Verified } &&
                    (installation is null || progress.Installation != installation))
                    return State(progress with { Stage = ClaudeGatewayStage.AwaitingVerification }, canApply: canApply);
                return State(progress, canApply: canApply);
            }
            catch (Exception error) when (IsInspectionFailure(error))
            {
                return new(ClaudeGatewayStage.Unavailable, null, null, false, false, "无法确认 Claude 策略或恢复记录，请刷新后重试。");
            }
        }
    }

    public void CheckManualImport(ClaudeDesktopInstallation? installation)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            if (!SupportsSecureImport(installation)) throw new InvalidOperationException(SecureImportUpgrade);
            EnsureManualRoute();
        }
    }

    public ClaudeGatewayState SaveImport(string path, string? model = null, string? selectedKey = null,
        ClaudeDesktopInstallation? installation = null, ToolWorkspaceBinding? workspace = null)
    {
        lock (Gate)
        {
            CheckManualImport(installation);
            ClaudeGatewayFiles.ValidateModel(model, selectedKey);
            if (!Path.IsPathFullyQualified(path)) throw new InvalidOperationException("请选择 JSON 文件的完整保存路径。");
            string destination = OperatingSystem.IsWindows() ? WindowsRouteFiles.Normalize(path) : Path.GetFullPath(path);
            files.CheckExportPath(destination);
            CleanInactiveBinding();
            ClaudeGatewayFiles.SaveExport(destination, ClaudeGatewayFiles.CreateProfile(model));
            return SaveProgress(new Progress(Guid.NewGuid(), ClaudeGatewayStage.ManualImport, false, destination, DateTimeOffset.UtcNow)
                { ManualWorkspace = workspace });
        }
    }

    public ClaudeGatewayState MarkApplied(Guid operationId) => Advance(operationId, ClaudeGatewayStage.ManualImport, ClaudeGatewayStage.RestartRequired);

    public ClaudeGatewayState MarkRelaunched(Guid operationId)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            var progress = RequireProgress(operationId);
            if (progress.Stage == ClaudeGatewayStage.RestoreRestartRequired)
            {
                if (HasAutomaticRoute()) throw new InvalidOperationException(Conflict);
                RouteBindings.DeleteChain(secrets, TransactionScope, progress.CredentialId ?? operationId);
                return SaveProgress(null);
            }
            if (progress.Automatic && !MatchesActiveSelection(operationId)) throw new InvalidOperationException(Conflict);
            return Advance(progress, ClaudeGatewayStage.RestartRequired, ClaudeGatewayStage.AwaitingVerification,
                canRestore: progress.Automatic);
        }
    }

    public ClaudeGatewayState BeginManualRestore(Guid operationId)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            EnsureManualRoute();
            var progress = RequireProgress(operationId);
            if (progress.Automatic) throw new InvalidOperationException("请在 Claude 中切回原配置，或重新预览蜂桥的自动恢复。");
            return SaveProgress(progress with { Stage = ClaudeGatewayStage.ManualRestore, Since = DateTimeOffset.UtcNow });
        }
    }

    public ClaudeGatewayState MarkRestored(Guid operationId)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            EnsureManualRoute();
            if (RequireProgress(operationId).Stage != ClaudeGatewayStage.ManualRestore)
                throw new InvalidOperationException(Conflict);
            return SaveProgress(null);
        }
    }

    // User actions do not supply request evidence. Keep ingestion internal until a service adapter
    // can correlate a real, successful Messages request to this operation.
    internal ClaudeGatewayState RecordVerifiedRequest(ClaudeGatewayRequestEvidence evidence)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            var progress = RequireProgress(evidence.OperationId);
            if (progress.Stage != ClaudeGatewayStage.AwaitingVerification || evidence.Installation.Version is null ||
                string.IsNullOrWhiteSpace(evidence.Installation.Channel) || evidence.RespondedAt < progress.Since ||
                evidence.RespondedAt > DateTimeOffset.UtcNow || string.IsNullOrWhiteSpace(evidence.RequestId) ||
                (progress.Automatic && (progress.Installation != evidence.Installation || !MatchesActiveSelection(progress.Id))))
                throw new InvalidOperationException("缺少本次 Claude 操作重启后的请求凭据。");
            progress = progress with { Stage = ClaudeGatewayStage.Verified, Since = evidence.RespondedAt, Installation = evidence.Installation };
            SaveProgress(progress);
            return State(progress, canRestore: progress.Automatic);
        }
    }

    public ClaudeGatewayPlan PreviewApply(ClaudeDesktopInstallation installation, string? model = null)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            var support = RequireSupport(installation);
            EnsureNoAutomaticRoute();
            ClaudeGatewayFiles.ValidateModel(model);
            if (verifiedHelperPath is null) throw new InvalidOperationException("凭据助手不可用，请使用 Claude 的导入向导。");
            var library = files.Library(support.LibraryLocation);
            var indexPath = Path.Combine(library, ClaudeGatewayFiles.MetadataName);
            var index = files.IndexForApply(support);
            var originalPath = ProfilePath(library, index.AppliedId);
            using var original = OpenOriginal(originalPath);
            Guid id = Guid.NewGuid();
            var profilePath = ProfilePath(library, id.ToString("D"))!;
            if (ClaudeGatewayFiles.Exists(profilePath)) throw new InvalidOperationException(Conflict);
            return new(installation, id, model,
                [new(profilePath, null, null), new(indexPath, index.Bytes, index.Adding(id))], false, originalPath);
        }
    }

    public ClaudeGatewayState Apply(ClaudeGatewayPlan plan, ClaudeDesktopInstallation installation, string selectedKey,
        ToolWorkspaceBinding? workspace = null)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            var support = RequireSupport(installation);
            EnsureNoAutomaticRoute();
            CheckPlan(plan, installation, restoring: false);
            EnsureClaudeExited();
            var index = files.IndexForApply(support);
            if (!SamePath(Path.GetDirectoryName(plan.Edits[1].Path), files.Library(support.LibraryLocation)) ||
                !RouteTransaction.Equal(plan.Edits[1].Expected, index.Bytes))
                throw new InvalidOperationException(Conflict);
            ClaudeGatewayFiles.ValidateModel(plan.Model, selectedKey);
            if (selectedKey.Length is < 8 or > 2560 || selectedKey.Any(character => character is < '!' or > '~'))
                throw new InvalidOperationException("请选择有效的蜂桥 API Key。");
            string helper = RequireHelperPath();
            using var original = OpenOriginal(plan.OriginalProfilePath);
            var profile = plan.Edits[0] with { Desired = ClaudeGatewayFiles.CreateProfile(plan.Model, helper, plan.Id) };
            var previous = ReadProgress();
            CleanInactiveBinding();
            var progress = Progress.AutomaticApply(plan.Id) with { Installation = installation };
            SaveProgress(progress);
            try
            {
                RouteBindings.Write(secrets, TransactionScope, plan.Id, selectedKey, workspace, previous: null);
                EnsureLocalChangesAllowed();
                EnsureClaudeExited();
                var journal = routeJournal();
                if (index.Bytes is null) journal.CreateConfigDirectory(files.Library(support.LibraryLocation));
                journal.Apply(TransactionScope, [profile, plan.Edits[1]]);
            }
            catch
            {
                // If publication may have happened, retain the credential for journal recovery.
                if (!HasAutomaticRoute())
                {
                    RouteBindings.DeleteChain(secrets, TransactionScope, plan.Id);
                    SaveProgress(previous is { Automatic: false } ? previous : null);
                }
                throw;
            }
            return State(progress, canRestore: true);
        }
    }

    public ClaudeGatewayPlan PreviewRestore(ClaudeDesktopInstallation? installation = null)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            return BuildRestore(installation);
        }
    }

    public ClaudeGatewayState Restore(ClaudeGatewayPlan plan, ClaudeDesktopInstallation? installation = null)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            CheckPlan(plan, installation, restoring: true);
            EnsureClaudeExited();
            using var original = OpenOriginal(plan.OriginalProfilePath);
            var previous = ReadProgress();
            var credential = previous?.CredentialId ?? plan.Id;
            var progress = Progress.AutomaticApply(plan.Id) with { Stage = ClaudeGatewayStage.RestoreRestartRequired, CredentialId = credential };
            SaveProgress(progress);
            try
            {
                EnsureLocalChangesAllowed();
                EnsureClaudeExited();
                routeJournal().Restore(TransactionScope, plan.Edits);
            }
            catch
            {
                if (HasAutomaticRoute()) SaveProgress(previous);
                throw;
            }
            RouteBindings.DeleteChain(secrets, TransactionScope, credential);
            return State(progress);
        }
    }

    private ClaudeGatewayPlan BuildRestore(ClaudeDesktopInstallation? installation, bool requireSettled = false)
    {
        if (!HasAutomaticRoute()) throw new InvalidOperationException("没有需要自动恢复的 Claude 配置。");
        var edits = routeJournal().PreviewRestore(TransactionScope, merge: null, requireSettled);
        var index = edits.FirstOrDefault(edit => SamePath(Path.GetFileName(edit.Path), ClaudeGatewayFiles.MetadataName));
        var library = index is null ? null : Path.GetDirectoryName(index.Path);
        var profile = edits.FirstOrDefault(edit => edit != index);
        if (edits.Count != 2 || index is null || library is null ||
            !Enum.GetValues<ClaudeLibraryLocation>().Any(location => SamePath(library, files.Library(location))) ||
            profile is null || profile.Desired is not null ||
            !Guid.TryParseExact(Path.GetFileNameWithoutExtension(profile.Path), "D", out var id) ||
            !SamePath(profile.Path, ProfilePath(library, id.ToString("D"))))
            throw new InvalidOperationException(Conflict);
        var oldIndex = index.Desired is null ? null : ClaudeGatewayFiles.ParseIndex(index.Desired);
        var currentIndex = ClaudeGatewayFiles.Exists(index.Path) ? ClaudeGatewayFiles.ReadIndex(index.Path) : null;
        if (!RouteTransaction.Equal(currentIndex?.Bytes, index.Expected) || oldIndex?.Ids.Contains(id.ToString("D")) == true)
            throw new InvalidOperationException(Conflict);
        bool selected = currentIndex?.AppliedId == id.ToString("D");
        if (selected && profile.Expected is null) throw new InvalidOperationException(Conflict);
        if (profile.Expected is null)
        {
            if (ClaudeGatewayFiles.Exists(profile.Path)) throw new InvalidOperationException(Conflict);
        }
        else
        {
            using var savedProfile = ClaudeGatewayFiles.OpenExisting(profile.Path);
            if (!ClaudeGatewayFiles.Matches(savedProfile, profile.Expected)) throw new InvalidOperationException(Conflict);
        }
        var originalPath = ProfilePath(library, oldIndex?.AppliedId);
        using var original = OpenOriginal(originalPath);
        return new(installation, id, null, [index, profile], true, originalPath, selected);
    }

    private bool MatchesActiveSelection(Guid id)
    {
        var plan = BuildRestore(null);
        return plan.ActiveSelection && plan.Id == id;
    }

    private bool CanPreviewApply(ClaudeGatewaySupport support)
    {
        try
        {
            RequireHelperPath();
            var library = files.Library(support.LibraryLocation);
            var index = files.IndexForApply(support);
            using var original = OpenOriginal(ProfilePath(library, index.AppliedId));
            return true;
        }
        catch (Exception error) when (IsInspectionFailure(error)) { return false; }
    }

    // Anthropic introduced DPAPI protection for locally saved API keys in 4.4212.0.
    private static bool SupportsSecureImport(ClaudeDesktopInstallation? installation) =>
        installation?.Version is not { } version || version >= SecureStorageVersion;

    private ClaudeGatewaySupport? FindSupport(ClaudeDesktopInstallation? installation)
    {
        if (installation is not { Version: not null, Architecture: not null } || string.IsNullOrWhiteSpace(installation.Channel))
            return null;
        if (previewBuild is int build && installation == PreviewMsix)
        {
            try
            {
                if (files.ResolveMsixLibrary(build) is { } location)
                    return new(installation, location, AllowFirstRun: true);
            }
            catch (Exception error) when (IsInspectionFailure(error)) { return null; }
        }
        return supports.FirstOrDefault(support => support.Installation == installation);
    }

    private ClaudeGatewaySupport RequireSupport(ClaudeDesktopInstallation? installation) => FindSupport(installation) ??
        throw new InvalidOperationException("尚未验证当前 Claude 版本和安装渠道，请使用 Claude 的导入向导。");

    private static void CheckPlan(ClaudeGatewayPlan plan, ClaudeDesktopInstallation? installation, bool restoring)
    {
        if (plan.Restoring != restoring || plan.Installation != installation) throw new InvalidOperationException(Conflict);
    }

    private static FileStream? OpenOriginal(string? path) => path is null ? null : ClaudeGatewayFiles.OpenExisting(path);
    private static string? ProfilePath(string library, string? id) => id is null ? null : Path.Combine(library, id + ".json");
    private static bool SamePath(string? first, string? second) => string.Equals(first, second, StringComparison.OrdinalIgnoreCase);
    private bool HasAutomaticRoute() => routeJournal().ActiveScopes().Contains(TransactionScope, StringComparer.Ordinal);

    private void EnsureManualRoute()
    {
        // The external import does not depend on a Windows file journal. Consult it when
        // BeeBridge has an automatic operation that could still hold a live binding.
        if (ReadProgress()?.Automatic == true) EnsureNoAutomaticRoute();
    }

    private void EnsureNoAutomaticRoute()
    {
        if (HasAutomaticRoute()) throw new InvalidOperationException("请先恢复现有的 Claude 自动接入配置。");
    }

    private string RequireHelperPath()
    {
        string? path = verifiedHelperPath?.Invoke();
        if (path is null || !Path.IsPathFullyQualified(path) ||
            !string.Equals(Path.GetFileName(path), "BeeBridgeCredential.exe", StringComparison.OrdinalIgnoreCase) ||
            path.Any(char.IsControl) || path.Contains('"'))
            throw new InvalidOperationException("蜂桥凭据助手路径未通过核对。");
        using var helper = ClaudeGatewayFiles.OpenExisting(path);
        return path;
    }

    private void EnsureLocalChangesAllowed()
    {
        var source = policy();
        if (source != ClaudePolicySource.None) throw new InvalidOperationException(PolicyMessage(source));
    }

    private static string PolicyMessage(ClaudePolicySource source) =>
        $"Claude 的有效 Windows 策略位于 {(source == ClaudePolicySource.Machine ? "HKLM" : "HKCU")}。请联系管理员确认 Gateway 设置。";

    private void EnsureClaudeExited()
    {
        if (isClaudeRunning()) throw new InvalidOperationException("Claude 仍在运行。请在系统托盘右键点击 Claude，选择「Exit」后重试。");
    }

    private static bool IsClaudeRunning()
    {
        var processes = Process.GetProcessesByName("Claude");
        try { return processes.Length != 0; }
        finally { foreach (var process in processes) process.Dispose(); }
    }

    private static bool IsInspectionFailure(Exception error) => error is IOException or UnauthorizedAccessException or
        InvalidOperationException or ArgumentException or SecurityException or JsonException or System.ComponentModel.Win32Exception or
        System.Security.Cryptography.CryptographicException;
}
