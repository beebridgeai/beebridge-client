using BeeBridge.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace BeeBridge.App;

public sealed partial class UsageDashboard : UserControl
{
    private static readonly UsageRange[] Ranges =
        [UsageRange.Last24Hours, UsageRange.Today, UsageRange.Yesterday, UsageRange.Last7Days, UsageRange.Last30Days];
    private bool loading;
    private bool connectRequired;
    private bool hasReport;

    internal UsageRange Range => Ranges[Periods.SelectedIndex];
    internal UsageCalendarSpan Span { get; private set; } = UsageCalendarSpan.Month;
    internal event Action? QueryChanged;
    internal event Action? ConnectRequested;
    internal event Action? CancelRequested;

    public UsageDashboard()
    {
        InitializeComponent();
        Periods.Configure("用量时间范围", Ranges.Select(UsagePresentation.RangeTitle).ToArray(), 0);
        Periods.SelectionChanged += _ => ChangeQuery();
        Heatmap.SpanChanged += span =>
        {
            Span = span;
            Heatmap.SetSpan(span);
            ChangeQuery();
        };
        Reload.Click += (_, _) =>
        {
            if (loading) CancelRequested?.Invoke();
            else QueryChanged?.Invoke();
        };
        StatusAction.Click += (_, _) =>
        {
            if (connectRequired) ConnectRequested?.Invoke();
            else QueryChanged?.Invoke();
        };
        SizeChanged += (_, args) =>
        {
            double margin = args.NewSize.Width < 568 ? 16 : 24;
            Inset.Padding = new Thickness(margin, 22, margin, 30);
        };
        ContentStack.SizeChanged += (_, args) =>
        {
            if (args.NewSize.Width != args.PreviousSize.Width) AdaptLayout(args.NewSize.Width);
        };
    }

    private void AdaptLayout(double width)
    {
        bool stacked = width < 760;
        Filters.RowSpacing = stacked ? 6 : 0;
        Grid.SetRow(RangeLabel, stacked ? 1 : 0);
        Grid.SetColumnSpan(RangeLabel, stacked ? 2 : 1);
        Grid.SetColumn(Periods, stacked ? 0 : 1);
        Grid.SetColumnSpan(Periods, stacked ? 2 : 1);
        Periods.HorizontalAlignment = stacked ? HorizontalAlignment.Left : HorizontalAlignment.Right;
        Periods.IsCompact = width < 520;

        bool wide = width >= 1200;
        Charts.RowSpacing = wide ? 0 : 16;
        Charts.ColumnSpacing = wide ? 16 : 0;
        Charts.ColumnDefinitions[0].Width = new GridLength(55, GridUnitType.Star);
        Charts.ColumnDefinitions[1].Width = wide ? new GridLength(45, GridUnitType.Star) : new GridLength(0);
        Grid.SetRow(Trend, wide ? 0 : 1);
        Grid.SetColumn(Trend, wide ? 1 : 0);
    }

    private void ChangeQuery()
    {
        hasReport = false;
        RangeLabel.Text = "";
        ReportBody.Visibility = Visibility.Collapsed;
        QueryChanged?.Invoke();
    }

    internal void BeginLoad()
    {
        SetLoading(true);
        ShowStatus(hasReport ? null : "正在读取用量…");
    }

    internal void Render(UsageReport report, UsageCalendarSpan span)
    {
        Periods.SelectedIndex = Array.IndexOf(Ranges, report.Range);
        Span = span;
        RangeLabel.Text = UsagePresentation.RangeText(report);
        Summary.Render(report);
        Heatmap.Render(report, span);
        Trend.Render(report);
        Models.Render(report);
        string updated = UsagePresentation.Timestamp(report.UpdatedAt.ToUnixTimeSeconds());
        SyncLabel.Text = $"上次同步 {updated}（北京时间）";
        hasReport = true;
        Filters.Visibility = ReportBody.Visibility = Visibility.Visible;
        SetLoading(false);
        ShowStatus(report.IsStale ? $"暂时无法更新，显示上次同步的数据（{updated}）。" : null);
    }

    internal void Reset(string message)
    {
        ClearReport();
        Periods.SelectedIndex = 0;
        Span = UsageCalendarSpan.Month;
        Heatmap.SetSpan(Span);
        Filters.Visibility = Visibility.Collapsed;
        SetLoading(false);
        ShowStatus(message, "连接账户", connect: true);
    }

    internal void ShowError(string message, bool reconnect, bool discard)
    {
        if (reconnect) Reset(message);
        else if (discard) ClearReport();
        SetLoading(false);
        ShowStatus(message, reconnect ? "重新连接" : "重试", reconnect);
    }

    private void ClearReport()
    {
        hasReport = false;
        ReportBody.Visibility = Visibility.Collapsed;
        SyncLabel.Text = RangeLabel.Text = "";
        Summary.Clear();
        Heatmap.Clear();
        Trend.Clear();
        Models.Clear();
    }

    private void SetLoading(bool active)
    {
        loading = active;
        Spinner.IsActive = active;
        Spinner.Visibility = active ? Visibility.Visible : Visibility.Collapsed;
        ReloadText.Text = active ? "取消" : "刷新";
        ReloadIcon.Glyph = active ? "\uE711" : "\uE72C";
        string label = active ? "停止读取用量" : "刷新账户用量";
        ToolTipService.SetToolTip(Reload, label);
        AutomationProperties.SetName(Reload, label);
    }

    private void ShowStatus(string? message, string? action = null, bool connect = false)
    {
        connectRequired = connect;
        StatusText.Text = message ?? "";
        StatusAction.Content = action;
        StatusAction.Visibility = action is null ? Visibility.Collapsed : Visibility.Visible;
        StatusCard.Visibility = message is null ? Visibility.Collapsed : Visibility.Visible;
    }
}
