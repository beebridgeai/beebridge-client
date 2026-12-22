using BeeBridge.Core;
using BeeBridge.Platform;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.Storage.Pickers;

namespace BeeBridge.App;

public sealed partial class MainWindow
{
    private readonly HashSet<(string TenantId, string KeyId)> unavailableWorkKeys = [];
    private Action? dismissWorkKeyDisplay;

    private string SetupLabel(DesktopTool tool)
    {
        var card = ToolCardFor(tool);
        if (tool == DesktopTool.WorkBuddy)
        {
            if (visibleWorkspace is not null) return "配置个人 API Key 和模型…";
            return card?.UsingBeeBridge == true ? "更换 API Key 或模型…" : "接入蜂桥…";
        }
        return visibleWorkspace is not null ? "改用工作 Key…" :
            card?.Binding?.Current.TenantId is not null ? "改用个人 Key…" : "接入蜂桥…";
    }

    private ToolWorkspaceBinding? EffectiveBinding(ToolCard card) =>
        card.NeedsRestart ? card.Binding?.Previous : card.Binding?.Current;

    private string? ToolScopeLabel(ToolCard card)
    {
        if (card.WorkBuddy is not null) return null;
        if (card.ManualWorkspace is not null) return "手动配置 · 待核验";
        var active = EffectiveBinding(card);
        if (active?.AccountId == workspaceOwner && active is not null)
            return active.TenantId is null ? "个人空间" : MatchingWorkspace(active)?.Name ?? "工作空间";
        if (card.UsingBeeBridge || card.Binding is not null) return "归属待核验";
        return null;
    }

    private WorkspaceMembership? MatchingWorkspace(ToolWorkspaceBinding binding) => workspaceDirectory?.Items.FirstOrDefault(item =>
        item.TenantId == binding.TenantId && item.MemberId == binding.MemberId && item.WorkUserId == binding.WorkUserId);

    private string? ToolScopeWarning(ToolCard card)
    {
        if (card.ManualWorkspace is { } manual && manual.AccountId == workspaceOwner)
            return $"{manual.TenantName} · 已准备导入，等待核验实际配置。";
        var binding = EffectiveBinding(card);
        string? pending = null;
        if (card.NeedsRestart && card.Binding?.Current is { } next && next.AccountId == workspaceOwner)
            pending = $"待生效 · {next.TenantName ?? "个人空间"}（{next.Label}）。重新打开工具后加载。";
        if (binding is null || binding.AccountId != workspaceOwner) return pending;
        if (binding is { TenantId: { } tenant, KeyId: { } id } && workspaceDirectory is not null &&
            (MatchingWorkspace(binding) is null || unavailableWorkKeys.Contains((tenant, id))))
            return $"原工作 Key 已不可用，请核对配置。{pending}";
        if (binding.TenantId != visibleWorkspace?.TenantId)
        {
            string label = binding.TenantId is null ? "个人钱包" : $"{MatchingWorkspace(binding)?.Name ?? "企业"}的工作钱包";
            return $"此工具仍使用{label}。{pending}";
        }
        return pending;
    }

    private async Task RefreshBoundKeyStatusAsync(CancellationToken token)
    {
        if (workspaceDirectory is not { WorkKeysEnabled: true } directory || home is not { } view) return;
        var groups = new[] { EffectiveBinding(view.Codex), EffectiveBinding(view.Claude),
            view.Codex.Binding?.Current, view.Claude.Binding?.Current }
            .OfType<ToolWorkspaceBinding>().Where(binding => binding.AccountId == workspaceOwner && binding.TenantId is not null)
            .Distinct().GroupBy(binding => binding.TenantId!);
        foreach (var team in groups)
        {
            if (directory.Items.FirstOrDefault(item => item.TenantId == team.Key) is not { } space) continue;
            try
            {
                var keys = await desktop.ListWorkKeysAsync(space, token);
                token.ThrowIfCancellationRequested();
                var available = keys.Items.Select(key => key.Uuid).ToHashSet(StringComparer.Ordinal);
                foreach (var binding in team)
                {
                    if (binding.KeyId is not { } id) continue;
                    if (available.Contains(id)) unavailableWorkKeys.Remove((team.Key, id));
                    else unavailableWorkKeys.Add((team.Key, id));
                }
            }
            catch (Exception failure) when (failure is WorkspaceException or AccountException { RequiresReconnect: false })
            {
                token.ThrowIfCancellationRequested();
            }
        }
        if (ReferenceEquals(home, view)) RenderTools(view);
    }

