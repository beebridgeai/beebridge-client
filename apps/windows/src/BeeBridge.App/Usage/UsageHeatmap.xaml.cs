using System.Globalization;
using BeeBridge.Core;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace BeeBridge.App;

public sealed partial class UsageHeatmap : UserControl
{
    private static readonly string[] Weekdays = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"];
    private static readonly string[] TileStyles = ["HeatUnknownTileStyle", "HeatZeroTileStyle", "HeatLowTileStyle",
        "HeatMediumTileStyle", "HeatHighTileStyle", "HeatPeakTileStyle"];
    private const double MonthCellHeight = 36;
    private const double YearMinSide = 10;
    private const double YearMaxSide = 18;
    private const double YearHeaderHeight = 16;

    private UsageHeatmapData _calendar = new([]);
    private UsageCalendarSpan _span = UsageCalendarSpan.Month;
    private UsageHeatmapMetric _metric = UsageHeatmapMetric.Tokens;
    private long? _accountId;
    private DateOnly? _selectedDate;
    private int _selectedIndex = -1;
    private int _hoveredIndex = -1;
    private Tile[] _tiles = [];

    public UsageHeatmap()
    {
        InitializeComponent();
        SpanSelector.Configure("热力图时间范围", ["近30天", "近一年"], 0);
        MetricSelector.Configure("热力图指标", ["Token", "请求", "费用"], 0);
        SpanSelector.SelectionChanged += index => SpanChanged?.Invoke(index == 0 ? UsageCalendarSpan.Month : UsageCalendarSpan.Year);
        MetricSelector.SelectionChanged += index =>
        {
            _metric = (UsageHeatmapMetric)index;
            PaintCalendar();
        };
        BuildLegend();
    }

    internal event Action<UsageCalendarSpan>? SpanChanged;

    internal void SetSpan(UsageCalendarSpan span)
    {
        if (span != _span) _selectedDate = null;
        _span = span;
        SpanSelector.SelectedIndex = span == UsageCalendarSpan.Month ? 0 : 1;
        ClearCalendar();
    }

    internal void Clear()
    {
        _accountId = null;
        _selectedDate = null;
        _metric = UsageHeatmapMetric.Tokens;
        MetricSelector.SelectedIndex = 0;
        ClearCalendar();
    }

    internal void SetLoading(bool active)
    {
        if (_tiles.Length == 0) CalendarStatus.Text = active ? "正在读取日历…" : "暂无日历数据";
    }

    internal void Render(UsageReport report, UsageCalendarSpan span)
    {
        if (_accountId is long previousAccount && previousAccount != report.AccountId) Clear();
        _accountId = report.AccountId;
        if (span != _span) SetSpan(span);

        var calendar = new UsageHeatmapData(report.Calendar);
        if (calendar.Days.Count == 0)
        {
            ClearCalendar();
            return;
        }

        bool rebuild = !_calendar.HasSameDates(calendar);
        bool restoreFocus = rebuild && _selectedIndex >= 0 && Cell(_selectedIndex).FocusState == FocusState.Keyboard;
        _calendar = calendar;
        if (rebuild)
        {
            ResetGrids();
            BuildCalendar();
        }

        RangeText.Text = $"{DateLabel(calendar.Days[0].Date)} 至 {DateLabel(calendar.Days[^1].Date)}";
        RangeText.Visibility = Legend.Visibility = DetailText.Visibility = Visibility.Visible;
        Select(calendar.SelectionIndex(_selectedDate));
        for (int i = 0; i < _tiles.Length; i++)
        {
            var day = calendar.Days[i];
            var exact = ExactMetrics(day);
            AutomationProperties.SetName(Cell(i), $"{DateLabel(day.Date)}，{exact}");
            ToolTipService.SetToolTip(Cell(i), $"{DateLabel(day.Date)}\n{exact}");
        }
        PaintCalendar();
        if (restoreFocus) Cell(_selectedIndex).Focus(FocusState.Keyboard);
    }

    private void ClearCalendar()
    {
        _calendar = new([]);
        ResetGrids();
        RangeText.Text = DetailDate.Text = DetailValues.Text = string.Empty;
        MonthGrid.Visibility = YearCalendar.Visibility = Legend.Visibility = DetailText.Visibility = RangeText.Visibility = Visibility.Collapsed;
        CalendarStatus.Text = "暂无日历数据";
        CalendarStatus.Visibility = Visibility.Visible;
    }

