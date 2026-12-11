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

    public bool ClaudeNeedsGuide
    {
        get
        {
            var state = claude.Inspect(detectedClaude);
            return !state.CanApplyAutomatically && !state.CanRestoreAutomatically;
        }
    }

    public ClaudeGuide GetClaudeGuide(bool restore)
    {
        var current = claude.Inspect(detectedClaude);
        var uri = new Uri(ClaudeGatewayService.InstructionsUrl);
        if (current.Stage is ClaudeGatewayStage.Managed or ClaudeGatewayStage.Unavailable)
            return new(current.Detail, uri);
        var instructions = restore ? ClaudeGatewayService.RestoreInstructions : ClaudeGatewayService.ImportInstructions;
        if (current.OperationId is not Guid id) return new(instructions, uri);
        string detail = current.Detail + "\n\n" + instructions;
        if (restore && !current.IsAutomatic)
            return current.Stage == ClaudeGatewayStage.ManualRestore
                ? new(detail, uri, "我已切回原配置并重启", () => claude.MarkRestored(id))
                : new(detail, uri, "开始切回原配置", () => claude.BeginManualRestore(id));
        return current.Stage switch
        {
            ClaudeGatewayStage.ManualImport => new(detail, uri, "我已在 Claude 中应用", () => claude.MarkApplied(id)),
            ClaudeGatewayStage.RestartRequired or ClaudeGatewayStage.RestoreRestartRequired =>
                new(detail, uri, "我已重启 Claude", () => claude.MarkRelaunched(id)),
            _ => new(detail, uri)
        };
    }

    public async Task ExportClaudeProfileAsync(string destination, long keyId, string? model, CancellationToken token)
    {
        long generation = Interlocked.Read(ref accountGeneration);
        await account.GetModelsAsync(keyId, BeeBridge.Core.ModelProtocol.Messages, token);
        var selectedKey = await account.RevealKeyAsync(keyId, token);
        var installation = await DetectClaudeAsync();
        EnsureSession(generation, token);
        claude.SaveImport(destination, model, selectedKey, installation);
    }

    private async Task<ChangePreview> PreviewClaudeAsync(ChangeRequest request, CancellationToken token)
    {
        long generation = Interlocked.Read(ref accountGeneration);
        var installation = await DetectClaudeAsync() ?? throw new InvalidOperationException("尚未安装 Claude Desktop。");
        await account.GetModelsAsync(request.KeyId, BeeBridge.Core.ModelProtocol.Messages, token);
        var plan = claude.PreviewApply(installation, request.Model);
        EnsureSession(generation, token);
        return new(plan.Summary, async ct =>
        {
            EnsureSession(generation, ct);
            var current = await DetectClaudeAsync() ?? throw new InvalidOperationException("未找到预览时的 Claude 安装。");
            string key = await account.RevealKeyAsync(request.KeyId, ct);
            EnsureSession(generation, ct);
            claude.Apply(plan, current, key);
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
