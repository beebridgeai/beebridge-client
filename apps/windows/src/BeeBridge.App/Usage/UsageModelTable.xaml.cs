using BeeBridge.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace BeeBridge.App;

public sealed partial class UsageModelTable : UserControl
{
    private const double CompactWidth = 520;
    private bool isCompact;

    public UsageModelTable()
    {
        InitializeComponent();
        SizeChanged += (_, args) => SetCompactLayout(args.NewSize.Width < CompactWidth);
    }

    internal void Render(UsageReport report)
    {
        var scope = UsagePresentation.Scope(report.ModelScope);
        ModelScope.Text = scope.Length > 0 ? scope : report.SummaryIsPartial ? "已记录小计" : "全部 API Key";
        ModelScope.Visibility = Visibility.Visible;

        bool hasModels = report.Models.Count > 0;
        ModelRows.ItemsSource = hasModels ? report.Models.Select(CreateModelItem).ToArray() : null;
        ModelTable.Visibility = hasModels ? Visibility.Visible : Visibility.Collapsed;
        EmptyModels.Visibility = hasModels ? Visibility.Collapsed : Visibility.Visible;
        Visibility = Visibility.Visible;
    }

    internal void Clear()
    {
        Visibility = Visibility.Collapsed;
        ModelRows.ItemsSource = null;
        ModelScope.Text = "";
        ModelScope.Visibility = Visibility.Collapsed;
        ModelTable.Visibility = Visibility.Collapsed;
        EmptyModels.Visibility = Visibility.Collapsed;
    }

    private ListViewItem CreateModelItem(UsageModel model)
    {
        string name = string.IsNullOrWhiteSpace(model.Id) ? "未命名模型" : model.Id;
        string requests = UsagePresentation.Count(model.Calls);
        string cost = UsagePresentation.Money(model.Cost);
        var row = new Grid { Style = (Style)Resources["UsageModelRowStyle"] };
        for (int column = 0; column < 4; column++) row.ColumnDefinitions.Add(new ColumnDefinition());
        row.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        row.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        row.Children.Add(new TextBlock
        {
            Text = name,
            Style = (Style)Resources["UsageModelTextStyle"],
            VerticalAlignment = VerticalAlignment.Center,
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxLines = 1
        });
        AddMetric(1, "请求数", requests);
        AddMetric(2, "Tokens", UsagePresentation.Tokens(model.Tokens));
        AddMetric(3, "消费", cost);
        LayoutRow(row, isCompact);

        var item = new ListViewItem { Content = row, Style = (Style)Resources["UsageModelItemStyle"] };
        string exactTokens = UsagePresentation.Count(model.Tokens);
        string costDetail = model.Cost.HasValue ? cost : "未知";
        string detail = $"{name}，请求数 {requests}，Tokens {exactTokens}，消费 {costDetail}";
        AutomationProperties.SetName(item, detail);
        ToolTipService.SetToolTip(item, new ToolTip
        {
            Content = new TextBlock { Text = detail, TextWrapping = TextWrapping.Wrap, MaxWidth = 320 }
        });
        return item;

        void AddMetric(int column, string label, string value)
        {
            var metric = new StackPanel { Margin = new Thickness(8, 0, 0, 0), Spacing = 2 };
            metric.Children.Add(new TextBlock { Text = label, Style = (Style)Resources["UsageModelLabelStyle"] });
            metric.Children.Add(new TextBlock { Text = value, Style = (Style)Resources["UsageModelValueStyle"] });
            Grid.SetColumn(metric, column);
            row.Children.Add(metric);
        }
    }

    private void SetCompactLayout(bool compact)
    {
        if (isCompact == compact) return;
        isCompact = compact;
        Grid.SetColumn(ModelScope, compact ? 0 : 1);
        Grid.SetColumnSpan(ModelScope, compact ? 2 : 1);
        Grid.SetRow(ModelScope, compact ? 1 : 0);
        ModelScope.Margin = compact ? new Thickness(0, 3, 0, 0) : new Thickness(0);
        TableHeader.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
        foreach (ListViewItem item in ModelRows.Items) LayoutRow((Grid)item.Content, compact);
    }

    private static void LayoutRow(Grid row, bool compact)
    {
        row.ColumnDefinitions[0].Width = compact ? new GridLength(0) : new GridLength(2, GridUnitType.Star);
        row.RowSpacing = compact ? 5 : 0;
        Grid.SetColumnSpan((TextBlock)row.Children[0], compact ? 4 : 1);
        foreach (var metric in row.Children.OfType<StackPanel>())
        {
            Grid.SetRow(metric, compact ? 1 : 0);
            metric.Children[0].Visibility = compact ? Visibility.Visible : Visibility.Collapsed;
        }
    }
}
