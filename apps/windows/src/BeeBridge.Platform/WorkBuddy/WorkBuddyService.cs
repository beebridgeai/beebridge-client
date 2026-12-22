using System.Text.Json;

namespace BeeBridge.Platform;

public sealed class WorkBuddyService
{
    public const string Scope = "workbuddy-models-v1";
    public const string Endpoint = WorkBuddyModels.Endpoint;
    private readonly RouteTransaction routes;
    private readonly string path;
    private readonly RouteTransaction? otherChannel;

    public WorkBuddyService(RouteTransaction routes, RouteTransaction otherChannel)
        : this(routes, Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), otherChannel) { }

    internal WorkBuddyService(RouteTransaction routes, string home, RouteTransaction? otherChannel = null)
    {
        this.routes = routes;
        this.otherChannel = otherChannel;
        path = WindowsRouteFiles.Normalize(Path.Combine(home, ".workbuddy", "models.json"));
    }

    public static bool SupportsDirectEdit(DesktopInstallation installation) =>
        installation.Installed && installation.Channel == "win32" &&
        installation.Architecture == System.Runtime.InteropServices.Architecture.X64 &&
        installation.Version is "5.13.2" or "5.13.2.0" &&
        string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("WORKBUDDY_CONFIG_DIR")) &&
        string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("CODEBUDDY_CONFIG_DIR")) &&
        string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("WORKBUDDY_DATA_FOLDER_NAME"));

    private bool Merge(string file, byte[]? baseline, byte[]? applied, byte[]? current, out byte[]? result)
    {
        result = null;
        if (file != path || current == null || applied == null) return false;
        try
        {
            var installed = new WorkBuddyModels(applied);
            result = new WorkBuddyModels(current).RemoveMatching(installed, installed.AddedTo(baseline));
            return true;
        }
        catch (Exception error) when (error is JsonException or RouteConflictException) { return false; }
    }

    private IReadOnlyList<WorkBuddyModel> ReadOwned()
    {
        var edits = routes.PreviewRestore(Scope, Merge, requireSettled: true);
        if (edits.Count == 0) return [];
        if (edits.Count != 1 || edits[0].Path != path) throw new RouteConflictException();
        return new WorkBuddyModels(edits[0].Expected).AddedTo(edits[0].Desired);
    }

    private RouteTransaction.Snapshot? Snapshot() =>
        Directory.Exists(Path.GetDirectoryName(path)) ? routes.InspectTarget(path) : null;

    private static WorkBuddyModels Parse(RouteTransaction.Snapshot? snapshot)
    {
        try { return new WorkBuddyModels(snapshot?.Version.Bytes); }
        catch (JsonException) { throw new RouteConflictException("无法识别模型文件，请按手动配置步骤操作。"); }
    }

    public WorkBuddyConfiguration Inspect()
    {
        var owned = ReadOwned();
        return new(owned, Parse(Snapshot()).Unmanaged(owned));
    }

    public Action<string> Preview(IReadOnlyList<WorkBuddyModel> selection, out string[] removed)
    {
        if (otherChannel?.ActiveScopes().Contains(Scope) == true)
            throw new RouteConflictException("另一发行渠道已配置 WorkBuddy，请先在该版本恢复。");
        var models = selection.ToArray();
        var owned = ReadOwned();
        var folder = Path.GetDirectoryName(path)!;
        var snapshot = Snapshot();
        var document = Parse(snapshot);
        document.Check(owned, models);
        removed = owned.Select(model => model.Id).Except(models.Select(model => model.Id), StringComparer.Ordinal).ToArray();
        return key =>
        {
            if (!ReadOwned().SequenceEqual(owned) || otherChannel?.ActiveScopes().Contains(Scope) == true)
                throw new RouteConflictException();
            if (snapshot == null) routes.CreateConfigDirectory(folder);
            var edit = new RouteFileEdit(path, snapshot?.Version.Bytes, document.Apply(owned, models, key))
            {
                ExpectedSnapshot = snapshot
            };
            routes.Apply(Scope, [edit], Merge);
        };
    }

    public Action PreviewRestore()
    {
        var edits = routes.PreviewRestore(Scope, Merge);
        if (edits.Count != 1 || edits[0].Path != path)
            throw new RouteConflictException("没有可恢复的 WorkBuddy 记录。手动添加的模型请在 WorkBuddy 中删除。");
        return () => routes.Restore(Scope, edits, Merge);
    }
}
