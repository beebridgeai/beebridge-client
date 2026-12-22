using System.Globalization;

namespace BeeBridge.Core;

public sealed partial class DesktopAccountService
{
    public Task<WorkspaceDirectory> ReadWorkspacesAsync(CancellationToken token = default)
    {
        var context = Begin(token);
        return ReadAccountAsync(context, ct => workspaces.ListAsync(context.Session.Pat, context.Session.Snapshot.Id, ct), token);
    }

    public Task<WorkspaceSummary> ReadWorkspaceSummaryAsync(WorkspaceMembership workspace, int days, CancellationToken token = default)
    {
        var context = Begin(token);
        return ReadAccountAsync(context, ct => workspaces.ReadSummaryAsync(context.Session.Pat, context.Session.Snapshot.Id,
            workspace, days, ct), token);
    }

    public async Task<IReadOnlyList<WorkspaceKey>> ReadWorkspaceKeysAsync(WorkspaceMembership workspace, CancellationToken token = default) =>
        (await ReadWorkspaceKeyListAsync(workspace, token).ConfigureAwait(false)).Items;

    public Task<WorkspaceKeyList> ReadWorkspaceKeyListAsync(WorkspaceMembership workspace, CancellationToken token = default)
    {
        var context = Begin(token);
        return ReadAccountAsync(context, ct => workspaces.ReadKeysAsync(context.Session.Pat, context.Session.Snapshot.Id,
            workspace, () => Check(context, ct), ct), token);
    }

    public async Task<AuthorizedWorkKey> AuthorizeWorkKeyAsync(WorkspaceMembership workspace, WorkspaceKey? key,
        WorkKeyTool tool, WorkKeyDelivery delivery, CancellationToken token = default)
    {
        Context context;
        long order;
        DateTimeOffset patExpiresAt;
        CancellationToken displaySession = default;
        lock (gate)
        {
            context = Begin(token);
            order = ++context.Session.WorkKeyOrder;
            patExpiresAt = context.Session.Snapshot.ExpiresAt;
            context.Session.StopWorkKeyDisplay();
            if (delivery == WorkKeyDelivery.ManualDisplay) displaySession = context.Session.StartWorkKeyDisplay();
        }
        return await ReadAccountAsync(context, ct => workKeyAuthorization.RunAsync(context.Session.Pat, context.Session.Snapshot.Id,
            workspace, key, tool, delivery, VerifyCurrent, patExpiresAt, displaySession, ct), token).ConfigureAwait(false);

        void VerifyCurrent(CancellationToken ct)
        {
            lock (gate)
            {
                Check(context, ct);
                if (context.Session.WorkKeyOrder != order) throw new OperationCanceledException();
            }
        }
    }

    public async Task ValidateWorkspaceModelKeyAsync(string modelKey, ModelProtocol protocol,
        IReadOnlyList<string> fixedModels, CancellationToken token)
    {
        var context = Begin(token);
        if (AccountCredentialFormat.ModelKey(modelKey) is not string formatted || formatted != modelKey || !Enum.IsDefined(protocol))
            throw new AccountException(AccountErrorCode.InvalidKeySelection);

        if (fixedModels.Count == 0)
        {
            // Automatic model selection only needs a valid catalog and credential.
            await api.ValidateModelKeyAsync(modelKey, token).ConfigureAwait(false);
        }
        else
        {
            var models = await api.ReadModelsAsync(modelKey, protocol, () => Check(context, token), token).ConfigureAwait(false);
            if (fixedModels.Any(model => !models.Contains(model, StringComparer.Ordinal)))
                throw new AccountException(AccountErrorCode.WorkspaceFixedModelUnavailable);
        }
        Check(context, token);
    }

    public string? ReadPreferredWorkspace(CancellationToken token = default)
    {
        lock (gate)
        {
            var context = Begin(token);
            var path = WorkspacePreferencePath(context.Session.Snapshot.Id);
            var id = Storage(() => AccountFiles.Read<WorkspacePreference>(path, 2048))?.TenantId;
            return WorkspaceWire.Uuid(id) ? id : null;
        }
    }

    public void SetPreferredWorkspace(string? tenantId, CancellationToken token = default)
    {
        if (tenantId is not null && !WorkspaceWire.Uuid(tenantId)) throw WorkspaceWire.Invalid();
        lock (gate)
        {
            var context = Begin(token);
            Storage(() => AccountFiles.Write(WorkspacePreferencePath(context.Session.Snapshot.Id), new WorkspacePreference(tenantId)));
        }
    }

    private string WorkspacePreferencePath(long owner) =>
        Path.Combine(workspacePreferences, owner.ToString(CultureInfo.InvariantCulture) + ".json");

    private sealed record WorkspacePreference(string? TenantId);
}