    private void ResetGrids()
    {
        YearGrid.LayoutUpdated -= RevealYearSelection;
        _tiles = [];
        _selectedIndex = _hoveredIndex = -1;
        foreach (var grid in new[] { MonthGrid, YearGrid, YearWeekdays })
        {
            grid.Children.Clear();
            grid.RowDefinitions.Clear();
            grid.ColumnDefinitions.Clear();
        }
    }

    private void BuildCalendar()
    {
        bool monthly = _span == UsageCalendarSpan.Month;
        var grid = monthly ? MonthGrid : YearGrid;
        if (monthly) BuildMonthGrid();
        else BuildYearGrid();

        _tiles = new Tile[_calendar.Days.Count];
        for (int i = 0; i < _tiles.Length; i++)
        {
            int index = i;
            var (week, weekday) = _calendar.Position(i);
            var button = new Button { IsTabStop = false };
            _tiles[i] = BuildTile(button, monthly ? _calendar.DayLabel(i) : null);
            AutomationProperties.SetHelpText(button, "方向键浏览日期，Home 和 End 跳转至首日或末日");
            button.Click += (_, _) =>
            {
                Select(index);
                button.Focus(button.FocusState == FocusState.Keyboard ? FocusState.Keyboard : FocusState.Pointer);
                button.StartBringIntoView();
            };
            button.PreviewKeyDown += (_, args) => MoveSelection(index, args);
            button.PointerEntered += (_, args) =>
            {
                if (args.Pointer.PointerDeviceType != PointerDeviceType.Touch) Preview(index);
            };
            button.PointerExited += (_, _) =>
            {
                if (_hoveredIndex == index) Preview(-1);
            };
            Place(grid, button, monthly ? week + 1 : weekday + 1, monthly ? weekday : week);
        }

        MonthGrid.Visibility = monthly ? Visibility.Visible : Visibility.Collapsed;
        YearCalendar.Visibility = monthly ? Visibility.Collapsed : Visibility.Visible;
        if (!monthly) SizeYearCells();
    }

