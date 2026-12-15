using System.Globalization;
using BeeBridge.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Foundation;
using Windows.System;

namespace BeeBridge.App;

public sealed partial class UsageTrend : UserControl
{
    private UsageTrendData? data;
    private PlotColumn[] columns = [];
    private TextBlock[] timeLabels = [];
    private int selectedIndex = -1;
    private int hoveredIndex = -1;

    public UsageTrend() => InitializeComponent();

    internal void Render(UsageReport report)
    {
        var updated = new UsageTrendData(report);
        int selection = updated.SelectionAfterRefresh(data, selectedIndex);
        bool restoreFocus = columns.Any(column => column.Button.FocusState == FocusState.Keyboard);
        ResetPlot();
        data = updated;

        string range = UsagePresentation.RangeTitle(report.Range);
        Heading.Text = $"{range}{(updated.IsHourly ? "逐小时消费" : "消费趋势")}";
        Empty.Text = updated.IsHourly ? "此时间段暂无小时费用。" : "此时间段暂无每日费用。";
        bool hasCost = updated.HasCost;
        Empty.Visibility = hasCost ? Visibility.Collapsed : Visibility.Visible;
        Chart.Visibility = hasCost ? Visibility.Visible : Visibility.Collapsed;
        if (!hasCost) return;

        PeakLabel.Text = updated.Peak > 0 ? UsagePresentation.HourMoney(updated.Peak) : "";
        string middle = UsagePresentation.HourMoney(updated.Peak / 2);
        bool showMiddle = updated.Peak > 0 && middle != PeakLabel.Text && middle != "$0.00";
        MiddleLabel.Text = showMiddle ? middle : "";
        MiddleRule.Visibility = showMiddle ? Visibility.Visible : Visibility.Collapsed;
        UnknownLegend.Visibility = updated.HasUnknownCost ? Visibility.Visible : Visibility.Collapsed;

        columns = new PlotColumn[updated.Bars.Count];
        timeLabels = new TextBlock[columns.Length];
        for (int index = 0; index < columns.Length; index++)
        {
            Buckets.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var column = CreateColumn(updated, index);
            columns[index] = column;
            Grid.SetColumn(column.Button, index);
            Buckets.Children.Add(column.Button);

            var label = new TextBlock { Style = PlotStyle("Label"), Text = updated.AxisLabel(index) };
            if (updated.StartsDay(index)) label.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
            timeLabels[index] = label;
        }

        SelectBucket(selection);
        PlaceTimeLabels(Buckets.ActualWidth);
        if (restoreFocus) columns[selection].Button.Focus(FocusState.Keyboard);
    }

    internal void Clear()
    {
        ResetPlot();
        data = null;
        Heading.Text = "消费趋势";
        Empty.Text = "当前时窗暂无费用数据。";
        Empty.Visibility = Visibility.Visible;
        Chart.Visibility = Visibility.Collapsed;
    }

    private void ResetPlot()
    {
        selectedIndex = -1;
        hoveredIndex = -1;
        columns = [];
        timeLabels = [];
        Buckets.Children.Clear();
        Buckets.ColumnDefinitions.Clear();
        TimeAxis.Children.Clear();
        TimeAxis.Height = 0;
        PeakLabel.Text = "";
        MiddleLabel.Text = "";
        DetailInterval.Text = "";
        DetailValues.Text = "";
    }

