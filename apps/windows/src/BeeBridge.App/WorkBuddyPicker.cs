using BeeBridge.Platform;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Automation;

namespace BeeBridge.App;

internal sealed class WorkBuddyPicker
{
    private readonly IReadOnlySet<string>? blocked;
    private readonly List<(string Id, CheckBox Model, CheckBox Tools, Grid Row)> items = [];
    private readonly StackPanel list = new();
    private readonly TextBlock summary = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBox search = new() { PlaceholderText = "搜索模型 ID", IsSpellCheckEnabled = false };
    private readonly Button selectAll = new() { Content = "全选" };
    private readonly Button clear = new() { Content = "清空" };
    internal Expander Panel { get; } = new()
    {
        HorizontalAlignment = HorizontalAlignment.Stretch,
        HorizontalContentAlignment = HorizontalAlignment.Stretch
    };
    internal Action<bool>? OnChange { get; set; }
    internal IReadOnlyList<WorkBuddyModel> Selected => items
        .Where(item => item.Model.IsChecked == true)
        .Select(item => new WorkBuddyModel(item.Id, item.Tools.IsChecked == true)).ToArray();

    internal WorkBuddyPicker(WorkBuddyConfiguration? config)
    {
        blocked = config?.Unmanaged;
        Panel.Header = summary;
        var content = new StackPanel { Spacing = 6 };
        Panel.Content = content;
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        actions.Children.Add(selectAll);
        actions.Children.Add(clear);
        content.Children.Add(search);
        content.Children.Add(actions);
        content.Children.Add(new ScrollViewer { Content = list, MaxHeight = 196, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        selectAll.Click += (_, _) => Select(true);
        clear.Click += (_, _) => Select(false);
        search.TextChanged += (_, _) =>
        {
            foreach (var item in items)
                item.Row.Visibility = item.Id.Contains(search.Text, StringComparison.OrdinalIgnoreCase)
                    ? Visibility.Visible : Visibility.Collapsed;
        };
        Load([]);
    }

    internal void Load(IReadOnlyList<string> models)
    {
        items.Clear();
        list.Children.Clear();
        Panel.IsExpanded = false;
        Panel.Visibility = models.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        foreach (var id in models)
        {
            bool available = blocked?.Contains(id) != true;
            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var model = new CheckBox
            {
                Content = new TextBlock { Text = id, TextWrapping = TextWrapping.Wrap },
                IsEnabled = available, HorizontalAlignment = HorizontalAlignment.Stretch
            };
            var tools = new CheckBox { Content = "工具调用" };
            AutomationProperties.SetName(model, id);
            AutomationProperties.SetName(tools, id + " 工具调用");
            FrameworkElement right = available ? tools :
                new TextBlock { Text = "已有同名模型", VerticalAlignment = VerticalAlignment.Center };
            Grid.SetColumn(right, 1);
            row.Children.Add(model);
            row.Children.Add(right);
            items.Add((id, model, tools, row));
            model.Click += (_, _) => Refresh();
            tools.Click += (_, _) => Refresh();
            list.Children.Add(row);
        }
        Select(true);
    }

    private void Select(bool selected)
    {
        search.Text = "";
        foreach (var item in items)
        {
            bool check = selected && item.Model.IsEnabled;
            item.Model.IsChecked = check;
            item.Tools.IsChecked = check;
        }
        Refresh();
    }

    private void Refresh()
    {
        int available = items.Count(item => item.Model.IsEnabled);
        int selected = items.Count(item => item.Model.IsChecked == true);
        foreach (var item in items) item.Tools.IsEnabled = item.Model.IsChecked == true;
        summary.Text = $"模型列表 · 已选 {selected} / {available}";
        selectAll.IsEnabled = items.Any(item => item.Model.IsEnabled &&
            (item.Model.IsChecked != true || item.Tools.IsChecked != true));
        clear.IsEnabled = selected > 0 || items.Any(item => item.Tools.IsChecked == true);
        OnChange?.Invoke(selected > 0);
    }
}
