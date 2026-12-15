using BeeBridge.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace BeeBridge.App;

public sealed partial class UsageSummary : UserControl
{
    private readonly Border[] tiles;
    private int columnCount;

    public UsageSummary()
    {
        InitializeComponent();
        tiles = [CostTile, RequestsTile, TokensTile, CacheTile];
        SetColumns(4);
        SizeChanged += (_, args) => SetColumns(args.NewSize.Width switch
        {
            >= 760 => 4,
            >= 340 => 2,
            _ => 1
        });
        Clear();
    }

    internal void Render(UsageReport report) => ShowReport(report);

    internal void Clear() => ShowReport(null);

    private void ShowReport(UsageReport? report)
    {
        var costScope = UsagePresentation.Scope(report?.CostScope);
        SetMetric(CostTile, CostLabel, CostValue, CostFootnote, UsagePresentation.Money(report?.Cost),
            string.IsNullOrEmpty(costScope) ? "USD" : costScope);
        SetMetric(RequestsTile, RequestsLabel, RequestsValue, RequestsFootnote, UsagePresentation.Count(report?.Calls),
            UsagePresentation.Scope(report?.CallsScope));
        SetMetric(TokensTile, TokensLabel, TokensValue, TokensFootnote, UsagePresentation.Tokens(report?.Tokens),
            UsagePresentation.Scope(report?.TokensScope), UsagePresentation.Count(report?.Tokens));
        SetMetric(CacheTile, CacheLabel, CacheValue, CacheFootnote, UsagePresentation.Rate(report?.CacheRate),
            report?.CacheIsSampled == true ? "按日志样本配对计量" : "按已计量输入 Token");

        void SetMetric(Border tile, TextBlock label, TextBlock value, TextBlock footnote,
            string formatted, string? note, string? exactValue = null)
        {
            bool measured = formatted != "—";
            var visibleNote = measured ? note : null;
            value.Text = formatted;
            footnote.Text = visibleNote ?? "";
            footnote.Visibility = string.IsNullOrEmpty(visibleNote) ? Visibility.Collapsed : Visibility.Visible;

            var description = $"{label.Text}，{(measured ? exactValue ?? formatted : "暂无计量数据")}";
            if (!string.IsNullOrEmpty(visibleNote)) description += $"，{visibleNote}";
            AutomationProperties.SetName(value, description);
            ToolTipService.SetToolTip(tile, report is null ? null : new ToolTip
            {
                Content = new TextBlock { Text = description, TextWrapping = TextWrapping.Wrap }
            });
        }
    }

    private void SetColumns(int columns)
    {
        if (columnCount == columns) return;
        columnCount = columns;

        for (int index = 0; index < MetricsGrid.ColumnDefinitions.Count; index++)
        {
            MetricsGrid.ColumnDefinitions[index].Width = index < columns ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
        }

        int lastRow = (tiles.Length - 1) / columns;
        for (int index = 0; index < tiles.Length; index++)
        {
            var tile = tiles[index];
            int row = index / columns;
            int column = index % columns;
            Grid.SetRow(tile, row);
            Grid.SetColumn(tile, column);
            tile.BorderThickness = new Thickness(column == 0 ? 0 : 1, row == 0 ? 0 : 1, 0, 0);
            tile.Padding = new Thickness(column == 0 ? 0 : 16, row == 0 ? 0 : 12,
                column == columns - 1 ? 0 : 16, row == lastRow ? 0 : 12);
        }
    }
}
