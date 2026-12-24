using System.Globalization;
using BeeBridge.Core;
using BeeBridge.Platform;

namespace BeeBridge.App;

internal sealed partial class WindowsDesktop
{
    public Task<WorkspaceDirectory> ReadWorkspacesAsync(CancellationToken token) => account.ReadWorkspacesAsync(token);

    public Task<WorkspaceSummary> ReadWorkspaceSummaryAsync(WorkspaceMembership workspace, int days, CancellationToken token) =>
        account.ReadWorkspaceSummaryAsync(workspace, days, token);

    public string? PreferredWorkspace(CancellationToken token) => account.ReadPreferredWorkspace(token);

    public void SetPreferredWorkspace(string? tenantId, CancellationToken token) => account.SetPreferredWorkspace(tenantId, token);

    public Task<WorkspaceKeyList> ListWorkKeysAsync(WorkspaceMembership workspace, CancellationToken token) =>
        account.ReadWorkspaceKeyListAsync(workspace, token);

    public Task<AuthorizedWorkKey> AuthorizeWorkKeyAsync(WorkspaceMembership workspace, WorkspaceKey? key, DesktopTool tool,
        WorkKeyDelivery delivery, CancellationToken token) => account.AuthorizeWorkKeyAsync(workspace, key,
            tool switch
            {
                DesktopTool.Codex => WorkKeyTool.Codex,
                DesktopTool.Claude => WorkKeyTool.Claude,
                _ => throw new InvalidOperationException("此工具不支持工作 Key。")
            }, delivery, token);

    public void OpenWorkspaceKeys(WorkspaceMembership workspace)
    {
        if (!Guid.TryParseExact(workspace.TenantId, "D", out var id)) throw new WorkspaceException(WorkspaceErrorCode.InvalidResponse);
        DesktopApplications.OpenWeb(new Uri($"https://beeaicloud.com/t/{id:D}/keys"));
    }

    public async Task<WorkBindingPreview> PreviewWorkBindingAsync(WorkspaceMembership workspace, DesktopTool tool, CancellationToken token)
    {
        long generation = Interlocked.Read(ref accountGeneration);
        long owner = OwnerForBinding();
        if (tool == DesktopTool.Codex)
        {
            var context = preferences.Read();
            var plan = codex.PreviewBinding(PlatformContext(context));
            _ = InstalledBuild.VerifiedHelper();
            EnsureSession(generation, token);
            return new(Describe(plan), async (grant, selectedKey, ct) =>
            {
                EnsureSession(generation, ct);
                var key = CheckWorkSelection(grant, selectedKey);
                var credential = grant.TakeKey(owner, workspace, key, WorkKeyTool.Codex, WorkKeyDelivery.Configure, ct);
                var receipt = WorkBinding(owner, workspace, key);
                await ValidateWorkBindingAsync(workspace, key, credential, ModelProtocol.Responses,
                    string.IsNullOrEmpty(plan.FixedModel) ? [] : [plan.FixedModel], ct);
                EnsureSession(generation, ct);
                if (context != preferences.Read()) throw new InvalidOperationException("Codex 配置位置已变化，请重新预览。");
                return new ChangePreview(Describe(plan), confirmed =>
                {
                    EnsureSession(generation, confirmed);
                    if (context != preferences.Read()) throw new InvalidOperationException("Codex 配置位置已变化，请重新预览。");
                    codex.ConfirmConnect(plan, credential, receipt);
                    return Task.CompletedTask;
                });
            });
        }

        if (tool != DesktopTool.Claude) throw new InvalidOperationException("此工具不支持工作 Key。");
        var installation = await DetectClaudeAsync() ?? throw new InvalidOperationException("尚未安装 Claude Desktop。");
        EnsureSession(generation, token);
        var claudePlan = claude.PreviewBinding(installation);
        _ = InstalledBuild.VerifiedHelper();
        EnsureSession(generation, token);
        return new(claudePlan.Summary, async (grant, selectedKey, ct) =>
        {
            var current = await DetectClaudeAsync() ?? throw new InvalidOperationException("未找到预览时的 Claude 安装。");
            EnsureSession(generation, ct);
            var key = CheckWorkSelection(grant, selectedKey);
            var credential = grant.TakeKey(owner, workspace, key, WorkKeyTool.Claude, WorkKeyDelivery.Configure, ct);
            var receipt = WorkBinding(owner, workspace, key);
            await ValidateWorkBindingAsync(workspace, key, credential, ModelProtocol.Messages, claudePlan.FixedModels, ct);
            EnsureSession(generation, ct);
            return new ChangePreview(claudePlan.Summary, confirmed =>
            {
                EnsureSession(generation, confirmed);
                claude.ApplyBinding(claudePlan, current, credential, receipt);
                return Task.CompletedTask;
            });
        });

        static WorkspaceKey CheckWorkSelection(AuthorizedWorkKey grant, WorkspaceKey? selectedKey)
        {
            if (grant.CreatedDefault != (selectedKey is null)) throw new WorkspaceException(WorkspaceErrorCode.TargetChanged);
            return selectedKey ?? grant.Key;
        }
    }

