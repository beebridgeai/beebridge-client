using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace BeeBridge.App;

public sealed partial class UsageSegments : UserControl
{
    private int selectedIndex = -1;
    internal event Action<int>? SelectionChanged;

    public UsageSegments()
    {
        InitializeComponent();
        Compact.SelectionChanged += (_, _) => Select(Compact.SelectedIndex);
        Options.PreviewKeyDown += Navigate;
    }

    internal int SelectedIndex
    {
        get => selectedIndex;
        set
        {
            if (selectedIndex == value) return;
            selectedIndex = value;
            Compact.SelectedIndex = value;
            foreach (RadioButton option in Options.Children)
            {
                bool selected = (int)option.Tag == value;
                option.IsChecked = selected;
                option.IsTabStop = selected;
            }
        }
    }

    internal void Configure(string accessibleName, string[] labels, int index)
    {
        AutomationProperties.SetName(this, accessibleName);
        AutomationProperties.SetName(Compact, accessibleName);
        var style = (Style)Resources["Segment"];
        for (int i = 0; i < labels.Length; i++)
        {
            var option = new RadioButton { Style = style, Content = labels[i], Tag = i };
            option.Checked += (_, _) => Select((int)option.Tag);
            Options.Children.Add(option);
        }
        Compact.ItemsSource = labels;
        SelectedIndex = index;
    }

    internal bool IsCompact
    {
        set
        {
            Compact.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
            Strip.Visibility = value ? Visibility.Collapsed : Visibility.Visible;
        }
    }

    private void Select(int index)
    {
        if (index < 0 || index == selectedIndex) return;
        SelectedIndex = index;
        SelectionChanged?.Invoke(index);
    }

    private void Navigate(object sender, KeyRoutedEventArgs args)
    {
        int index = args.Key switch
        {
            VirtualKey.Left or VirtualKey.Up => selectedIndex - 1,
            VirtualKey.Right or VirtualKey.Down => selectedIndex + 1,
            VirtualKey.Home => 0,
            VirtualKey.End => Options.Children.Count - 1,
            _ => -1
        };
        if (index < 0 || index >= Options.Children.Count) return;
        args.Handled = true;
        Select(index);
        ((RadioButton)Options.Children[index]).Focus(FocusState.Keyboard);
    }
}
