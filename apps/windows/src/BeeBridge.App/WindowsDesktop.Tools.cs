using BeeBridge.Core;
using BeeBridge.Platform;

namespace BeeBridge.App;

internal sealed partial class WindowsDesktop
{
    private CodexRouteManager codex = null!;
    private readonly CodexCli codexCli = new();

    public void OpenCodexTerminal(CodexContext context) => codexCli.OpenTerminal(PlatformContext(context));

    private void InitializeTools()
    {
        var other = InstalledBuild.Channel == "preview" ? "release" : "preview";
        var otherRoutes = new RouteTransaction(Path.Combine(InstalledBuild.RootFor(other), "Routes"));
        codex = new CodexRouteManager(routes, vault, InstalledBuild.VerifiedHelper, otherChannelTransactions: otherRoutes);
        claude = new ClaudeGatewayService(routes, vault, InstalledBuild.VerifiedHelper);
    }

    private static BeeBridge.Platform.CodexContext PlatformContext(CodexContext context) =>
        new(context.ConfigDirectory, context.ProjectDirectory, context.Profile);

    private async Task<ToolCard> ReadCardAsync(DesktopTool tool)
    {
        var installation = await applications.DetectAsync(tool);
        try
        {
            if (tool == DesktopTool.Codex)
            {
                var status = codex.Inspect(PlatformContext(preferences.Read()));
                string? tip = installation.Label == "ChatGPT" ? "可从 ChatGPT 应用内选择 Codex。" : null;
                return new(installation.Installed, status.Label, status.Notice ?? tip);
            }
            detectedClaude = installation.Installed ? new ClaudeDesktopInstallation(
                Version.TryParse(installation.Version, out var version) ? version : null, installation.Channel ?? "unknown", installation.Architecture) : null;
            var gateway = claude.Inspect(detectedClaude);
            string label = gateway.Stage switch
            {
                ClaudeGatewayStage.Verified => "蜂桥",
                ClaudeGatewayStage.Managed => "组织管理",
                ClaudeGatewayStage.RestartRequired or ClaudeGatewayStage.RestoreRestartRequired => "等待重启",
                ClaudeGatewayStage.AwaitingVerification => "等待验证",
                ClaudeGatewayStage.ManualImport or ClaudeGatewayStage.ManualRestore => "等待用户操作",
                _ => "查看 Claude 当前配置"
            };
            return new(installation.Installed, label, gateway.Detail);
        }
        catch (Exception e) when (e is IOException or InvalidOperationException or UnauthorizedAccessException or System.Text.Json.JsonException)
        {
            return new(installation.Installed, "配置未确认", "无法读取本机配置或恢复记录，请在管理配置中核对。");
        }
    }

    public async Task<ChangePreview> PreviewAsync(ChangeRequest request, CancellationToken token)
    {
        if (request.Tool == DesktopTool.Claude) return await PreviewClaudeAsync(request, token);
        long generation = Interlocked.Read(ref accountGeneration);
        var context = PlatformContext(request.Context);
        var models = await account.GetModelsAsync(request.KeyId, ModelProtocol.Responses, token);
        if (request.Model != null && !models.Contains(request.Model, StringComparer.Ordinal))
            throw new InvalidOperationException("所选模型当前未确认支持 Responses，请刷新模型目录。");
        EnsureSession(generation, token);
        var plan = codex.PreviewConnect(context, request.Model);
        return new(Describe(plan), async ct =>
        {
            EnsureSession(generation, ct);
            var key = await account.RevealKeyAsync(request.KeyId, ct);
            EnsureSession(generation, ct);
            codex.ConfirmConnect(plan, key);
        });
    }

    public Task<ChangePreview> PreviewRestoreAsync(DesktopTool tool, CancellationToken token)
    {
        if (tool == DesktopTool.Claude) return PreviewClaudeRestoreAsync(token);
        token.ThrowIfCancellationRequested();
        var plan = codex.PreviewRestore(PlatformContext(preferences.Read()));
        return Task.FromResult(new ChangePreview(Describe(plan), ct =>
        {
            ct.ThrowIfCancellationRequested();
            codex.ConfirmRestore(plan);
            return Task.CompletedTask;
        }));
    }

    private static string Describe(CodexRoutePreview plan) => plan.Target + "\n\n" +
        string.Join("\n", plan.Changes.Select(change => $"{change.Field}  {change.Before ?? "（未设置）"} → {change.After ?? "（移除）"}"));
}
