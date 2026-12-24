using BeeBridge.Platform;

namespace BeeBridge.App;

internal sealed partial class WindowsDesktop
{
    // Called with exclusive ownership of the channel's application instance, before UI activation.
    internal static bool PrepareUninstall(bool silent, Func<string, bool> confirm)
    {
        using var desktop = new WindowsDesktop();
        var scopes = desktop.routes.ActiveScopes();
        if (silent && scopes.Count != 0) return false;
        var codexScopes = desktop.codex.ActiveScopes().ToHashSet(StringComparer.Ordinal);
        var changes = new List<(string Description, Action Restore)>();
        foreach (string scope in scopes)
        {
            if (codexScopes.Contains(scope))
            {
                var plan = desktop.codex.PreviewRestore(scope);
                changes.Add((Describe(plan), () => desktop.codex.ConfirmRestore(plan)));
            }
            else if (scope == WorkBuddyService.Scope)
            {
                changes.Add(("移除蜂桥为 WorkBuddy 添加的模型。", desktop.workBuddy.PreviewRestore()));
            }
            else if (scope == ClaudeGatewayService.TransactionScope)
            {
                var plan = desktop.claude.PreviewRestore();
                changes.Add((plan.Summary, () => desktop.claude.Restore(plan)));
            }
            else return false;
        }
        var state = desktop.claude.Inspect();
        bool manual = state.OperationId.HasValue && !state.IsAutomatic;
        if (changes.Count > 0 || (manual && !silent))
        {
            string paths = string.Join("\n\n", changes.Select(change => change.Description));
            var message = changes.Count == 0 ? "" : $"卸载前需要恢复以下工具配置：\n{paths}\n\n";
            if (manual) message += "Claude 中手动导入的配置仍由 Claude 管理。如需切回原配置，请先在 Claude 中切换并重启。\n\n";
            if (!confirm(message + "继续卸载蜂桥？")) return false;
        }
        foreach (var change in changes) change.Restore();
        if (desktop.routes.ActiveScopes().Count != 0) return false;
        var configured = PlatformContext(desktop.preferences.Read());
        if (desktop.codex.ReferencesInstalledHelper(configured) || desktop.codex.ReferencesInstalledHelper(new BeeBridge.Platform.CodexContext())) return false;
        desktop.account.Disconnect();
        desktop.vault.CleanupForUninstall(Array.Empty<Guid>());
        desktop.vault.Delete("preferences/codex-context");
        desktop.vault.Delete("claude/desktop-gateway-state-v1");
        LoginStartup.Set(InstalledBuild.StartupName, Environment.ProcessPath!, false);
        return true;
    }
}
