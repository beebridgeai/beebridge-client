using System.Runtime.InteropServices;

namespace BeeBridge.Platform;

public sealed record ClaudeDesktopInstallation(Version? Version, string Channel, Architecture? Architecture = null);

public enum ClaudeGatewayStage
{
    Idle,
    Managed,
    Unavailable,
    ManualImport,
    RestartRequired,
    AwaitingVerification,
    Verified,
    ManualRestore,
    RestoreRestartRequired
}

public sealed record ClaudeGatewayState(
    ClaudeGatewayStage Stage,
    Guid? OperationId,
    string? ImportPath,
    bool CanApplyAutomatically,
    bool CanRestoreAutomatically,
    string Detail)
{
    public bool IsAutomatic { get; init; }
}

public sealed class ClaudeGatewayPlan
{
    internal ClaudeGatewayPlan(ClaudeDesktopInstallation? installation, Guid id, string? model,
        IReadOnlyList<RouteFileEdit> edits, bool restoring, string? originalProfilePath, bool activeSelection = false)
    {
        Installation = installation;
        Id = id;
        Model = model;
        Edits = edits;
        Restoring = restoring;
        OriginalProfilePath = originalProfilePath;
        ActiveSelection = activeSelection;
    }

    public string Summary => Restoring
        ? "恢复接入前的 Claude 配置选择，并移除蜂桥创建的配置。请先完全退出 Claude Desktop。"
        : $"新建并选择 Claude 的 BeeBridge 配置。模型为{Model ?? "自动发现"}。请先完全退出 Claude Desktop。";

    internal ClaudeDesktopInstallation? Installation { get; }
    internal Guid Id { get; }
    internal string? Model { get; }
    internal IReadOnlyList<RouteFileEdit> Edits { get; }
    internal bool Restoring { get; }
    internal string? OriginalProfilePath { get; }
    internal bool ActiveSelection { get; }
}

/// <summary>A correlated, successful Messages request observed by a trusted gateway evidence source.</summary>
internal sealed record ClaudeGatewayRequestEvidence(Guid OperationId, ClaudeDesktopInstallation Installation,
    DateTimeOffset RespondedAt, string RequestId);