    private void BuildMonthGrid()
    {
        MonthGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        for (int weekday = 0; weekday < Weekdays.Length; weekday++)
        {
            MonthGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var label = AxisLabel(Weekdays[weekday]);
            label.Margin = new Thickness(5, 0, 0, 0);
            Place(MonthGrid, label, 0, weekday);
        }
        for (int week = 0; week < _calendar.WeekCount; week++)
            MonthGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(MonthCellHeight) });
    }

    private void BuildYearGrid()
    {
        foreach (var grid in new[] { YearWeekdays, YearGrid })
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(YearHeaderHeight) });
            for (int weekday = 0; weekday < Weekdays.Length; weekday++)
                grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(YearMinSide) });
        }
        for (int weekday = 0; weekday < Weekdays.Length; weekday += 2)
        {
            var label = AxisLabel(Weekdays[weekday]);
            label.FontSize = 10;
            Place(YearWeekdays, label, weekday + 1, 0);
        }
        for (int week = 0; week < _calendar.WeekCount; week++)
            YearGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(YearMinSide) });
        foreach (var (week, month) in _calendar.MonthMarkers())
        {
            // The month label can span the space above neighboring weeks without widening a date column.
            var marker = new Canvas { IsHitTestVisible = false };
            marker.Children.Add(AxisLabel($"{month}月"));
            Place(YearGrid, marker, 0, week);
        }
    }

    private void HeaderSizeChanged(object sender, SizeChangedEventArgs args)
    {
        var width = args.NewSize.Width;
        bool inline = width >= 530;
        Header.RowSpacing = inline ? 0 : 8;
        Grid.SetRow(Selectors, inline ? 0 : 1);
        Grid.SetColumn(Selectors, inline ? 1 : 0);
        Grid.SetColumnSpan(Selectors, inline ? 1 : 2);
        SpanSelector.IsCompact = MetricSelector.IsCompact = width < 310;
        Selectors.Orientation = width < 215 ? Orientation.Vertical : Orientation.Horizontal;
    }

    private void YearSizeChanged(object sender, SizeChangedEventArgs args)
    {
        if (args.NewSize.Width != args.PreviousSize.Width) SizeYearCells();
    }

    private void SizeYearCells()
    {
        int weeks = YearGrid.ColumnDefinitions.Count;
        if (weeks == 0) return;
        double gaps = YearGrid.ColumnSpacing * (weeks - 1);
        var side = Math.Clamp((YearScroll.ActualWidth - gaps - YearGrid.Padding.Right) / weeks, YearMinSide, YearMaxSide);
        var length = new GridLength(side);
        foreach (var column in YearGrid.ColumnDefinitions) column.Width = length;
        for (int row = 1; row <= Weekdays.Length; row++)
            YearGrid.RowDefinitions[row].Height = YearWeekdays.RowDefinitions[row].Height = length;
        YearGrid.LayoutUpdated -= RevealYearSelection;
        YearGrid.LayoutUpdated += RevealYearSelection;
    }

    private void RevealYearSelection(object? sender, object args)
    {
        YearGrid.LayoutUpdated -= RevealYearSelection;
        if (_selectedIndex < 0 || YearScroll.ViewportWidth <= 0 || YearScroll.ScrollableWidth <= 0) return;
        var (week, _) = _calendar.Position(_selectedIndex);
        double side = YearGrid.ColumnDefinitions[0].Width.Value;
        double start = week * (side + YearGrid.ColumnSpacing);
        double current = YearScroll.HorizontalOffset;
        double reveal = Math.Min(start, start + side - YearScroll.ViewportWidth);
        double offset = _selectedIndex == _tiles.Length - 1 ? YearScroll.ScrollableWidth
            : Math.Clamp(current, reveal, start);
        if (Math.Abs(offset - current) > 0.5)
            YearScroll.ChangeView(offset, null, null, disableAnimation: true);
    }

    private Button Cell(int index) => (Button)_tiles[index].Element;

    private void MoveSelection(int index, KeyRoutedEventArgs args)
    {
        int target = args.Key switch
        {
            VirtualKey.Left => _calendar.Move(index, _span, -1, 0),
            VirtualKey.Right => _calendar.Move(index, _span, 1, 0),
            VirtualKey.Up => _calendar.Move(index, _span, 0, -1),
            VirtualKey.Down => _calendar.Move(index, _span, 0, 1),
            VirtualKey.Home => 0,
            VirtualKey.End => _tiles.Length - 1,
            _ => -1
        };
        if (target < 0) return;
        args.Handled = true;
        Select(target);
        Cell(target).Focus(FocusState.Keyboard);
        Cell(target).StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
    }

    private void Select(int index)
    {
        int previous = _selectedIndex;
        _selectedIndex = index;
        _selectedDate = _calendar.Days[index].Date;
        if (previous != index)
        {
            if (previous >= 0)
            {
                Cell(previous).IsTabStop = false;
                AutomationProperties.SetItemStatus(Cell(previous), string.Empty);
                UpdateOutline(previous);
            }
            Cell(index).IsTabStop = true;
            AutomationProperties.SetItemStatus(Cell(index), "已选中");
        }
        UpdateOutline(index);
        Preview(-1);
    }

    private void Preview(int index)
    {
        int previous = _hoveredIndex;
        _hoveredIndex = index;
        UpdateOutline(previous);
        UpdateOutline(index);
        int visible = index >= 0 ? index : _selectedIndex;
        if (visible < 0) return;
        var day = _calendar.Days[visible];
        DetailDate.Text = DateLabel(day.Date);
        DetailValues.Text = day.Tokens is null && day.Calls is null && day.Cost is null
            ? "  无计量记录"
            : $"  {UsagePresentation.Tokens(day.Tokens)} Token · {UsagePresentation.Count(day.Calls)} 个请求 · {UsagePresentation.Money(day.Cost)}";
    }

    private void UpdateOutline(int index)
    {
        if (index < 0) return;
        var cell = Cell(index);
        if (index == _selectedIndex) cell.BorderThickness = new Thickness(2);
        else if (index == _hoveredIndex) cell.BorderThickness = new Thickness(1);
        else cell.ClearValue(Control.BorderThicknessProperty);
    }

    private void PaintCalendar()
    {
        if (_tiles.Length == 0) return;
        var levels = _calendar.Levels(_metric);
        for (int i = 0; i < levels.Length; i++) Paint(_tiles[i], levels[i]);
        CalendarStatus.Text = "当前时间范围暂无计量数据";
        CalendarStatus.Visibility = levels.All(level => level is null) ? Visibility.Visible : Visibility.Collapsed;
    }

    private void BuildLegend()
    {
        AddSwatch(null);
        AddLabel("未知", "斜纹为数据未知，0 为零用量，1 至 4 为用量从少到多。");
        AddSwatch(0);
        AddLabel("零");
        AddLabel("少");
        for (int level = 1; level <= 4; level++) AddSwatch(level);
        AddLabel("多");

        void AddSwatch(int? level)
        {
            var chip = new ContentControl { Width = 12, Height = 12, IsTabStop = false, VerticalAlignment = VerticalAlignment.Center };
            AutomationProperties.SetAccessibilityView(chip, AccessibilityView.Raw);
            Paint(BuildTile(chip, null), level);
            Legend.Children.Add(chip);
        }

        void AddLabel(string text, string? accessibleName = null)
        {
            var label = AxisLabel(text);
            if (accessibleName is not null)
            {
                AutomationProperties.SetAccessibilityView(label, AccessibilityView.Content);
                AutomationProperties.SetName(label, accessibleName);
            }
            Legend.Children.Add(label);
        }
    }

    private Tile BuildTile(ContentControl element, string? dateLabel)
    {
        bool monthly = dateLabel is not null;
        var content = new Grid { IsHitTestVisible = false };
        if (dateLabel is not null)
        {
            var label = new TextBlock { Text = dateLabel, FontSize = 13, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
            Typography.SetNumeralAlignment(label, FontNumeralAlignment.Tabular);
            AutomationProperties.SetAccessibilityView(label, AccessibilityView.Raw);
            content.Children.Add(new Viewbox
            {
                Child = label,
                StretchDirection = StretchDirection.DownOnly,
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(5, 0, 3, 0)
            });
        }
        var level = new TextBlock
        {
            Style = (Style)Resources["HeatLevelLabelStyle"],
            HorizontalAlignment = monthly ? HorizontalAlignment.Right : HorizontalAlignment.Center,
            VerticalAlignment = monthly ? VerticalAlignment.Bottom : VerticalAlignment.Center,
            Margin = monthly ? new Thickness(0, 0, 3, 2) : new Thickness(0)
        };
        content.Children.Add(level);
        element.Content = content;
        element.CornerRadius = new CornerRadius(monthly ? 6 : 2);
        return new Tile(element, level);
    }

    private void Paint(Tile tile, int? level)
    {
        tile.Element.Style = (Style)Resources[TileStyles[(level ?? -1) + 1]];
        tile.Level.Text = level?.ToString(CultureInfo.InvariantCulture) ?? string.Empty;
        var content = (Grid)tile.Element.Content;
        if (content.Children[0] is Canvas hatch)
            hatch.Visibility = level is null ? Visibility.Visible : Visibility.Collapsed;
        else if (level is null)
            content.Children.Insert(0, UsageHatch.Create((Style)Resources["HeatUnknownStyle"]));
    }

    private TextBlock AxisLabel(string text) => new()
    {
        Text = text,
        Style = (Style)Resources["HeatAxisLabelStyle"],
        VerticalAlignment = VerticalAlignment.Center
    };

    private static void Place(Grid grid, FrameworkElement element, int row, int column)
    {
        Grid.SetRow(element, row);
        Grid.SetColumn(element, column);
        grid.Children.Add(element);
    }

    private static string DateLabel(DateOnly date) => date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);

    private static string ExactMetrics(UsageDay day) =>
        $"Token {(day.Tokens.HasValue ? UsagePresentation.Count(day.Tokens) : "未知")} · " +
        $"请求 {(day.Calls.HasValue ? UsagePresentation.Count(day.Calls) : "未知")} · " +
        $"费用 {(day.Cost.HasValue ? UsagePresentation.Money(day.Cost) : "未知")}";

    private sealed record Tile(ContentControl Element, TextBlock Level);
}