    private PlotColumn CreateColumn(UsageTrendData trend, int index)
    {
        var item = trend.Bars[index];
        var highlight = new Border { Style = PlotStyle("Highlight"), Visibility = Visibility.Collapsed };
        var bar = new Border
        {
            Style = PlotStyle(item.Cost.HasValue ? "Bar" : "UnknownBar"),
            Height = trend.BarHeight(item.Cost, Buckets.Height)
        };
        if (item.Cost is null) bar.Child = UsageHatch.Create(PlotStyle("Hatch"));
        var slot = new Grid { IsHitTestVisible = false };
        slot.Children.Add(highlight);
        if (trend.StartsDay(index)) slot.Children.Add(new Border { Style = PlotStyle("DayBoundary") });
        slot.Children.Add(bar);

        var button = new Button { Style = PlotStyle("Button"), Content = slot };
        string interval = item.StartTimestamp is long start && item.EndTimestamp is long end
            ? $"北京时间 {UsagePresentation.Timestamp(start)} 至 {UsagePresentation.Timestamp(end)}"
            : item.Date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
        string cost = trend.IsHourly ? UsagePresentation.HourMoney(item.Cost) : UsagePresentation.Money(item.Cost);
        string counts = $"费用 {cost} · 请求 {UsagePresentation.Count(item.Calls)}";
        string scope = UsagePresentation.Scope(item.Scope);
        string suffix = scope.Length == 0 ? "" : $" · {scope}";
        string exact = $"{counts} · Tokens {UsagePresentation.Count(item.Tokens)}{suffix}";
        AutomationProperties.SetName(button, $"{interval}，{exact}");
        AutomationProperties.SetHelpText(button, "左右键浏览，Home 和 End 跳转至首项或末项。");
        ToolTipService.SetToolTip(button, $"{interval}\n{exact}");

        button.Click += (_, _) =>
        {
            SelectBucket(index);
            if (button.FocusState == FocusState.Unfocused) button.Focus(FocusState.Programmatic);
        };
        button.PointerEntered += (_, _) =>
        {
            hoveredIndex = index;
            ShowActiveBucket();
        };
        button.PointerExited += (_, _) =>
        {
            if (hoveredIndex != index) return;
            hoveredIndex = -1;
            ShowActiveBucket();
        };
        return new PlotColumn(button, highlight, bar, interval, $"{counts} · Tokens {UsagePresentation.Tokens(item.Tokens)}{suffix}");
    }

    private void SelectBucket(int index)
    {
        if (selectedIndex >= 0 && selectedIndex != index)
        {
            columns[selectedIndex].Button.IsTabStop = false;
            AutomationProperties.SetItemStatus(columns[selectedIndex].Button, "");
        }
        selectedIndex = index;
        hoveredIndex = -1;
        columns[index].Button.IsTabStop = true;
        AutomationProperties.SetItemStatus(columns[index].Button, "已选中");
        ShowActiveBucket();
    }

    private void ShowActiveBucket()
    {
        int active = hoveredIndex >= 0 ? hoveredIndex : selectedIndex;
        if (active < 0 || active >= columns.Length || data is null) return;

        var normalBar = PlotStyle("Bar");
        var selectedBar = PlotStyle("SelectedBar");
        for (int index = 0; index < columns.Length; index++)
        {
            var column = columns[index];
            column.Highlight.Visibility = index == active ? Visibility.Visible : Visibility.Collapsed;
            if (data.Bars[index].Cost.HasValue) column.Bar.Style = index == active ? selectedBar : normalBar;
        }
        DetailInterval.Text = columns[active].Interval;
        DetailValues.Text = columns[active].Values;
    }

    private void PlotPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (selectedIndex < 0) return;
        int target = e.Key switch
        {
            VirtualKey.Left => Math.Max(0, selectedIndex - 1),
            VirtualKey.Right => Math.Min(columns.Length - 1, selectedIndex + 1),
            VirtualKey.Home => 0,
            VirtualKey.End => columns.Length - 1,
            _ => -1
        };
        if (target < 0) return;
        e.Handled = true;
        SelectBucket(target);
        columns[target].Button.Focus(FocusState.Keyboard);
    }

    private void PlotSizeChanged(object sender, SizeChangedEventArgs e) => PlaceTimeLabels(e.NewSize.Width);

    private void PlaceTimeLabels(double width)
    {
        if (data is null || timeLabels.Length == 0) return;
        var available = new Size(double.PositiveInfinity, double.PositiveInfinity);
        foreach (var label in timeLabels) label.Measure(available);
        var ticks = data.LayoutTicks(width, timeLabels.Select(label => label.DesiredSize.Width).ToArray());
        double height = ticks.Select(tick => timeLabels[tick.Index].DesiredSize.Height).DefaultIfEmpty(0).Max();
        TimeAxis.Children.Clear();
        foreach (var tick in ticks)
        {
            var label = timeLabels[tick.Index];
            Canvas.SetLeft(label, tick.Left);
            TimeAxis.Children.Add(label);
        }
        TimeAxis.Height = height;
    }

    private Style PlotStyle(string name) => (Style)Resources[$"UsageTrend{name}Style"];

    private sealed record PlotColumn(Button Button, Border Highlight, Border Bar, string Interval, string Values);
}