    private Task SetupWorkAsync(DesktopTool tool, WorkspaceMembership workspace) => RunOperationAsync(async token =>
    {
        workspaceSwitch?.Cancel();
        CancelRefresh();
        EnsureSelectedWorkSpace(workspace, token);
        Feedback.IsOpen = false;
        if (tool == DesktopTool.Claude && ToolCardFor(tool)?.Installed != true)
        {
            Notify("请先安装 Claude Desktop，再配置工作 Key。", InfoBarSeverity.Informational);
            return;
        }
        if (ToolCardFor(tool)?.NeedsRestart == true)
        {
            Notify("请先重新打开工具，让上一次配置生效。", InfoBarSeverity.Warning);
            return;
        }
        if (workspaceDirectory?.WorkKeysEnabled != true)
        {
            Notify("企业取密暂未开放。现有工具继续使用当前配置。", InfoBarSeverity.Warning);
            return;
        }
        try
        {
            SetProgress("正在核对工具配置…");
            WorkBindingPreview? preview = null;
            if (tool == DesktopTool.Claude && desktop.ClaudeNeedsGuide(restore: false))
                await desktop.PreflightWorkImportAsync(token);
            else preview = await desktop.PreviewWorkBindingAsync(workspace, tool, token);
            EnsureSelectedWorkSpace(workspace, token);
            SetProgress("正在读取可用的工作 Key…");
            var keys = await desktop.ListWorkKeysAsync(workspace, token);
            EnsureSelectedWorkSpace(workspace, token);
            SetProgress(null);
            WorkspaceKey? target = null;
            if (!keys.CanCreateDefault)
            {
                if (keys.Items.Count == 0)
                {
                    await ShowUnavailableWorkKeysAsync(workspace, keys, token);
                    return;
                }
                target = await ChooseWorkKeyAsync(tool, workspace, keys.Items, token);
                if (target is null) return;
            }

            if (preview is null)
            {
                await ExportWorkImportAsync(workspace, target, token);
                return;
            }
            string chosen = target is null ? $"创建「{WorkspaceKeyList.DefaultKeyName}」（auto 分组）" : WorkKeyLabel(target);
            string browserExplanation = target is null
                ? "请在系统浏览器确认创建并授权。本机保存配置后，工具请求才会改用此 Key。"
                : "请在系统浏览器确认本次取密，再回到这里保存配置。";
            if (!await ConfirmAsync($"给 {ToolName(tool)} 使用工作 Key",
                $"{CurrentKeyDescription(tool)}\n\n{workspace.Name} · 工作钱包\n{chosen}\n\n{preview.Description}\n\n{browserExplanation}",
                target is null ? "在浏览器确认创建" : "在浏览器确认", token)) return;

            SetProgress(target is null ? "请在系统浏览器确认创建工作 Key。" : "请在系统浏览器确认取密。");
            using var grant = await desktop.AuthorizeWorkKeyAsync(workspace, target, tool, WorkKeyDelivery.Configure, token);
            bool writing = false;
            try
            {
                EnsureSelectedWorkSpace(workspace, token);
                SetProgress(null);
                string created = grant.CreatedDefault ? "默认工作 Key 已创建。\n\n" : "";
                if (!await ConfirmAsync($"保存 {ToolName(tool)} 工作配置",
                    $"{created}{CurrentKeyDescription(tool)}\n\n保存后使用 {workspace.Name} 的工作钱包\n{WorkKeyLabel(grant.Key)}\n\n{preview.Description}",
                    "保存配置", token))
                {
                    if (grant.CreatedDefault) NotifyDefaultKeyNotSaved();
                    return;
                }
                SetProgress("正在核对工作 Key…");
                var verified = await preview.PrepareAsync(grant, target, token);
                EnsureSelectedWorkSpace(workspace, token);
                writing = true;
                await CommitAsync(verified, "正在写入配置…", "工作 Key 已写入配置。", token);
            }
            catch (OperationCanceledException) when (!writing && grant.CreatedDefault && token.IsCancellationRequested && !stopping)
            {
                NotifyDefaultKeyNotSaved();
                throw;
            }
            if (tool == DesktopTool.Claude) claudeImportKey = null;
            if (ToolCardFor(tool)?.Installed != true) return;

            var restart = CreateDialog("加载新配置", DialogText($"重新打开 {ToolName(tool)} 后加载工作 Key。请先保存正在进行的工作。"), "打开工具");
            restart.CloseButtonText = "稍后重启";
            if (await ShowDialogAsync(restart, token) == ContentDialogResult.Primary)
                await OpenDesktopAsync(tool, token);
        }
        catch (WorkspaceException error) when (error.Code == WorkspaceErrorCode.TargetChanged)
        {
            await RefreshChangedWorkKeysAsync(workspace, error, token);
        }
    });

