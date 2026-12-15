using System.Text.Json;

namespace BeeBridge.Platform;

public sealed partial class ClaudeGatewayService
{
    private sealed record Progress(Guid Id, ClaudeGatewayStage Stage, bool Automatic, string? ImportPath, DateTimeOffset Since)
    {
        public ClaudeDesktopInstallation? Installation { get; init; }

        public static Progress AutomaticApply(Guid id) => new(id, ClaudeGatewayStage.RestartRequired, true, null, DateTimeOffset.UtcNow);
    }

    private Progress? ReadProgress()
    {
        string? saved = secrets.Read(ProgressName);
        if (saved is null) return null;
        var progress = JsonSerializer.Deserialize<Progress>(saved);
        if (progress is null || progress.Id == Guid.Empty || progress.Since == default ||
            (progress.Automatic && (progress.ImportPath is not null || progress.Stage is not (ClaudeGatewayStage.RestartRequired or
                ClaudeGatewayStage.RestoreRestartRequired or ClaudeGatewayStage.AwaitingVerification or ClaudeGatewayStage.Verified))) ||
            (!progress.Automatic && (progress.ImportPath is null || progress.Stage is not (ClaudeGatewayStage.ManualImport or
                ClaudeGatewayStage.RestartRequired or ClaudeGatewayStage.AwaitingVerification or ClaudeGatewayStage.Verified or ClaudeGatewayStage.ManualRestore))))
            throw new InvalidOperationException("无法读取 Claude 配置的本机进度记录。");
        return progress;
    }

    private Progress RequireProgress(Guid operationId) => ReadProgress() is { } current && current.Id == operationId
        ? current : throw new InvalidOperationException(Conflict);

    private ClaudeGatewayState SaveProgress(Progress? progress)
    {
        if (progress is null) secrets.Delete(ProgressName);
        else secrets.Write(ProgressName, JsonSerializer.Serialize(progress));
        return State(progress);
    }

    // Every caller holds the service lock and has checked the route journal before deleting the binding.
    private void CleanInactiveBinding()
    {
        if (ReadProgress() is { Automatic: true } current) secrets.Delete(Binding(current.Id));
    }

    private ClaudeGatewayState Advance(Guid id, ClaudeGatewayStage from, ClaudeGatewayStage to)
    {
        lock (Gate)
        {
            EnsureLocalChangesAllowed();
            return Advance(RequireProgress(id), from, to);
        }
    }

    private ClaudeGatewayState Advance(Progress progress, ClaudeGatewayStage from, ClaudeGatewayStage to, bool canRestore = false)
    {
        if (progress.Stage == to) return State(progress, canRestore: canRestore);
        if (progress.Stage != from) throw new InvalidOperationException(Conflict);
        progress = progress with { Stage = to, Since = DateTimeOffset.UtcNow };
        SaveProgress(progress);
        return State(progress, canRestore: canRestore);
    }

    private static ClaudeGatewayState State(Progress? progress, bool canApply = false, bool canRestore = false)
    {
        var stage = progress?.Stage ?? ClaudeGatewayStage.Idle;
        string detail = stage switch
        {
            ClaudeGatewayStage.ManualImport when canApply => "可从托盘退出 Claude 后重新点「接入蜂桥」，直接写入配置。",
            ClaudeGatewayStage.ManualImport => "等待在 Claude 中导入 JSON、填写 Key 并应用配置。",
            ClaudeGatewayStage.RestartRequired => "等待重启 Claude Desktop。",
            ClaudeGatewayStage.RestoreRestartRequired => "原配置已还原。请重新打开 Claude Desktop。",
            ClaudeGatewayStage.AwaitingVerification => "已确认重启，等待 Claude 的实际请求验证。",
            ClaudeGatewayStage.Verified => "蜂桥已核实本次操作后的 Claude Messages 请求成功。",
            ClaudeGatewayStage.ManualRestore => "等待在 Claude 中切回原配置并重新启动。",
            _ => canApply ? "从托盘退出 Claude 后，可直接接入蜂桥。" : "可使用 Claude 官方导入向导。"
        };
        return new(stage, progress?.Id, progress?.ImportPath, canApply, canRestore, detail) { IsAutomatic = progress?.Automatic == true };
    }
}
