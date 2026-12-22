using System.Globalization;
using BeeBridge.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace BeeBridge.App;

internal sealed record WorkspaceMenuItem(string? TenantId, string Label, bool Selected);

public sealed partial class MainWindow
{
    private WorkspaceDirectory? workspaceDirectory;
    private WorkspaceMembership? visibleWorkspace;
    private WorkspaceSummary? visibleSummary;
    private WorkspaceSummary? visibleWeek;
    private UsageView? personalWeek;
    private CancellationTokenSource? workspaceSwitch;
    private long? workspaceOwner;
    private bool workspacePreferenceRead;
    private bool workspaceNeedsConsent;
    private int workDays = 7;

    private string WorkspaceLabel => visibleWorkspace?.Name ?? "个人空间";

    internal IReadOnlyList<WorkspaceMenuItem> WorkspaceMenuItems() => workspaceDirectory is { Items.Count: > 0 } directory
        ? [new(null, "个人空间", visibleWorkspace is null), .. directory.Items.Select(item =>
            new WorkspaceMenuItem(item.TenantId, item.Name, item.TenantId == visibleWorkspace?.TenantId))]
        : [];

    internal string? TrayWalletLabel() => SignedIn ? $"{WorkspaceLabel} · {Balance.Text}" : null;

    private void WorkspaceMenuOpening(object sender, object args)
    {
        WorkspaceMenu.Items.Clear();
        foreach (var item in WorkspaceMenuItems())
        {
            if (item.TenantId is not null && WorkspaceMenu.Items.Count == 1) WorkspaceMenu.Items.Add(new MenuFlyoutSeparator());
            var text = new StringInfo(item.Label);
            var label = text.LengthInTextElements > 28 ? text.SubstringByTextElements(0, 28) + "…" : item.Label;
            var choice = new RadioMenuFlyoutItem { Text = label, IsChecked = item.Selected, GroupName = "BeeBridgeWorkspaces" };
            AutomationProperties.SetName(choice, item.Label);
            ToolTipService.SetToolTip(choice, item.Label);
            choice.Click += (_, _) => SwitchWorkspace(item.TenantId);
            WorkspaceMenu.Items.Add(choice);
        }
    }