    private void NotifyDefaultKeyNotSaved() =>
        Notify("默认工作 Key 已创建并保留在企业空间。本机工具配置保持原样。", InfoBarSeverity.Informational);

    private static string WorkKeyLabel(WorkspaceKey key) => $"{key.Name}  {key.MaskedKey}";

    private async Task ShowUnavailableWorkKeysAsync(WorkspaceMembership workspace, WorkspaceKeyList keys, CancellationToken token)
    {
        string reason = keys.DefaultKeyState switch
        {
            "disabled" => "默认工作 Key 已停用。请在企业控制台核对。",
            "expired" => "默认工作 Key 已过期。请在企业控制台核对。",
            "exhausted" => "默认工作 Key 的额度已用完。请在企业控制台核对。",
            "revoked" => "默认工作 Key 已撤销。请在企业控制台核对。",
            "group_unavailable" or "eligible" => "当前无法使用 auto 分组。请在企业控制台核对工作 Key 分组。",
            "pending" => "默认工作 Key 正在同步。请稍后重新读取工作 Key。",
            "available" => "默认工作 Key 已存在。请重新读取工作 Key 后选择。",
            null => "在企业控制台创建或启用工作 Key 后再回来选择。",
            _ => "当前无法创建默认工作 Key。请在企业控制台核对工作账号。"
        };
        if (await ConfirmAsync("没有可用的工作 Key", reason, "打开企业控制台", token)) desktop.OpenWorkspaceKeys(workspace);
    }

    private async Task RefreshChangedWorkKeysAsync(WorkspaceMembership workspace, WorkspaceException changed, CancellationToken token)
    {
        SetProgress("正在重新读取工作 Key…");
        await RefreshWorkspaceDirectoryAsync(token);
        var current = workspaceDirectory?.Items.FirstOrDefault(item => item.TenantId == workspace.TenantId);
        try
        {
            if (current is not null)
            {
                await desktop.ListWorkKeysAsync(current, token);
                token.ThrowIfCancellationRequested();
                Notify("工作 Key 或工作账号已变化。已重新读取，请重新选择。", InfoBarSeverity.Warning);
            }
            else Notify(changed.Message, InfoBarSeverity.Warning);
        }
        catch (WorkspaceException error)
        {
            token.ThrowIfCancellationRequested();
            Notify(error.Message, InfoBarSeverity.Warning);
        }
        finally { SetProgress(null); }
    }

    private async Task<WorkspaceKey?> ChooseWorkKeyAsync(DesktopTool tool, WorkspaceMembership workspace,
        IReadOnlyList<WorkspaceKey> keys, CancellationToken token)
    {
        var picker = new ComboBox
        {
            Header = "工作 API Key", HorizontalAlignment = HorizontalAlignment.Stretch,
            ItemsSource = keys.Select(WorkKeyLabel).ToArray(), PlaceholderText = "选择工作 API Key",
            SelectedIndex = keys.Count == 1 ? 0 : -1
        };
        var details = new StackPanel { Spacing = 10 };
        details.Children.Add(DialogText(CurrentKeyDescription(tool)));
        var balance = visibleWorkspace == workspace ? $" {WorkspaceMoney(visibleSummary?.BalanceUsd)}" : "";
        details.Children.Add(DialogText($"{workspace.Name} · 工作钱包{balance}"));
        details.Children.Add(picker);
        var dialog = CreateDialog($"为 {ToolName(tool)} 选择工作 Key", details, "继续");
        dialog.IsPrimaryButtonEnabled = picker.SelectedIndex >= 0;
        picker.SelectionChanged += (_, _) => dialog.IsPrimaryButtonEnabled = picker.SelectedIndex >= 0;
        var answer = await ShowDialogAsync(dialog, token);
        return answer == ContentDialogResult.Primary && picker.SelectedIndex >= 0 && picker.SelectedIndex < keys.Count ? keys[picker.SelectedIndex] : null;
    }

