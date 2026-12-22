using BeeBridge.Core;
using BeeBridge.Platform;

namespace BeeBridge.App;

internal sealed partial class WindowsDesktop
{
    private WorkBuddyService workBuddy = null!;
    private CodexRouteManager codex = null!;
    private readonly CodexCli codexCli = new();

    public void OpenCodexTerminal(CodexContext context) => codexCli.OpenTerminal(PlatformContext(context));

    private void InitializeTools()
    {
        var other = InstalledBuild.Channel == "preview" ? "release" : "preview";
        var otherRoutes = new RouteTransaction(Path.Combine(InstalledBuild.RootFor(other), "Routes"));
        workBuddy = new WorkBuddyService(routes, otherRoutes);
        codex = new CodexRouteManager(routes, vault, InstalledBuild.VerifiedHelper, otherChannelTransactions: otherRoutes);
        claude = new ClaudeGatewayService(routes, vault, InstalledBuild.VerifiedHelper, preview: InstalledBuild.Channel == "preview");
    }

    private static BeeBridge.Platform.CodexContext PlatformContext(CodexContext context) =>
        new(context.ConfigDirectory, context.ProjectDirectory, context.Profile);

    public async Task<ToolCard> ReadCardAsync(DesktopTool tool)
    {
        var installation = await applications.DetectAsync(tool);
        try
        {
            if (tool == DesktopTool.WorkBuddy)
            {
                bool available = WorkBuddyService.SupportsDirectEdit(installation);
                var config = installation.Installed ? workBuddy.Inspect() : null;
                int count = config?.Managed.Count ?? 0;
                string modelStatus = count > 0 ? $"已配置 {count} 个蜂桥模型" : "官方默认";
                return new(installation.Installed, modelStatus, null, count > 0, available, config);
            }
            if (tool == DesktopTool.Codex)
            {
                var status = codex.Inspect(PlatformContext(preferences.Read()));
                return new(installation.Installed, status.Label, status.Notice, status.ManagedConfig is not null);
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
                _ => "待核对"
            };
            return new(installation.Installed, label, gateway.Detail, gateway.Stage == ClaudeGatewayStage.Verified);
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
        if (request.Tool == DesktopTool.WorkBuddy)
        {
            var key = await account.SelectModelKeyAsync(request.KeyId, ModelProtocol.ChatCompletions, token);
            if (request.WorkBuddyModels is not { Count: > 0 } choices ||
                choices.Any(choice => !key.Models.Contains(choice.Id, StringComparer.Ordinal)))
                throw new InvalidOperationException("所选对话模型已不可用，请重新选择。");
            var installation = await applications.DetectAsync(DesktopTool.WorkBuddy);
            if (!WorkBuddyService.SupportsDirectEdit(installation))
                throw new InvalidOperationException("请在 WorkBuddy 中手动配置自定义模型。");
            EnsureSession(generation, token);
            var save = workBuddy.Preview(choices, out var removed);
            var listing = string.Join("\n", choices.Select(choice => choice.Id + (choice.Tools ? "  · 工具调用" : "")));
            string removal = removed.Length > 0 ? $"将移除 {removed.Length} 个未选中的蜂桥模型\n{string.Join("、", removed)}\n\n" : "";
            return new($"接口  {WorkBuddyService.Endpoint}\n\n{removal}将写入 {choices.Count} 个模型\n{listing}\n\n" +
                "仅限个人版。所有选中模型共用所选 Key。Key 将明文保存在 %USERPROFILE%\\.workbuddy\\models.json。使用时按蜂桥用量计费。",
                async ct =>
                {
                    if (await applications.DetectAsync(DesktopTool.WorkBuddy) != installation ||
                        !WorkBuddyService.SupportsDirectEdit(installation)) throw new InvalidOperationException("应用已变化，请重新检测。");
                    EnsureSession(generation, ct);
                    save(key.TakeKey(ct));
                });
        }
        var context = PlatformContext(request.Context);
        var selection = await account.SelectModelKeyAsync(request.KeyId, ModelProtocol.Responses, token);
        if (request.Model != null && !selection.Models.Contains(request.Model, StringComparer.Ordinal))
            throw new InvalidOperationException("所选模型当前未确认支持 Responses，请刷新模型目录。");
        EnsureSession(generation, token);
        var plan = codex.PreviewConnect(context, request.Model);
        return new(Describe(plan), ct =>
        {
            EnsureSession(generation, ct);
            codex.ConfirmConnect(plan, selection.TakeKey(ct));
            return Task.CompletedTask;
        });
    }

    public Task<ChangePreview> PreviewRestoreAsync(DesktopTool tool, CancellationToken token)
    {
        if (tool == DesktopTool.Claude) return PreviewClaudeRestoreAsync(token);
        token.ThrowIfCancellationRequested();
        if (tool == DesktopTool.WorkBuddy)
        {
            var restore = workBuddy.PreviewRestore();
            return Task.FromResult(new ChangePreview("将移除蜂桥在 WorkBuddy 中添加的全部模型，保留手动配置。请检查引用此模型的对话和定时任务。", ct =>
            {
                ct.ThrowIfCancellationRequested();
                restore();
                return Task.CompletedTask;
            }));
        }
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
