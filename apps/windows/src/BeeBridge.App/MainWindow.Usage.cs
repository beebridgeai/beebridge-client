using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace BeeBridge.App;

public sealed partial class MainWindow
{
    private UsagePeriod SelectedPeriod => PeriodPicker.SelectedIndex switch
    {
        1 => UsagePeriod.Yesterday,
        2 => UsagePeriod.Last24Hours,
        3 => UsagePeriod.Month,
        4 => UsagePeriod.Year,
        _ => UsagePeriod.Today
    };

    private void ClearUsage(string message)
    {
        SetText(UsageStatus, message);
        UsageContent.Visibility = VisibilityFor(SignedIn);
        UsageAmount.Text = UsageRequests.Text = UsageTokens.Text = UsageCacheRate.Text = "—";
        UsageModels.ItemsSource = null;
        UsageModels.Visibility = Visibility.Collapsed;
        SetText(EmptyModels, null);
        HeatmapScroll.Content = null;
        SetText(HeatmapDetail, null);
        SetText(HeatmapLegend, null);
    }

    private void RenderUsage(UsageView view)
    {
        UsageContent.Visibility = Visibility.Visible;
        SetText(UsageStatus, view.Notice);
        UsageAmount.Text = view.Amount;
        UsageRequests.Text = view.Requests;
        UsageTokens.Text = view.Tokens;
        UsageCacheRate.Text = view.CacheRate;
        UsageModels.ItemsSource = view.Models;
        UsageModels.Visibility = VisibilityFor(view.Models.Count > 0);
        SetText(EmptyModels, view.Models.Count == 0 ? "当前时窗没有模型明细。" : null);
        DrawHeatmap(view.Days);
    }

    private void DrawHeatmap(IReadOnlyList<UsageDayView> measurements)
    {
        if (measurements.Count == 0)
        {
            SetText(HeatmapDetail, "当前没有逐日消费数据。");
            return;
        }
        var days = measurements.OrderBy(day => day.Date, StringComparer.Ordinal).ToArray();
        if (!DateOnly.TryParseExact(days[0].Date, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out var first))
            return;
        int offset = ((int)first.DayOfWeek + 6) % 7;
        decimal max = days.Max(day => day.Usd.GetValueOrDefault());
        var chart = new Grid { RowSpacing = 3, ColumnSpacing = 3, Padding = new Thickness(4) };
        for (int row = 0; row < 7; row++)
        {
            chart.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var label = new TextBlock { Text = $"周{"一二三四五六日"[row]}", VerticalAlignment = VerticalAlignment.Center };
            Grid.SetRow(label, row);
            chart.Children.Add(label);
        }
        chart.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        for (int column = 0; column <= (days.Length - 1 + offset) / 7; column++)
            chart.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var cells = new Button[days.Length];
        int tabStop = days.Length - 1;
        for (int index = 0; index < days.Length; index++)
        {
            var day = days[index];
            string detail = $"{day.Date} · {(day.Usd is null ? "无计量数据" : day.Amount)}";
            (string bucket, string style) = day.Usd switch
            {
                null => ("—", "HeatmapDayStyle"),
                <= 0 => ("0", "HeatmapDayStyle"),
                decimal amount when amount <= max / 3 => ("1", "HeatmapLowStyle"),
                decimal amount when amount <= max / 3 * 2 => ("2", "HeatmapMediumStyle"),
                _ => ("3", "HeatmapHighStyle")
            };
            var cell = new Button { Content = bucket, Style = (Style)UsagePage.Resources[style] };
            cells[index] = cell;
            cell.IsTabStop = index == tabStop;
            AutomationProperties.SetName(cell, detail);
            ToolTipService.SetToolTip(cell, detail);
            int cellIndex = index;
            cell.Click += (_, _) => ShowDay(cellIndex);
            cell.GotFocus += (_, _) => ShowDay(cellIndex);
            cell.KeyDown += (_, args) => MoveFocus(args, cellIndex);
            int position = index + offset;
            Grid.SetRow(cell, position % 7);
            Grid.SetColumn(cell, 1 + position / 7);
            chart.Children.Add(cell);
        }
        HeatmapScroll.Content = chart;
        SetText(HeatmapLegend, "— 无数据 · 0 零消费 · 1 至 3 为消费由低到高。选中日期后可用方向键移动。");
        ShowDay(days.Length - 1);
        chart.Loaded += (_, _) =>
        {
            if (Equals(HeatmapScroll.Content, chart)) HeatmapScroll.ChangeView(HeatmapScroll.ScrollableWidth, null, null, true);
        };

        void ShowDay(int index)
        {
            cells[tabStop].IsTabStop = false;
            tabStop = index;
            cells[index].IsTabStop = true;
            SetText(HeatmapDetail, AutomationProperties.GetName(cells[index]));
            FrameworkElementAutomationPeer.FromElement(HeatmapDetail)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
        }

        void MoveFocus(KeyRoutedEventArgs args, int index)
        {
            int target = args.Key switch
            {
                VirtualKey.Left => index - 7,
                VirtualKey.Right => index + 7,
                VirtualKey.Up => index - 1,
                VirtualKey.Down => index + 1,
                VirtualKey.Home => 0,
                VirtualKey.End => cells.Length - 1,
                _ => index
            };
            if (target == index) return;
            args.Handled = true;
            if (target < 0 || target >= cells.Length) return;
            ShowDay(target);
            cells[target].Focus(FocusState.Keyboard);
            cells[target].StartBringIntoView();
        }
    }
}