    private string CurrentKeyDescription(DesktopTool tool)
    {
        var card = ToolCardFor(tool);
        var binding = card is null ? null : EffectiveBinding(card);
        return binding is not null && binding.AccountId == workspaceOwner
            ? $"当前配置 · {binding.TenantName ?? "个人空间"}\n{binding.Label}"
            : $"当前配置 · {card?.Current ?? "归属待核验"}";
    }

    private async Task ExportWorkImportAsync(WorkspaceMembership workspace, WorkspaceKey? key, CancellationToken token)
    {
        string detail = key is null
            ? "先导出并在 Claude 中导入不含凭据的 JSON。点击短时显示时，可在浏览器确认创建「默认工作 Key」（auto 分组）。"
            : $"所选 Key 为 {WorkKeyLabel(key)}。先导出 JSON，再在 Claude 中导入。显示 Key 时需另行在浏览器确认。";
        if (!await ConfirmAsync("导出 Claude 工作配置",
            $"目标是 {workspace.Name} 的工作钱包。\n\n{detail}",
            "选择保存位置", token)) return;
        var picker = new FileSavePicker(AppWindow.Id)
        {
            SuggestedFileName = "BeeBridge-Claude-Workspace.json", DefaultFileExtension = ".json",
            SuggestedStartLocation = PickerLocationId.Downloads, SettingsIdentifier = "ClaudeWorkspaceProfileExport"
        };
        picker.FileTypeChoices.Add("JSON 配置文件", new List<string> { ".json" });
        var file = await picker.PickSaveFileAsync().AsTask(token);
        EnsureSelectedWorkSpace(workspace, token);
        if (file is null) return;
        SetProgress("正在导出 Claude 配置…");
        await desktop.ExportWorkProfileAsync(file.Path, workspace, key, token);
        EnsureSelectedWorkSpace(workspace, token);
        SetProgress(null);
        claudeImportKey = null;
        refreshAfterOperation = true;
        Notify("JSON 已保存，等待在 Claude 中导入并核验。", InfoBarSeverity.Informational);
        await WorkImportGuideAsync(workspace, key, token);
    }

    private async Task<bool> ContinueWorkImportAsync(CancellationToken token)
    {
        if (ToolCardFor(DesktopTool.Claude)?.ManualWorkspace is not { } manual) return false;
        if (manual.AccountId != workspaceOwner || MatchingWorkspace(manual) is not { } workspace ||
            workspaceDirectory?.WorkKeysEnabled != true)
        {
            await ShowClaudeGuideAsync(restore: false, token);
            return true;
        }
        WorkspaceKey? selected = null;
        try
        {
            if (manual.KeyId is { } id)
            {
                SetProgress("正在核对已选的工作 Key…");
                var keys = await desktop.ListWorkKeysAsync(workspace, token);
                SetProgress(null);
                selected = keys.Items.FirstOrDefault(key => key.Uuid == id && key.Version == manual.KeyVersion)
                    ?? throw new WorkspaceException(WorkspaceErrorCode.TargetChanged);
            }
            await WorkImportGuideAsync(workspace, selected, token);
        }
        catch (WorkspaceException error) when (error.Code == WorkspaceErrorCode.TargetChanged)
        {
            await RefreshChangedWorkKeysAsync(workspace, error, token);
        }
        return true;
    }