    internal void SwitchWorkspace(string? tenantId)
    {
        if (stopping || workspaceDirectory is null ||
            (workspaceSwitch is null && tenantId == visibleWorkspace?.TenantId)) return;
        var target = workspaceDirectory.Items.FirstOrDefault(item => item.TenantId == tenantId);
        if (tenantId is not null && target is null) return;
        if (operation is not null)
        {
            if (dismissWorkKeyDisplay is not null) TrackRefresh(SwitchAfterDisplayAsync(operationTask));
            return;
        }
        CancelRefresh();
        workspaceSwitch?.Cancel();
        var source = new CancellationTokenSource();
        workspaceSwitch = source;
        TrackRefresh(SwitchAsync());

        async Task SwitchAfterDisplayAsync(Task interrupted)
        {
            CancelOperation();
            await interrupted;
            SwitchWorkspace(tenantId);
        }

        async Task SwitchAsync()
        {
            var token = source.Token;
            long? owner = workspaceOwner;
            try
            {
                Notify($"正在切换到 {target?.Name ?? "个人空间"}…", InfoBarSeverity.Informational);
                WorkspaceSummary? summary = null;
                UsageView? personal = null;
                if (target is not null)
                    summary = await desktop.ReadWorkspaceSummaryAsync(target, Equals(Navigation.SelectedItem, UsageNav) ? workDays : 7, token);
                else
                    personal = await desktop.ReadOverviewAsync(token);
                token.ThrowIfCancellationRequested();
                if (owner != workspaceOwner || !ReferenceEquals(workspaceSwitch, source)) return;
                if (target is not null && workspaceDirectory?.Items.Contains(target) != true)
                    throw new WorkspaceException(WorkspaceErrorCode.TargetChanged);
                SetVisibleWorkspace(target, summary, personal);
                workspacePreferenceRead = true;
                try { desktop.SetPreferredWorkspace(target?.TenantId, token); }
                catch (AccountException error) when (error.Code == AccountErrorCode.LocalStorage)
                {
                    Notify("空间已切换。无法在本机记住此选择。", InfoBarSeverity.Warning);
                    return;
                }
                Notify($"已切换到 {WorkspaceLabel}。", InfoBarSeverity.Success);
                var feedback = feedbackVersion;
                var timer = DispatcherQueue.CreateTimer();
                timer.Interval = TimeSpan.FromSeconds(3);
                timer.IsRepeating = false;
                timer.Tick += (_, _) => { if (!stopping && feedback == feedbackVersion) Feedback.IsOpen = false; };
                timer.Start();
                if (target is null && Equals(Navigation.SelectedItem, UsageNav)) Refresh();
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { }
            catch (Exception error) when (!token.IsCancellationRequested && owner == workspaceOwner)
            {
                if (RequiresReconnect(error)) InvalidateAccount(UserMessage(error));
                else
                {
                    Notify(UserMessage(error), InfoBarSeverity.Error);
                    var retry = new Button { Content = "重试切换" };
                    retry.Click += (_, _) => SwitchWorkspace(tenantId);
                    Feedback.ActionButton = retry;
                    if (error is WorkspaceException { Code: WorkspaceErrorCode.MembershipMissing or WorkspaceErrorCode.TargetChanged or WorkspaceErrorCode.ConsentRequired })
                    {
                        try { await RefreshWorkspaceDirectoryAsync(token); }
                        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
                        catch (AccountException failure) when (failure.RequiresReconnect) { InvalidateAccount(failure.Message); }
                    }
                }
            }
            catch (Exception) when (token.IsCancellationRequested || owner != workspaceOwner) { }
            finally
            {
                if (ReferenceEquals(workspaceSwitch, source)) workspaceSwitch = null;
                source.Dispose();
                if (!stopping) UpdateActivity();
            }
        }
    }

    private async Task RefreshWorkspaceDirectoryAsync(CancellationToken token)
    {
        if (home?.AccountId is not long owner) return;
        WorkspaceDirectory next;
        try { next = await desktop.ReadWorkspacesAsync(token); }
        catch (WorkspaceException error)
        {
            token.ThrowIfCancellationRequested();
            if (workspaceOwner != owner || home?.AccountId != owner) return;
            workspaceNeedsConsent = error.Code == WorkspaceErrorCode.ConsentRequired;
            if (workspaceNeedsConsent)
            {
                workspaceDirectory = null;
                workspacePreferenceRead = true;
                if (visibleWorkspace is not null)
                {
                    SetVisibleWorkspace(null, null, personalWeek);
                    Notify(error.Message, InfoBarSeverity.Warning);
                }
                UpdateActivity();
            }
            else
                ShowWorkspaceReadError(error.Message);
            return;
        }
        catch (AccountException error) when (!error.RequiresReconnect)
        {
            token.ThrowIfCancellationRequested();
            if (workspaceOwner == owner && home?.AccountId == owner) ShowWorkspaceReadError(error.Message);
            return;
        }
        token.ThrowIfCancellationRequested();
        if (workspaceOwner != owner || home?.AccountId != owner) return;
        workspaceNeedsConsent = false;
        workspaceDirectory = next;
        if (visibleWorkspace is { } active)
        {
            var current = next.Items.FirstOrDefault(item => item.TenantId == active.TenantId);
            if (current is null)
            {
                SetVisibleWorkspace(null, null, personalWeek);
                try { desktop.SetPreferredWorkspace(null, token); }
                catch (AccountException error) when (error.Code == AccountErrorCode.LocalStorage) { }
                Notify("此工作账号已不可用，已切回个人空间。", InfoBarSeverity.Warning);
            }
            else if (current != active)
                SetVisibleWorkspace(current, null);
        }
        if (!workspacePreferenceRead && workspaceSwitch is null && visibleWorkspace is null)
        {
            try
            {
                var id = desktop.PreferredWorkspace(token);
                if (next.Items.FirstOrDefault(item => item.TenantId == id) is { } remembered)
                {
                    var result = await desktop.ReadWorkspaceSummaryAsync(remembered, Equals(Navigation.SelectedItem, UsageNav) ? workDays : 7, token);
                    token.ThrowIfCancellationRequested();
                    if (workspaceOwner != owner || workspaceSwitch is not null || workspaceDirectory?.Items.Contains(remembered) != true) return;
                    SetVisibleWorkspace(remembered, result);
                }
                workspacePreferenceRead = true;
            }
            catch (Exception error) when (error is WorkspaceException or AccountException { RequiresReconnect: false })
            {
                token.ThrowIfCancellationRequested();
                if (workspaceOwner == owner && home?.AccountId == owner) ShowWorkspaceReadError(UserMessage(error));
            }
        }
        UpdateActivity();
    }

    private void ShowWorkspaceReadError(string message)
    {
        Notify(message, InfoBarSeverity.Warning);
        var retry = new Button { Content = "重试读取企业空间" };
        retry.Click += (_, _) =>
        {
            Feedback.IsOpen = false;
            Refresh(readHome: true);
        };
        Feedback.ActionButton = retry;
    }

    private async Task RefreshVisibleWorkspaceAsync(int days, CancellationToken token)
    {
        var membership = visibleWorkspace;
        if (membership is null) return;
        try
        {
            await ReadVisibleAsync(membership);
        }
        catch (WorkspaceException error) when (error.Code is WorkspaceErrorCode.MembershipMissing or WorkspaceErrorCode.TargetChanged or WorkspaceErrorCode.ConsentRequired)
        {
            token.ThrowIfCancellationRequested();
            if (visibleWorkspace == membership)
            {
                // Recheck the directory before changing spaces, and drop data from the rejected mapping.
                visibleWeek = null;
                SetVisibleWorkspace(membership, null);
            }
            await RefreshWorkspaceDirectoryAsync(token);
            token.ThrowIfCancellationRequested();
            if (visibleWorkspace == membership) throw;
            if (visibleWorkspace is { } current) await ReadVisibleAsync(current);
            else Refresh();
        }

        async Task ReadVisibleAsync(WorkspaceMembership current)
        {
            var summary = await desktop.ReadWorkspaceSummaryAsync(current, days, token);
            token.ThrowIfCancellationRequested();
            if (visibleWorkspace == current && workspaceSwitch is null)
                SetVisibleWorkspace(current, summary);
        }
    }

    private void SetVisibleWorkspace(WorkspaceMembership? next, WorkspaceSummary? summary, UsageView? personal = null)
    {
        if (visibleWorkspace != next)
        {
            dismissWorkKeyDisplay?.Invoke();
            visibleWeek = null;
        }
        visibleWorkspace = next;
        visibleSummary = next is null ? null : summary;
        if (next is not null && summary is { Days: 7 }) visibleWeek = summary;
        if (personal is not null) personalWeek = personal;
        RenderWorkspaceWallet();
        RenderWorkspaceUsageVisibility();
        RenderWorkspaceUsage();
        if (visibleWorkspace is null) RenderOverview(personalWeek ?? new("—", null));
        if (home is { } view) RenderTools(view);
        UpdateActivity();
    }

    private void ResetWorkspaceState()
    {
        dismissWorkKeyDisplay?.Invoke();
        workspaceSwitch?.Cancel();
        unavailableWorkKeys.Clear();
        workspaceDirectory = null;
        visibleWorkspace = null;
        visibleSummary = visibleWeek = null;
        workspaceOwner = home?.AccountId;
        workspacePreferenceRead = false;
        workspaceNeedsConsent = false;
        workDays = 7;
        WorkUsagePeriod.SelectedIndex = 0;
        RenderWorkspaceUsageVisibility();
        RenderWorkspaceUsage();
        UpdateActivity();
    }

    private void UpdateWorkspaceActions(bool idle)
    {
        WorkspacePickerLabel.Text = WorkspaceLabel;
        WorkspacePicker.Visibility = VisibilityFor(WorkspaceMenuItems().Count > 0);
        WorkspacePicker.IsEnabled = idle;
        var name = "查看空间 · " + WorkspaceLabel;
        AutomationProperties.SetName(WorkspacePicker, name);
        ToolTipService.SetToolTip(WorkspacePicker, name);
        AccountWorkspaces.Visibility = VisibilityFor(SignedIn && workspaceNeedsConsent);
        AccountWorkspaces.IsEnabled = ConnectWorkspacesButton.IsEnabled = idle;
        AccountUsage.Text = visibleWorkspace is null ? "查看用量" : "查看工作用量";
        UsageNav.Content = visibleWorkspace is null ? "账户用量" : "工作用量";
    }

    private void RenderWorkspaceWallet()
    {
        WalletScope.Text = visibleWorkspace is { } current ? current.Name + " · 工作钱包" : "蜂桥个人钱包";
        Balance.Text = SignedIn ? visibleWorkspace is null ? home!.Balance : WorkspaceMoney(visibleSummary?.BalanceUsd) : "—";
        Currency.Visibility = VisibilityFor(Balance.Text != "—");
        if (visibleWorkspace is null) return;
        var week = visibleWeek;
        var daily = week?.Series.OrderBy(day => day.Date, StringComparer.Ordinal).Select(day =>
            new UsageDay(DateOnly.ParseExact(day.Date, "yyyy-MM-dd", CultureInfo.InvariantCulture),
                long.Parse(day.Requests, CultureInfo.InvariantCulture), null, WorkspaceDecimal(day.SpendUsd))).ToArray();
        RenderOverview(new(WorkspaceMoney(week?.SpendUsd),
            WorkspaceDecimal(visibleSummary?.BalanceUsd) is <= 0 ? "工作钱包额度不足，请联系企业管理员。" : null, daily));
    }

    private void RenderWorkspaceUsageVisibility()
    {
        bool usage = Equals(Navigation.SelectedItem, UsageNav);
        UsagePage.Visibility = VisibilityFor(usage && visibleWorkspace is null);
        WorkUsagePage.Visibility = VisibilityFor(usage && visibleWorkspace is not null);
    }

    private void WorkUsagePeriodChanged(object sender, SelectionChangedEventArgs args)
    {
        if (sender is not ComboBox period || period.SelectedIndex is < 0 or > 2) return;
        workDays = new[] { 7, 14, 30 }[period.SelectedIndex];
        if (initialized && visibleWorkspace is not null && Equals(Navigation.SelectedItem, UsageNav))
        {
            RenderWorkspaceUsage();
            SetText(WorkUsageNotice, "正在读取工作用量…");
            Refresh();
        }
    }

    private void RenderWorkspaceUsage()
    {
        var summary = visibleSummary is { } result && result.Days == workDays ? result : null;
        WorkUsageScope.Text = visibleWorkspace is null ? "" : visibleWorkspace.Name + " · 本人工作账号";
        WorkSpend.Text = WorkspaceMoney(summary?.SpendUsd);
        WorkRequests.Text = "请求数 · " + (long.TryParse(summary?.Requests, NumberStyles.None, CultureInfo.InvariantCulture, out var calls)
            ? calls.ToString("N0", CultureInfo.InvariantCulture) : "—");
        SetText(WorkUsageNotice, summary is null && visibleWorkspace is not null ? "正在读取工作用量…" : null);
        WorkUsageSeries.Children.Clear();
        WorkUsageModels.Children.Clear();
        var peak = summary?.Series.Select(day => Magnitude(day.SpendUsd)).DefaultIfEmpty().Max() ?? 0m;
        foreach (var day in summary?.Series.OrderBy(day => day.Date, StringComparer.Ordinal) ?? Enumerable.Empty<WorkspaceDay>())
            WorkUsageSeries.Children.Add(UsageRow(day.Date, day.SpendUsd, peak));
        peak = summary?.Models.Select(model => Magnitude(model.SpendUsd)).DefaultIfEmpty().Max() ?? 0m;
        foreach (var model in summary?.Models.OrderByDescending(model => WorkspaceDecimal(model.SpendUsd)).ThenBy(model => model.Name, StringComparer.Ordinal)
            ?? Enumerable.Empty<WorkspaceModel>())
            WorkUsageModels.Children.Add(UsageRow(model.Name, model.SpendUsd, peak));
        if (WorkUsageSeries.Children.Count == 0) WorkUsageSeries.Children.Add(DialogText(summary is null ? "—" : "没有消费记录。"));
        if (WorkUsageModels.Children.Count == 0) WorkUsageModels.Children.Add(DialogText(summary is null ? "—" : "没有模型消费记录。"));
    }

    private static FrameworkElement UsageRow(string text, string? amount, decimal peak)
    {
        var row = new Grid { ColumnSpacing = 10 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(3, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(2, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.Children.Add(new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap });
        if (peak > 0 && WorkspaceDecimal(amount) is not null)
        {
            var bar = new ProgressBar { Value = (double)(Magnitude(amount) / peak * 100m), VerticalAlignment = VerticalAlignment.Center };
            Grid.SetColumn(bar, 1);
            row.Children.Add(bar);
        }
        var value = new TextBlock { Text = WorkspaceMoney(amount) };
        Grid.SetColumn(value, 2);
        row.Children.Add(value);
        return row;
    }

    private static decimal Magnitude(string? amount) => Math.Abs(WorkspaceDecimal(amount) ?? 0m);
    private static decimal? WorkspaceDecimal(string? amount) =>
        decimal.TryParse(amount, NumberStyles.AllowLeadingSign | NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var value) ? value : null;
    private static string WorkspaceMoney(string? amount) =>
        WorkspaceDecimal(amount) is { } value ? UsagePresentation.Money(value) :
        amount is null ? "—" : amount.StartsWith('-') ? "-$" + amount[1..] : "$" + amount;
}
