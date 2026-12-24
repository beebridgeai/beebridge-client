using System.Globalization;
using BeeBridge.Platform;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace BeeBridge.App;

public sealed partial class MainWindow
{
    private void ResizeSidebar(double width)
    {
        bool compact = width < Navigation.ExpandedModeThresholdWidth;
        BrandTitle.Visibility = AccountInfo.Visibility = AccountChevron.Visibility = WorkspacePickerLabel.Visibility = VisibilityFor(!compact);
        BrandMark.Width = BrandMark.Height = compact ? 34 : 40;
        WorkspacePicker.Padding = new Thickness(compact ? 3 : 7, 5, compact ? 3 : 7, 5);
        double margin = compact ? 16 : 32;
        HomePage.Margin = new Thickness(margin, 22, margin, 30);
    }

    private void ResizeHome(double width)
    {
        bool stacked = width < 550;
        ToolNames.Text = stacked ? "" : "3 项工具 · ";
        foreach (var actions in new[] { CodexActions, ClaudeActions, WorkBuddyActions })
        {
            Grid.SetRow(actions, stacked ? 1 : 0);
            Grid.SetColumn(actions, stacked ? 0 : 1);
            actions.Margin = new Thickness(0, stacked ? 10 : 0, 0, 0);
            actions.Orientation = width < 288 ? Orientation.Vertical : Orientation.Horizontal;
        }
        Grid.SetRow(CodexContextButton, width < 344 ? 1 : 0);
        Grid.SetColumn(CodexContextButton, width < 344 ? 0 : 2);
        Grid.SetRow(CodexKey, width < 234 ? 2 : 0);
        Grid.SetColumn(CodexKey, width < 234 ? 0 : 1);
        Grid.SetRow(ConnectButton, stacked ? 1 : 0);
        Grid.SetColumn(ConnectButton, stacked ? 0 : 1);
        ConnectButton.Margin = new Thickness(0, stacked ? 10 : 0, 0, 0);
        OverviewCards.ColumnDefinitions[1].Width = stacked ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        OverviewCards.ColumnSpacing = stacked ? 0 : 14;
        OverviewCards.RowSpacing = stacked ? 12 : 0;
        Grid.SetColumn(SpendCard, stacked ? 0 : 1);
        Grid.SetRow(SpendCard, stacked ? 1 : 0);
    }

    private void RenderHome()
    {
        if (home is not { } view) return;
        AccountName.Text = view.Account ?? "连接账户";
        AccountState.Text = SignedIn ? "蜂桥账户" : view.Notice is null ? "尚未连接" : "需要重新连接";
        Avatar.Text = string.IsNullOrWhiteSpace(view.Account) ? "蜂" : StringInfo.GetNextTextElement(view.Account);
        var accountLabel = $"{AccountName.Text}，{AccountState.Text}";
        AutomationProperties.SetName(AccountButton, accountLabel);
        ToolTipService.SetToolTip(AccountButton, accountLabel);
        RenderWorkspaceWallet();
        SetText(AccountNotice, view.Notice);
        renderingSettings = true;
        try { StartAtLogin.IsOn = view.StartAtLogin; }
        finally { renderingSettings = false; }
        RenderTools(view);
    }

    private void RenderTools(HomeView view)
    {
        int count = new[] { view.Codex, view.Claude, view.WorkBuddy }.Count(card => card.Installed && card.UsingBeeBridge);
        ToolCount.Text = $"{count} 项已配置蜂桥";
        RenderStatus(view.WorkBuddy, WorkBuddyBadge, WorkBuddyStatus, WorkBuddyNotice);
        WorkBuddyActionText.Text = ToolActionLabel(DesktopTool.WorkBuddy);
        AutomationProperties.SetName(WorkBuddyOpen, WorkBuddyActionText.Text);
        WorkBuddyActionIcon.Glyph = view.WorkBuddy.Installed ? "\uE8A7" : "\uE896";
        WorkBuddyOffline.Visibility = VisibilityFor(!view.WorkBuddy.Installed && CanInstallWorkBuddy);
        WorkBuddySetup.Text = SetupLabel(DesktopTool.WorkBuddy);
        RenderStatus(view.Codex, CodexBadge, CodexStatus, CodexNotice);
        RenderStatus(view.Claude, ClaudeBadge, ClaudeStatus, ClaudeNotice);
        CodexSetup.Text = SetupLabel(DesktopTool.Codex);
        ClaudeSetup.Text = SetupLabel(DesktopTool.Claude);
        CodexKeyLabel.Text = CodexSetup.Text;
        ClaudeKey.Content = ClaudeSetup.Text;
        ClaudeKey.Visibility = VisibilityFor(visibleWorkspace is not null || view.Claude.Binding?.Current.TenantId is not null);
        CodexActionText.Text = ToolActionLabel(DesktopTool.Codex);
        ClaudeActionText.Text = ToolActionLabel(DesktopTool.Claude);
        AutomationProperties.SetName(CodexOpen, CodexActionText.Text);
        AutomationProperties.SetName(ClaudeOpen, ClaudeActionText.Text);
        CodexActionIcon.Glyph = view.Codex.Installed ? "\uE8A7" : "\uE896";
        ClaudeActionIcon.Glyph = view.Claude.Installed ? "\uE8A7" : "\uE896";
        CodexOffline.Visibility = VisibilityFor(!view.Codex.Installed);
        ClaudeOffline.Visibility = VisibilityFor(!view.Claude.Installed);
        UpdateActivity();
    }

    private void RenderStatus(ToolCard card, Border badge, TextBlock status, TextBlock notice)
    {
        bool connected = card.Installed && card.UsingBeeBridge;
        badge.Style = (Style)Application.Current.Resources[connected ? "ConnectedBadge" : "ToolBadge"];
        status.Style = (Style)Application.Current.Resources[connected ? "ConnectedStatus" : "ToolStatus"];
        status.Text = card.Installed ? $"当前配置 · {card.Current}" : "桌面应用未安装";
        if (connected) status.Text = "✓  " + status.Text;
        var scope = ToolScopeLabel(card);
        var warning = ToolScopeWarning(card);
        if (card.Installed && scope is not null) status.Text += " · " + scope;
        ToolTipService.SetToolTip(badge, warning ?? card.Notice);
        SetText(notice, warning ?? (connected ? null : card.Notice));
    }

    private void RenderOverview(UsageView overview)
    {
        WeekAmount.Text = overview.Amount;
        SetText(WeekNotice, overview.Notice);
        SyncLine.Visibility = VisibilityFor(overview.Sync is not null);
        SyncText.Text = overview.Sync ?? "";
        SpendBars.Children.Clear();
        var days = overview.Daily;
        SetText(TodayAmount, days is { Count: > 0 } ? $"今日 {UsagePresentation.Money(days[^1].Cost)}" : null);
        if (days is null || days.Max(day => day.Cost) is not decimal peak) return;
        foreach (var day in days)
        {
            var bar = new Border
            {
                Style = (Style)Application.Current.Resources[day == days[^1] ? "TodayBar" : "SpendBar"],
                Height = day.Cost switch
                {
                    null => 0,
                    <= 0 => 2,
                    decimal cost => Math.Max(4, (double)(cost / peak) * SpendBars.Height)
                }
            };
            SpendBars.Children.Add(bar);
        }
    }
}