    public async Task PreflightWorkImportAsync(CancellationToken token)
    {
        long generation = Interlocked.Read(ref accountGeneration);
        var installation = await DetectClaudeAsync() ?? throw new InvalidOperationException("尚未安装 Claude Desktop。");
        EnsureSession(generation, token);
        claude.CheckManualImport(installation);
    }

    public async Task ExportWorkProfileAsync(string destination, WorkspaceMembership workspace, WorkspaceKey? key, CancellationToken token)
    {
        var generation = Interlocked.Read(ref accountGeneration);
        var receipt = WorkBinding(OwnerForBinding(), workspace, key);
        var keys = await account.ReadWorkspaceKeyListAsync(workspace, token);
        if (key is null ? !keys.CanCreateDefault : !keys.Items.Any(candidate => candidate.Uuid == key.Uuid && candidate.Version == key.Version))
            throw new WorkspaceException(WorkspaceErrorCode.TargetChanged);
        var installation = await DetectClaudeAsync();
        EnsureSession(generation, token);
        claude.SaveImport(destination, installation: installation, workspace: receipt);
    }

    public void RecordWorkImportKey(WorkspaceMembership workspace, WorkspaceKey key, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        claude.RecordManualWorkKey(WorkBinding(OwnerForBinding(), workspace, key));
    }

    private async Task ValidateWorkBindingAsync(WorkspaceMembership workspace, WorkspaceKey key, string credential,
        ModelProtocol protocol, IReadOnlyList<string> fixedModels, CancellationToken token)
    {
        await account.ValidateWorkspaceModelKeyAsync(credential, protocol, fixedModels, token);
        var keys = await account.ReadWorkspaceKeysAsync(workspace, token);
        if (!keys.Any(current => current.Uuid == key.Uuid && current.Version == key.Version && current.Group == key.Group && current.Name == key.Name))
            throw new WorkspaceException(WorkspaceErrorCode.TargetChanged);
    }

    private static ToolWorkspaceBinding WorkBinding(long owner, WorkspaceMembership workspace, WorkspaceKey? key) =>
        new(owner, key?.Uuid, key is null ? WorkspaceKeyList.DefaultKeyName : $"{key.Name}  {key.MaskedKey}",
            workspace.TenantId, workspace.MemberId, workspace.WorkUserId, workspace.Name, key?.Version);

    private ToolWorkspaceBinding PersonalBinding(ChangeRequest request) =>
        new(OwnerForBinding(), request.KeyId.ToString(CultureInfo.InvariantCulture), request.KeyLabel ?? "个人 API Key");

    private long OwnerForBinding() => account.Current?.Id ?? throw new AccountException(AccountErrorCode.NotConnected);
}
