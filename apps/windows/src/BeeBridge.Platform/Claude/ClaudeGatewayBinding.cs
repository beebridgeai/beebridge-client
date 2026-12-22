using System.Text.Json;
using System.Text.Json.Nodes;

namespace BeeBridge.Platform;

public sealed class ClaudeGatewayBindingPlan
{
    internal ClaudeGatewayBindingPlan(ClaudeGatewayPlan plan, Guid credential, IReadOnlyList<string> fixedModels)
    {
        Plan = plan;
        Credential = credential;
        FixedModels = fixedModels;
    }

    internal ClaudeGatewayPlan Plan { get; }
    internal Guid Credential { get; }
    public IReadOnlyList<string> FixedModels { get; }

    public string Summary => Plan.Restoring
        ? $"将在当前 BeeBridge 配置原位更换 Key，沿用模型设置及恢复记录。\n\n配置位置\n{Plan.Edits[1].Path}\n\n请先从系统托盘完全退出 Claude Desktop。"
        : Plan.Summary;
}

public sealed partial class ClaudeGatewayService
{
    public ClaudeGatewayBindingPlan PreviewBinding(ClaudeDesktopInstallation installation)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            RequireSupport(installation);
            EnsureClaudeExited();
            if (!HasAutomaticRoute()) return new(PreviewApply(installation), Guid.Empty, []);
            var current = BuildRestore(installation, requireSettled: true);
            if (!current.ActiveSelection || ReadProgress() is not { Automatic: true } progress || progress.Id != current.Id)
                throw new InvalidOperationException(Conflict);
            var profile = ParseManagedProfile(current.Edits[1].Expected, RequireHelperPath());
            return new(current, ReadCredentialId(profile), ReadFixedModels(profile));
        }
    }

    public ClaudeGatewayState ApplyBinding(ClaudeGatewayBindingPlan preview, ClaudeDesktopInstallation installation,
        string selectedKey, ToolWorkspaceBinding workspace)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            RequireSupport(installation);
            EnsureClaudeExited();
            if (preview.Plan.Installation != installation) throw new InvalidOperationException(Conflict);
            if (!preview.Plan.Restoring) return Apply(preview.Plan, installation, selectedKey, workspace);

            var current = PreviewBinding(installation);
            if (current.Credential != preview.Credential || current.Plan.Id != preview.Plan.Id || !current.Plan.Restoring ||
                !current.Plan.Edits.Zip(preview.Plan.Edits).All(pair =>
                    SamePath(pair.First.Path, pair.Second.Path) &&
                    RouteTransaction.Equal(pair.First.Expected, pair.Second.Expected) &&
                    RouteTransaction.Equal(pair.First.Desired, pair.Second.Desired)))
                throw new InvalidOperationException(Conflict);

            var progress = RequireProgress(current.Plan.Id);
            var edit = current.Plan.Edits[1];
            var profile = ParseManagedProfile(edit.Expected, RequireHelperPath());
            var id = Guid.NewGuid();
            foreach (var model in current.FixedModels)
                ClaudeGatewayFiles.ValidateModel(model, selectedKey);
            if (selectedKey.Length is < 8 or > 2560 || selectedKey.Any(character => character is < '!' or > '~'))
                throw new InvalidOperationException("请选择有效的蜂桥 API Key。");
            profile["inferenceCredentialHelperArgs"] = new JsonArray("credential", "--id", id.ToString("D"));
            var desired = JsonSerializer.SerializeToUtf8Bytes(profile, new JsonSerializerOptions { WriteIndented = true });
            try
            {
                RouteBindings.Write(secrets, TransactionScope, id, selectedKey, workspace, current.Credential);
                var pending = progress with
                {
                    Stage = ClaudeGatewayStage.RestartRequired, Since = DateTimeOffset.UtcNow,
                    CredentialId = id, Installation = installation
                };
                SaveProgress(pending);
                EnsureLocalChangesAllowed();
                EnsureClaudeExited();
                routeJournal().Apply(TransactionScope, [edit with { Desired = desired }]);
                var verified = BuildRestore(installation, requireSettled: true);
                if (!verified.ActiveSelection || ReadCredentialId(ParseManagedProfile(verified.Edits[1].Expected, RequireHelperPath())) != id)
                    throw new InvalidOperationException(Conflict);
                return State(pending, canRestore: true);
            }
            catch
            {
                // The old and new credentials must survive a partially published profile.
                try
                {
                    var live = BuildRestore(installation, requireSettled: true);
                    if (RouteTransaction.Equal(live.Edits[1].Expected, edit.Expected))
                    {
                        RouteBindings.Delete(secrets, id);
                        SaveProgress(progress);
                    }
                }
                catch (Exception error) when (IsInspectionFailure(error)) { }
                throw;
            }
        }
    }

    public ToolBindingStatus? InspectBinding()
    {
        lock (Gate)
        {
            try
            {
                if (!HasAutomaticRoute() || policy() != ClaudePolicySource.None) return null;
                var plan = BuildRestore(null, requireSettled: true);
                if (!plan.ActiveSelection) return null;
                var id = ReadCredentialId(ParseManagedProfile(plan.Edits[1].Expected, RequireHelperPath()));
                return RouteBindings.Inspect(secrets, TransactionScope, id);
            }
            catch (Exception error) when (IsInspectionFailure(error)) { return null; }
        }
    }

    internal static IReadOnlyList<string> ReadFixedModels(JsonObject profile)
    {
        if (!profile.TryGetPropertyValue("inferenceModels", out var node)) return [];
        if (node is not JsonArray models) throw new InvalidOperationException(Conflict);
        var names = new List<string>();
        foreach (var model in models)
        {
            if (model is not JsonObject item || item["name"] is not JsonValue name ||
                !name.TryGetValue<string>(out var id) || string.IsNullOrWhiteSpace(id)) throw new InvalidOperationException(Conflict);
            ClaudeGatewayFiles.ValidateModel(id);
            names.Add(id);
        }
        return names.AsReadOnly();
    }

    private static Guid ReadCredentialId(JsonObject profile)
    {
        if (profile["inferenceCredentialHelperArgs"] is not JsonArray { Count: 3 } args ||
            args[0]?.GetValue<string>() != "credential" || args[1]?.GetValue<string>() != "--id" ||
            !Guid.TryParseExact(args[2]?.GetValue<string>(), "D", out var id) || id == Guid.Empty ||
            args[2]?.GetValue<string>() != id.ToString("D")) throw new InvalidOperationException(Conflict);
        return id;
    }

    private static JsonObject ParseManagedProfile(byte[]? bytes, string helper)
    {
        if (bytes is null || JsonNode.Parse(bytes) is not JsonObject profile ||
            profile["inferenceProvider"]?.GetValue<string>() != "gateway" ||
            profile["inferenceCredentialKind"]?.GetValue<string>() != "helper-script" ||
            profile["inferenceGatewayBaseUrl"]?.GetValue<string>() != GatewayBaseUrl ||
            profile["inferenceGatewayAuthScheme"]?.GetValue<string>() != "x-api-key" ||
            !SamePath(profile["inferenceCredentialHelper"]?.GetValue<string>(), helper))
            throw new InvalidOperationException(Conflict);
        return profile;
    }
}
