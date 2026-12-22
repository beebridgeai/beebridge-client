using BeeBridge.Core;
using BeeBridge.Platform;

namespace BeeBridge.App;

public sealed record ToolCard(bool Installed, string Current, string? Notice = null, bool UsingBeeBridge = false,
    ToolBindingStatus? Binding = null, bool NeedsRestart = false, ToolWorkspaceBinding? ManualWorkspace = null,
    bool SupportsModelEdit = false, WorkBuddyConfiguration? WorkBuddy = null);
public sealed record HomeView(string? Account, string Balance, ToolCard Codex, ToolCard Claude, ToolCard WorkBuddy,
    bool StartAtLogin, string? Notice = null, long? AccountId = null);
public sealed record UsageView(string Amount, string? Notice, IReadOnlyList<UsageDay>? Daily = null, string? Sync = null);
public sealed record KeyChoice(long Id, string Label);
public sealed record ModelChoices(IReadOnlyList<string> Models, bool CanKeepDefault);
public sealed record CodexContext(string ConfigDirectory, string ProjectDirectory, string Profile);
public sealed record ChangeRequest(DesktopTool Tool, long KeyId, string? Model, CodexContext Context,
    string? KeyLabel = null, bool PreserveModel = false, IReadOnlyList<WorkBuddyModel>? WorkBuddyModels = null);
public sealed record WorkBindingPreview(string Description, Func<AuthorizedWorkKey, WorkspaceKey?, CancellationToken, Task<ChangePreview>> PrepareAsync);
public sealed record ChangePreview(string Description, Func<CancellationToken, Task> ConfirmAsync);
public sealed record ClaudeGuide(string Instructions, Uri OfficialInstructions, string? ActionLabel = null, Action? Advance = null);

/// <summary>Both the window and tray use these operations. Each settings write requires a fresh preview.</summary>
public interface IWindowsDesktop
{
    Task<HomeView> ReadHomeAsync(CancellationToken token);
    Task<ToolCard> ReadCardAsync(DesktopTool tool);
    Task ConnectAsync(CancellationToken token);
    Task ConnectWithWorkspacesAsync(CancellationToken token) => ConnectAsync(token);
    Task<WorkspaceDirectory> ReadWorkspacesAsync(CancellationToken token) => throw new WorkspaceException(WorkspaceErrorCode.Unavailable);
    Task<WorkspaceSummary> ReadWorkspaceSummaryAsync(WorkspaceMembership workspace, int days, CancellationToken token) =>
        throw new WorkspaceException(WorkspaceErrorCode.Unavailable);
    Task<WorkspaceKeyList> ListWorkKeysAsync(WorkspaceMembership workspace, CancellationToken token) =>
        throw new WorkspaceException(WorkspaceErrorCode.Unavailable);
    Task<AuthorizedWorkKey> AuthorizeWorkKeyAsync(WorkspaceMembership workspace, WorkspaceKey? key, DesktopTool tool,
        WorkKeyDelivery delivery, CancellationToken token) => throw new WorkspaceException(WorkspaceErrorCode.Unavailable);
    Task<WorkBindingPreview> PreviewWorkBindingAsync(WorkspaceMembership workspace, DesktopTool tool,
        CancellationToken token) => throw new WorkspaceException(WorkspaceErrorCode.Unavailable);
    Task PreflightWorkImportAsync(CancellationToken token) => throw new WorkspaceException(WorkspaceErrorCode.Unavailable);
    Task ExportWorkProfileAsync(string destination, WorkspaceMembership workspace, WorkspaceKey? key, CancellationToken token) =>
        throw new WorkspaceException(WorkspaceErrorCode.Unavailable);
    void RecordWorkImportKey(WorkspaceMembership workspace, WorkspaceKey key, CancellationToken token) =>
        throw new WorkspaceException(WorkspaceErrorCode.Unavailable);
    void OpenWorkspaceKeys(WorkspaceMembership workspace) => OpenConsole();
    string? PreferredWorkspace(CancellationToken token) => null;
    void SetPreferredWorkspace(string? tenantId, CancellationToken token) { }
    void Disconnect();
    Task<UsageView> ReadOverviewAsync(CancellationToken token);
    Task<UsageReport> ReadUsageAsync(UsageRange range, UsageCalendarSpan span, CancellationToken token);
    Task OpenAsync(DesktopTool tool, Func<Task<bool>>? confirmRestart = null, CancellationToken token = default);
    Task<string> DownloadInstallerAsync(DesktopTool tool, IProgress<int> progress, CancellationToken token);
    Task InstallAsync(DesktopTool tool, string path);
    void OpenConsole();
    void SetStartAtLogin(bool enabled);
    CodexContext ReadCodexContext();
    void SaveCodexContext(CodexContext context);
    void OpenCodexTerminal(CodexContext context);
    Task<IReadOnlyList<KeyChoice>> ListKeysAsync(CancellationToken token);
    Task<ModelChoices> ListModelsAsync(DesktopTool tool, long keyId, CancellationToken token);
    bool ClaudeNeedsGuide(bool restore);
    ClaudeGuide GetClaudeGuide(bool restore);
    Task ExportClaudeProfileAsync(string destination, long keyId, string? model, CancellationToken token);
    Task<string> RevealSelectedKeyAsync(long keyId, CancellationToken token);
    Task<ChangePreview> PreviewAsync(ChangeRequest request, CancellationToken token);
    Task<ChangePreview> PreviewRestoreAsync(DesktopTool tool, CancellationToken token);
}
