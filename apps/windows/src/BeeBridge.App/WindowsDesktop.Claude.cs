using BeeBridge.Platform;

namespace BeeBridge.App;

internal sealed partial class WindowsDesktop
{
    private ClaudeGatewayService claude = null!;
    private ClaudeDesktopInstallation? detectedClaude;

    private async Task<ClaudeDesktopInstallation?> DetectClaudeAsync()
    {
        var installed = await applications.DetectAsync(DesktopTool.Claude);
        detectedClaude = installed.Installed ? new ClaudeDesktopInstallation(
            Version.TryParse(installed.Version, out var version) ? version : null, installed.Channel ?? "unknown", installed.Architecture) : null;
        return detectedClaude;
    }

    public bool ClaudeNeedsGuide(bool restore)
    {
        var state = claude.Inspect(detectedClaude);
        return restore ? !state.CanRestoreAutomatically : !state.CanApplyAutomatically && !state.CanRestoreAutomatically;
    }

    public ClaudeGuide GetClaudeGuide(bool restore)
    {
        var current = claude.Inspect(detectedClaude);
        var uri = new Uri(ClaudeGatewayService.InstructionsUrl);
        if (current.Stage is ClaudeGatewayStage.Managed or ClaudeGatewayStage.Unavailable)
            return new(current.Detail, uri);
        if (current.IsAutomatic && current.OperationId is Guid automaticId)
        {
            if (current.Stage == ClaudeGatewayStage.RestoreRestartRequired)
                return new(current.Detail, uri, "已重新打开", () => claude.MarkRelaunched(automaticId));
            const string launch = "打开 Claude，选择 BeeBridge 第三方配置。若看到地区提示，请在左上角菜单的 Developer → Configure Third-Party Inference… 中核对已选配置。";
            return current.Stage == ClaudeGatewayStage.RestartRequired
                ? new(launch, uri, "已重新打开", () => claude.MarkRelaunched(automaticId))
                : new(current.Detail + "\n\n" + launch, uri);
        }
        if (current.Stage == ClaudeGatewayStage.Idle && current.CanApplyAutomatically)
            return new(restore ? "当前没有蜂桥可恢复的 Claude 配置。" : "从系统托盘退出 Claude，点击「接入蜂桥」，确认后再打开 Claude。", uri);
        var instructions = restore || current.Stage == ClaudeGatewayStage.ManualRestore
            ? ClaudeGatewayService.RestoreInstructions : ClaudeGatewayService.ImportInstructions;
        if (current.OperationId is not Guid id) return new(instructions, uri);
        if (restore || current.Stage == ClaudeGatewayStage.ManualRestore)
            return current.Stage == ClaudeGatewayStage.ManualRestore
                ? new(instructions, uri, "已切回并重启", () => claude.MarkRestored(id))
                : new(instructions, uri, "开始切回原配置", () => claude.BeginManualRestore(id));
        string detail = current.Stage == ClaudeGatewayStage.ManualImport
            ? $"待导入文件\n{current.ImportPath}\n\n{instructions}" : current.Detail;
        return current.Stage switch
        {
            ClaudeGatewayStage.ManualImport => new(detail, uri, "已应用配置", () => claude.MarkApplied(id)),
            ClaudeGatewayStage.RestartRequired or ClaudeGatewayStage.RestoreRestartRequired =>
                new(detail, uri, "我已重启 Claude", () => claude.MarkRelaunched(id)),
            _ => new(detail, uri)
        };
    }

    public async Task ExportClaudeProfileAsync(string destination, long keyId, string? model, CancellationToken token)
    {
        long generation = Interlocked.Read(ref accountGeneration);
        var selection = await account.SelectModelKeyAsync(keyId, BeeBridge.Core.ModelProtocol.Messages, token);
        var installation = await DetectClaudeAsync();
        EnsureSession(generation, token);
        claude.SaveImport(destination, model, selection.TakeKey(token), installation);
    }

    private async Task<ChangePreview> PreviewClaudeAsync(ChangeRequest request, CancellationToken token)
    {
        long generation = Interlocked.Read(ref accountGeneration);
        var installation = await DetectClaudeAsync() ?? throw new InvalidOperationException("尚未安装 Claude Desktop。");
        var selection = await account.SelectModelKeyAsync(request.KeyId, BeeBridge.Core.ModelProtocol.Messages, token);
        var binding = PersonalBinding(request);
        var rebind = claude.Inspect(installation).CanRestoreAutomatically;
        var plan = rebind ? claude.PreviewBinding(installation) : null;
        var first = plan is null ? claude.PreviewApply(installation, request.Model) : null;
        EnsureSession(generation, token);
        return new(plan?.Summary ?? first!.Summary, async ct =>
        {
            EnsureSession(generation, ct);
            var current = await DetectClaudeAsync() ?? throw new InvalidOperationException("未找到预览时的 Claude 安装。");
            EnsureSession(generation, ct);
            var key = selection.TakeKey(ct);
            if (plan is not null) claude.ApplyBinding(plan, current, key, binding);
            else claude.Apply(first!, current, key, binding);
        });
    }

    private async Task<ChangePreview> PreviewClaudeRestoreAsync(CancellationToken token)
    {
        var installation = await DetectClaudeAsync();
        var plan = claude.PreviewRestore(installation);
        token.ThrowIfCancellationRequested();
        return new(plan.Summary, async ct =>
        {
            var current = await DetectClaudeAsync();
            ct.ThrowIfCancellationRequested();
            claude.Restore(plan, current);
        });
    }
}