    private async Task WorkImportGuideAsync(WorkspaceMembership workspace, WorkspaceKey? key, CancellationToken token)
    {
        while (await ShowClaudeGuidePageAsync(restore: false, token, canReveal: true))
        {
            if (workspaceDirectory?.Items.Contains(workspace) != true) throw new WorkspaceException(WorkspaceErrorCode.TargetChanged);
            await desktop.PreflightWorkImportAsync(token);
            var selected = key;
            if (selected is null)
            {
                SetProgress("正在读取可用的工作 Key…");
                var keys = await desktop.ListWorkKeysAsync(workspace, token);
                SetProgress(null);
                if (!keys.CanCreateDefault)
                {
                    if (keys.Items.Count == 0)
                    {
                        await ShowUnavailableWorkKeysAsync(workspace, keys, token);
                        continue;
                    }
                    selected = await ChooseWorkKeyAsync(DesktopTool.Claude, workspace, keys.Items, token);
                    if (selected is null) continue;
                }
            }
            string chosen = selected is null ? $"创建「{WorkspaceKeyList.DefaultKeyName}」（auto 分组）" : WorkKeyLabel(selected);
            if (!await ConfirmAsync("短时显示 Claude 工作 Key",
                $"{workspace.Name} · 工作钱包\n{chosen}\n\n请在系统浏览器确认，返回后最多显示 60 秒。",
                selected is null ? "在浏览器确认创建" : "在浏览器确认", token)) continue;
            SetProgress("请在系统浏览器确认显示工作 Key。");
            using var grant = await desktop.AuthorizeWorkKeyAsync(workspace, selected, DesktopTool.Claude, WorkKeyDelivery.ManualDisplay, token);
            await desktop.PreflightWorkImportAsync(token);
            if (workspaceDirectory?.Items.Contains(workspace) != true) throw new WorkspaceException(WorkspaceErrorCode.TargetChanged);
            if (key is null)
            {
                desktop.RecordWorkImportKey(workspace, grant.Key, token);
                key = grant.Key;
                refreshAfterOperation = true;
            }
            SetProgress(null);
            if (!await ShowWorkSecretAsync(grant, workspace, token)) return;
        }
    }

    private Task<bool> ShowWorkSecretAsync(AuthorizedWorkKey grant, WorkspaceMembership workspace, CancellationToken token)
    {
        var owner = workspaceOwner ?? throw new AccountException(AccountErrorCode.NotConnected);
        return ShowWorkSecretDialogAsync(
            () => grant.TakeKey(owner, workspace, grant.Key, WorkKeyTool.Claude, WorkKeyDelivery.ManualDisplay, token),
            grant.DisplayLifetime, token);
    }

    private async Task<bool> ShowWorkSecretDialogAsync(Func<string> reveal, CancellationToken lifetime, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (lifetime.IsCancellationRequested) return false;
        var value = DialogText("");
        AutomationProperties.SetAccessibilityView(value, AccessibilityView.Raw);
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(DialogText("请在 Claude 的 Gateway API key 字段输入。此窗口最多显示 60 秒。"));
        panel.Children.Add(value);
        var dialog = CreateDialog("所选工作 Key", panel);
        bool dismissed = false;
        void Dismiss()
        {
            if (dismissed) return;
            dismissed = true;
            value.Text = "";
            if (ReferenceEquals(activeDialog, dialog)) dialog.Hide();
        }

        var dispatcher = DispatcherQueue;
        using var registration = lifetime.Register(() =>
        {
            if (dispatcher.HasThreadAccess) Dismiss();
            else dispatcher.TryEnqueue(DispatcherQueuePriority.High, Dismiss);
        });
        dialog.Closing += (_, _) => value.Text = "";
        dialog.Opened += (_, _) => { if (lifetime.IsCancellationRequested) Dismiss(); };
        dismissWorkKeyDisplay = Dismiss;
        try
        {
            if (lifetime.IsCancellationRequested) return false;
            value.Text = reveal();
            if (lifetime.IsCancellationRequested) return false;
            await ShowDialogAsync(dialog, token);
            return !dismissed && !lifetime.IsCancellationRequested;
        }
        finally
        {
            dismissWorkKeyDisplay = null;
            value.Text = "";
            dialog.Content = null;
        }
    }

    private void EnsureSelectedWorkSpace(WorkspaceMembership workspace, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (visibleWorkspace != workspace || workspaceDirectory?.Items.Contains(workspace) != true)
            throw new WorkspaceException(WorkspaceErrorCode.TargetChanged);
    }
}
