using System.Runtime.InteropServices;
using BeeBridge.Core;
using BeeBridge.Platform;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Foundation;
using Windows.Graphics.Imaging;
using Windows.Storage;
using Windows.Storage.Streams;

namespace BeeBridge.App;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        if (args.Length != 1 || string.IsNullOrWhiteSpace(args[0]))
        {
            Console.Error.WriteLine("请指定截图输出目录。");
            return 2;
        }

        try
        {
            var outputPath = Directory.CreateDirectory(args[0]).FullName;
            WinRT.ComWrappersSupport.InitializeComWrappers();
            App? app = null;
            Application.Start(_ =>
            {
                var dispatcher = DispatcherQueue.GetForCurrentThread();
                SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(dispatcher));
                app = new App { OutputPath = outputPath };
            });
            return app?.CaptureExitCode ?? 1;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error);
            return 1;
        }
    }
}

public partial class App : Application
{
    private enum Fixture { Normal, Unknown, Zero, Partial }

    internal string OutputPath { get; init; } = string.Empty;
    internal int CaptureExitCode { get; private set; } = 1;

    public App() => InitializeComponent();

    protected override async void OnLaunched(LaunchActivatedEventArgs args)
    {
        Window? window = null;
        try
        {
            var output = await StorageFolder.GetFolderFromPathAsync(OutputPath);
            // Constrain the page in DIPs even when the QA monitor cannot fit that viewport.
            var host = new Viewbox { Language = "zh-CN", StretchDirection = StretchDirection.DownOnly, IsHitTestVisible = false };
            window = new Window { Title = "蜂桥用量截图验收", Content = host };
            window.Activate();

            (int Width, int Height)[] sizes = [(390, 720), (720, 720), (940, 760), (1292, 873), (1920, 1080), (2560, 1440)];
            foreach (var (width, height) in sizes)
                await CaptureAsync(host, output, "hourly", width, height);
            await CaptureAsync(host, output, "hourly-dark", 1292, 873, theme: ElementTheme.Dark);
            await CaptureAsync(host, output, "unknown", 1292, 873, fixture: Fixture.Unknown);
            await CaptureAsync(host, output, "zero", 1292, 873, fixture: Fixture.Zero);
            await CaptureAsync(host, output, "daily-partial", 1920, 1080, range: UsageRange.Last30Days, fixture: Fixture.Partial);
            await CaptureAsync(host, output, "annual", 390, 720, span: UsageCalendarSpan.Year);
            await CaptureAsync(host, output, "annual", 1920, 1080, span: UsageCalendarSpan.Year);
            await MainWindow.VerifyConfigurationAsync();
            await MainWindow.CaptureConnectionCenterAsync(output);
            CaptureExitCode = 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error);
        }
        finally
        {
            window?.Close();
            Exit();
        }
    }

    private static async Task CaptureAsync(Viewbox host, StorageFolder output, string name, int width, int height,
        UsageRange range = UsageRange.Last24Hours, UsageCalendarSpan span = UsageCalendarSpan.Month,
        Fixture fixture = Fixture.Normal, ElementTheme theme = ElementTheme.Light)
    {
        string file = $"{name}-{width}x{height}";
        try
        {
            bool resizeUnknown = fixture == Fixture.Unknown;
            int initialWidth = resizeUnknown ? 940 : width;
            int initialHeight = resizeUnknown ? 760 : height;
            var dashboard = new UsageDashboard { MinHeight = initialHeight };
            var viewport = new ScrollViewer
            {
                Width = initialWidth,
                Height = initialHeight,
                RequestedTheme = theme,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                HorizontalScrollMode = ScrollMode.Disabled,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
                VerticalScrollMode = ScrollMode.Enabled,
                VerticalScrollBarVisibility = ScrollBarVisibility.Hidden,
                Content = dashboard
            };
            var loaded = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            dashboard.Loaded += (_, _) => loaded.TrySetResult();
            host.Child = viewport;
            await loaded.Task.WaitAsync(TimeSpan.FromSeconds(10));
            var report = CreateReport(range, span, fixture);
            dashboard.Render(report, span);
            await WaitForLayoutAsync(initialWidth, initialHeight);
            if (resizeUnknown)
            {
                viewport.Width = width;
                viewport.Height = height;
                dashboard.MinHeight = height;
                await WaitForLayoutAsync(width, height);
                dashboard.Render(report, span);
                await WaitForLayoutAsync(width, height);
            }

            var pixels = await SaveAsync(viewport, output, file, width, height);
            if (resizeUnknown)
                VerifyLightCards(dashboard, viewport, pixels, width, height);
            if (viewport.ScrollableHeight > 1)
            {
                viewport.ChangeView(null, viewport.ScrollableHeight, null, disableAnimation: true);
                await WaitForFramesAsync();
                if (viewport.ScrollableHeight - viewport.VerticalOffset > 1)
                    throw new InvalidOperationException("用量页未滚动至底部。");
                await SaveAsync(viewport, output, $"{file}-bottom", width, height);
            }

            async Task WaitForLayoutAsync(int expectedWidth, int expectedHeight)
            {
                viewport.UpdateLayout();
                await WaitForFramesAsync();
                if (Math.Abs(dashboard.ActualWidth - expectedWidth) > 0.5 || Math.Abs(viewport.ActualHeight - expectedHeight) > 0.5)
                    throw new InvalidOperationException($"用量页布局尺寸与指定的 {expectedWidth} × {expectedHeight} DIP 不符。");
            }
        }
        catch (Exception error)
        {
            throw new InvalidOperationException($"截图失败（{file}）。", error);
        }
    }

    internal static async Task WaitForFramesAsync()
    {
        var rendered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int frames = 0;
        void OnRendering(object? sender, object args)
        {
            if (++frames == 2) rendered.TrySetResult();
        }

        CompositionTarget.Rendering += OnRendering;
        try { await rendered.Task.WaitAsync(TimeSpan.FromSeconds(10)); }
        finally { CompositionTarget.Rendering -= OnRendering; }
    }

    internal static async Task<byte[]> SaveAsync(UIElement viewport, StorageFolder output, string name, int width, int height)
    {
        var bitmap = new RenderTargetBitmap();
        await bitmap.RenderAsync(viewport, width, height);
        if (bitmap.PixelWidth != width || bitmap.PixelHeight != height)
            throw new InvalidOperationException($"WinUI 返回的图像尺寸为 {bitmap.PixelWidth} × {bitmap.PixelHeight}。");

        var buffer = await bitmap.GetPixelsAsync();
        var pixels = new byte[buffer.Length];
        using (var reader = DataReader.FromBuffer(buffer)) reader.ReadBytes(pixels);
        var colors = MemoryMarshal.Cast<byte, uint>(pixels.AsSpan());
        if (pixels.Length != width * height * 4 || colors.IndexOfAnyExcept(colors[0]) < 0)
            throw new InvalidOperationException("WinUI 返回了空白或不完整的图像。");
        if (pixels[4 * (width * 10 + 10) + 3] != 255)
            throw new InvalidOperationException("页面背景应覆盖整个视口。");

        var file = await output.CreateFileAsync($"{name}.png", CreationCollisionOption.ReplaceExisting);
        using var stream = await file.OpenAsync(FileAccessMode.ReadWrite);
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, (uint)width, (uint)height, 96, 96, pixels);
        await encoder.FlushAsync();
        return pixels;
    }

    private static void VerifyLightCards(UsageDashboard dashboard, FrameworkElement viewport, byte[] pixels, int width, int height)
    {
        foreach (string name in new[] { "Summary", "Heatmap", "Trend" })
        {
            if (dashboard.FindName(name) is not UserControl { Content: FrameworkElement card } ||
                card.ActualWidth < 32 || card.ActualHeight < 16)
                throw new InvalidOperationException($"无法定位卡片 {name} 的背景。");

            // Sample the middle of the 16-DIP top padding, clear of content and rounded corners.
            var point = card.TransformToVisual(viewport).TransformPoint(new Point(card.ActualWidth / 2, 8));
            // RenderAsync targets the viewport at the checked PNG dimensions in SaveAsync.
            double x = point.X * width / viewport.ActualWidth;
            double y = point.Y * height / viewport.ActualHeight;
            if (!(x >= 0 && x < width && y >= 0 && y < height))
                throw new InvalidOperationException($"卡片 {name} 的背景采样点超出截图。");

            int pixelX = (int)x;
            int pixelY = (int)y;
            int offset = (pixelY * width + pixelX) * 4;
            byte blue = pixels[offset];
            byte green = pixels[offset + 1];
            byte red = pixels[offset + 2];
            byte alpha = pixels[offset + 3];
            // Keep the tolerance below the difference from the #FAFAF8 page background.
            if (red < 252 || green < 252 || blue < 252 || alpha != 255)
                throw new InvalidOperationException($"卡片 {name} 背景应为不透明白色，截图坐标 ({pixelX}, {pixelY}) 为 #{red:X2}{green:X2}{blue:X2}，Alpha {alpha}。");
        }
    }

    private static UsageReport CreateReport(UsageRange range, UsageCalendarSpan span, Fixture fixture)
    {
        var now = new DateTimeOffset(2024, 3, 1, 14, 37, 23, TimeSpan.FromHours(8));
        var today = DateOnly.FromDateTime(now.DateTime);
        bool hourly = range == UsageRange.Last24Hours;
        bool unknown = fixture == Fixture.Unknown;
        bool partial = fixture == Fixture.Partial;
        UsageMeasurementScope? scope = unknown ? null : partial ? UsageMeasurementScope.Observed : UsageMeasurementScope.Window;
        long measuredAt = now.ToUnixTimeSeconds();
        long start = hourly ? measuredAt - 86_400
            : new DateTimeOffset(now.Date.AddDays(-29), now.Offset).ToUnixTimeSeconds();
        long end = hourly ? measuredAt - 1 : measuredAt;
        int calendarDays = span == UsageCalendarSpan.Year ? 365 + ((int)today.DayOfWeek + 6) % 7 : 30;
        var calendar = Enumerable.Range(0, calendarDays).Reverse().Select(age =>
        {
            var date = today.AddDays(-age);
            if (unknown || (partial && age % 7 == 3)) return new UsageDay(date, null, null, null);
            int weight = fixture == Fixture.Zero || age % 6 == 2 ? 0 : 12 + age * 17 % 70;
            if (partial && age == 4) weight *= 25;
            return new UsageDay(date, weight * 123L, weight * 79_421_470L, weight * 0.3472m);
        }).ToArray();

        long firstHour = start - start % 3600;
        UsageHour[] hours = hourly ? Enumerable.Range(0, (int)((end - firstHour) / 3600) + 1).Select(index =>
        {
            long hour = firstHour + index * 3600L;
            int weight = fixture == Fixture.Zero || index % 6 == 2 ? 0 : 1 + index * 7 % 18;
            decimal cost = weight > 0 && index == 24 ? 0.0000004m : weight * 0.0197m;
            return new UsageHour(Math.Max(hour, start), Math.Min(hour + 3599, end),
                unknown ? null : weight * 3L, unknown ? null : weight * 18_231L, unknown ? null : cost, scope);
        }).ToArray() : [];
        var daily = hourly ? hours.GroupBy(hour => DateOnly.FromDateTime(
                DateTimeOffset.FromUnixTimeSeconds(hour.StartTimestamp).ToOffset(now.Offset).DateTime))
            .Select(day => new UsageDay(day.Key, unknown ? null : day.Sum(hour => hour.Calls),
                unknown ? null : day.Sum(hour => hour.Tokens), unknown ? null : day.Sum(hour => hour.Cost))).ToArray()
            : calendar.TakeLast(30).ToArray();

        long calls = daily.Sum(day => day.Calls) ?? 0;
        long tokens = daily.Sum(day => day.Tokens) ?? 0;
        decimal amount = daily.Sum(day => day.Cost) ?? 0m;
        UsageModel[] models = calls > 0
            ? [new("qa-synthetic-long-context-preview-with-revision-and-build-2024-03-01", calls - calls / 3, tokens - tokens / 3, amount * 0.7m),
                new("qa-synthetic-small", calls / 3, tokens / 3, amount * 0.3m)]
            : [];

        return new UsageReport(AccountId: 1, Range: range, StartTimestamp: start, EndTimestamp: end,
            Calls: unknown ? null : calls, Tokens: unknown ? null : tokens, Cost: unknown ? null : amount,
            CacheRate: unknown ? null : fixture == Fixture.Zero ? 0m : 37.425m, Daily: daily, Calendar: calendar,
            Hourly: hours, Models: models, UpdatedAt: now, IsStale: partial, SummaryIsPartial: partial,
            CostScope: scope, CallsScope: scope, TokensScope: scope, ModelScope: models.Length > 0 ? scope : null,
            CacheIsSampled: partial);
    }
}

public sealed partial class MainWindow
{
    internal static async Task CaptureConnectionCenterAsync(StorageFolder output)
    {
        var lastDay = new DateOnly(2026, 12, 10);
        decimal[] costs = [5.84m, 1.60m, 4.00m, 6.72m, 2.64m, 3.20m, 1.80m];
        var daily = costs.Select((cost, index) => new UsageDay(lastDay.AddDays(index - 6), 12 + index, 12_000 * (index + 1), cost))
            .ToArray();
        var fixture = new ConfigurationDesktop
        {
            CenterHome = new HomeView("演示账户", "$62.40", new(true, "其他服务"), new(true, "蜂桥", UsingBeeBridge: true), new(false, "未安装"), false),
            CenterOverview = new UsageView("$25.80", null, daily, "已同步 · 2026年12月10日 17:20")
        };
        var window = new MainWindow(fixture, () => { });
        var shell = window.Shell;
        var scroll = window.PageScroll;
        var timeout = TimeSpan.FromSeconds(10);
        const double tolerance = 1;

        try
        {
            // Keep the real window and constrain its layout in DIPs independently of the monitor.
            var host = new Viewbox { StretchDirection = StretchDirection.DownOnly };
            window.Content = host;
            shell.Width = 390;
            shell.Height = 720;
            shell.RequestedTheme = ElementTheme.Light;
            host.Child = shell;
            window.Activate();
            await window.loaded.Task.WaitAsync(timeout);
            window.Initialize();

            (int Width, int Height)[] sizes = [(390, 720), (940, 760), (1060, 720), (1292, 873), (1920, 1080)];
            foreach (var (width, height) in sizes)
                await CaptureAsync("connection-center", width, height);
            await CaptureAsync("connection-center-resized", 390, 720);

            var partial = daily.Select((day, index) => index is 1 or 5
                ? day with { Calls = null, Tokens = null, Cost = null } : day).ToArray();
            fixture.CenterOverview = new UsageView("$21.00", "已记录小计", partial, "上次同步 · 2026年12月10日 17:20");
            shell.RequestedTheme = ElementTheme.Dark;
            window.RenderOverview(fixture.CenterOverview);
            await CaptureAsync("connection-center-dark-partial", 1292, 873);
            shell.RequestedTheme = ElementTheme.Light;

            window.DisconnectClicked(window, new RoutedEventArgs());
            var dialog = window.activeDialog ?? throw new InvalidOperationException("未打开断开账户确认弹窗。");
            await App.WaitForFramesAsync();
            InvokeButton(CommandButton(dialog, "PrimaryButton"));
            await window.operationTask.WaitAsync(timeout);
            if (fixture.CenterHome is not { Account: null } || window.Balance.Text != "—" || window.WeekAmount.Text != "—" ||
                window.SpendBars.Children.Count != 0 || window.TodayAmount.Text.Length != 0 || window.SyncText.Text.Length != 0)
                throw new InvalidOperationException("断开账户后应清除钱包余额和近七天消费。");
            await CaptureAsync("connection-center-disconnected", 390, 720);

            fixture.CenterHome = fixture.CenterHome with { Claude = new(false, "未安装") };
            window.home = await fixture.ReadHomeAsync(CancellationToken.None);
            window.RenderHome();
            await CaptureAsync("connection-center-not-installed", 940, 760);
            await CaptureAsync("connection-center-not-installed", 390, 720);
        }
        finally
        {
            window.CancelOperation();
            window.activeDialog?.Hide();
            window.Close();
        }

        async Task CaptureAsync(string name, int width, int height)
        {
            string file = $"{name}-{width}x{height}";
            try
            {
                shell.Width = width;
                shell.Height = height;
                shell.UpdateLayout();
                await App.WaitForFramesAsync();
                await ScrollToAsync(0);
                if (Math.Abs(shell.ActualWidth - width) > 0.5 || Math.Abs(shell.ActualHeight - height) > 0.5 ||
                    window.HomePage.Visibility != Visibility.Visible || scroll.ViewportWidth <= 0 || scroll.ViewportHeight <= 0)
                    throw new InvalidOperationException($"连接中心布局与指定的 {width} × {height} DIP 视口不符。");
                await App.SaveAsync(shell, output, file, width, height);

                var viewport = new Rect(0, 0, scroll.ViewportWidth, scroll.ViewportHeight);
                var codex = await VerifyActionAsync(window.CodexOpen, viewport);
                var claude = await VerifyActionAsync(window.ClaudeOpen, viewport);
                if (codex.Bottom > claude.Top + tolerance)
                    throw new InvalidOperationException("Claude 工具行应位于 Codex 下方。");
                VerifyToolRow(await VerifyActionAsync(window.CodexManage, viewport), codex);
                VerifyToolRow(await VerifyActionAsync(window.ClaudeManage, viewport), claude);
                var buddy = await VerifyActionAsync(window.WorkBuddyOpen, viewport, allowScroll: true);
                VerifyToolRow(await VerifyActionAsync(window.WorkBuddyManage, viewport, allowScroll: true), buddy);
                await ScrollToAsync(0);

                if (window.SignedIn)
                {
                    if (window.Balance.Text != fixture.CenterHome!.Balance || window.WeekAmount.Text != fixture.CenterOverview!.Amount)
                        throw new InvalidOperationException("连接中心未显示合成账户的金额。");
                    VerifyAccountCards(viewport.Width, width);
                    await VerifyActionAsync(window.ViewUsageButton, viewport, allowScroll: true);
                }
                else
                {
                    await VerifyActionAsync(window.ConnectButton, viewport, allowScroll: true);
                }

                if (scroll.ScrollableHeight > tolerance)
                {
                    await ScrollToAsync(scroll.ScrollableHeight);
                    await App.SaveAsync(shell, output, $"{file}-bottom", width, height);
                }
            }
            catch (Exception error)
            {
                throw new InvalidOperationException($"连接中心验收失败（{file}）。", error);
            }
        }

        async Task ScrollToAsync(double offset)
        {
            if (Math.Abs(scroll.VerticalOffset - offset) <= tolerance) return;
            scroll.ChangeView(null, offset, null, disableAnimation: true);
            await App.WaitForFramesAsync();
            if (Math.Abs(scroll.VerticalOffset - offset) > tolerance)
                throw new InvalidOperationException($"连接中心未滚动至 {offset:F1} DIP。");
        }

        async Task<Rect> VerifyActionAsync(Control action, Rect viewport, bool allowScroll = false)
        {
            if (action.Visibility != Visibility.Visible || !action.IsEnabled || !action.IsHitTestVisible)
                throw new InvalidOperationException($"连接中心入口 {action.Name} 应可点击。");
            var bounds = Bounds(action);
            if (allowScroll && !Fits(bounds, viewport))
            {
                action.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
                await App.WaitForFramesAsync();
                bounds = Bounds(action);
            }
            if (!Fits(bounds, viewport))
                throw new InvalidOperationException($"连接中心入口 {action.Name} 超出视口，位置 {bounds}，视口 {viewport}。");
            return bounds;
        }

        void VerifyToolRow(Rect manage, Rect open)
        {
            if (manage.Right > open.Left + tolerance || manage.Bottom <= open.Top || open.Bottom <= manage.Top)
                throw new InvalidOperationException("工具行的配置与打开入口相互遮挡或排列错误。");
        }

        void VerifyAccountCards(double viewportWidth, int width)
        {
            var wallet = Bounds(window.WalletCard);
            var spend = Bounds(window.SpendCard);
            bool inWidth = Math.Min(wallet.Left, spend.Left) >= -tolerance &&
                Math.Max(wallet.Right, spend.Right) <= viewportWidth + tolerance &&
                wallet.Width > 0 && spend.Width > 0 && wallet.Height > 0 && spend.Height > 0;
            bool stacked = spend.Top >= wallet.Bottom - tolerance && Math.Abs(spend.Left - wallet.Left) <= tolerance;
            bool sideBySide = spend.Left >= wallet.Right - tolerance && Math.Abs(spend.Top - wallet.Top) <= tolerance;
            if (!inWidth || !(stacked || sideBySide) || (width == 390 && !stacked) || (width >= 1292 && !sideBySide))
                throw new InvalidOperationException($"账户双卡布局错误，余额 {wallet}，消费 {spend}。");
        }

        Rect Bounds(FrameworkElement element) => element.TransformToVisual(scroll)
            .TransformBounds(new Rect(0, 0, element.ActualWidth, element.ActualHeight));

        bool Fits(Rect bounds, Rect viewport) => bounds.Width > 0 && bounds.Height > 0 &&
            bounds.Left >= viewport.Left - tolerance && bounds.Right <= viewport.Right + tolerance &&
            bounds.Top >= viewport.Top - tolerance && bounds.Bottom <= viewport.Bottom + tolerance;
    }

    internal static async Task VerifyConfigurationAsync()
    {
        var fixture = new ConfigurationDesktop();
        var window = new MainWindow(fixture, () => { });
        var timeout = TimeSpan.FromSeconds(10);
        try
        {
            window.Activate();
            await window.loaded.Task.WaitAsync(timeout);
            var selection = window.ChooseConfigurationAsync(DesktopTool.Codex, false, null, CancellationToken.None);
            var dialog = window.activeDialog ?? throw new InvalidOperationException("配置弹窗未打开。");
            var panel = (StackPanel)((ScrollViewer)dialog.Content).Content;
            var keys = panel.Children.OfType<ComboBox>().Single(box => Equals(box.Header, "API Key"));
            var models = panel.Children.OfType<ComboBox>().Single(box => Equals(box.Header, "模型"));
            await VerifySelectionAsync(0, 42);

            // Inspect the live template after WinUI has applied its default-button visual state.
            var commands = DialogCommands(dialog);
            var primary = commands.Children.OfType<Button>().Single(button => button.Name == "PrimaryButton");
            var cancel = commands.Children.OfType<Button>().Single(button => button.Name == "CloseButton");
            if (dialog.DefaultButton != ContentDialogButton.None || !Equals(cancel.Content, "取消") ||
                !MatchesBackground(primary, "AccentButtonBackground") || !MatchesBackground(cancel, "ButtonBackground"))
                throw new InvalidOperationException("确认应使用强调色，取消应使用普通色，回车无默认操作。");

            models.SelectedIndex = 1;
            if (models.SelectedItem is not ModelOption { Id: "fixture-42" })
                throw new InvalidOperationException("无法手动选择模型。");
            keys.SelectedIndex = 1;
            await VerifySelectionAsync(1, 17);
            if (!fixture.Requests.SequenceEqual([42L, 17L]))
                throw new InvalidOperationException("每次选中 API Key 应只读取一次对应目录。");

            InvokeButton(cancel);
            if (await selection.WaitAsync(timeout) is not null || window.activeDialog is not null)
                throw new InvalidOperationException("取消后应关闭弹窗并放弃配置。");
            await window.VerifyClaudeGuideAsync(fixture, timeout);
            await window.VerifyWorkConfigurationAsync(fixture, timeout);

            async Task VerifySelectionAsync(int index, long id)
            {
                using var deadline = new CancellationTokenSource(timeout);
                do
                {
                    if (deadline.IsCancellationRequested) throw new TimeoutException($"未加载 API Key {id} 的模型目录。");
                    await App.WaitForFramesAsync();
                } while (!models.IsEnabled || models.Items.Count != 2 ||
                    models.Items[1] is not ModelOption item || item.Id != $"fixture-{id}");
                if (!keys.IsEnabled || keys.SelectedIndex != index || keys.SelectedItem is not KeyChoice key || key.Id != id ||
                    models.SelectedIndex != 0 || models.SelectedItem is not ModelOption { Id: null, IsManual: false } ||
                    !dialog.IsPrimaryButtonEnabled)
                    throw new InvalidOperationException($"API Key {id} 或默认模型选择错误。");
            }
        }
        finally
        {
            window.CancelOperation();
            window.activeDialog?.Hide();
            window.Close();
        }
    }

    private async Task VerifyWorkConfigurationAsync(ConfigurationDesktop fixture, TimeSpan timeout)
    {
        var workspace = new WorkspaceMembership("bb01311f-3825-4f53-bc64-11803cf19a58", "合成企业", "member",
            "bb01311f-3825-4f53-bc64-11803cf19a59", "101", "1");
        var first = new WorkspaceKey("11111111-2222-4333-8444-555555555555", "研发", "auto", "****1111", true, new string('a', 32));
        var second = first with { Uuid = "11111111-2222-4333-8444-555555555556", Name = "测试" };
        fixture.CenterHome = new("合成账户", "$0.00", new(true, "原蜂桥配置"), new(false, "未安装"),
            new(true, "官方默认", SupportsModelEdit: true, WorkBuddy: new([], new HashSet<string> { "manual" })), false, AccountId: 21);
        fixture.Workspaces = new("21", true, [workspace]);
        home = fixture.CenterHome;
        workspaceDirectory = fixture.Workspaces;
        workspaceOwner = 21;
        SetVisibleWorkspace(workspace, null);
        if (!TraySetupLabel(DesktopTool.WorkBuddy).Contains("个人 API Key", StringComparison.Ordinal) ||
            !TraySetupLabel(DesktopTool.Codex).Contains("工作 Key", StringComparison.Ordinal) ||
            !TraySetupLabel(DesktopTool.Claude).Contains("工作 Key", StringComparison.Ordinal))
            throw new InvalidOperationException("企业空间中仅 Codex 和 Claude Desktop 可改用工作 Key。");

        var workBuddy = SetupAsync(DesktopTool.WorkBuddy);
        var buddyDialog = await WaitForDialogAsync("配置 WorkBuddy");
        var buddyPanel = (StackPanel)((ScrollViewer)buddyDialog.Content).Content;
        var models = buddyPanel.Children.OfType<Expander>().Single();
        var personal = buddyPanel.Children.OfType<CheckBox>().Single();
        using (var deadline = new CancellationTokenSource(timeout))
        {
            while (models.Visibility != Visibility.Visible && !deadline.IsCancellationRequested)
                await App.WaitForFramesAsync();
        }
        if (!buddyDialog.IsPrimaryButtonEnabled || models.IsExpanded || personal.IsChecked != true ||
            models.Header is not TextBlock { Text: "模型列表 · 已选 2 / 2" })
            throw new InvalidOperationException("WorkBuddy 应默认收起列表、全选可用模型并勾选个人版。");
        models.IsExpanded = true;
        var list = ((StackPanel)models.Content).Children.OfType<ScrollViewer>().Single();
        var rows = ((StackPanel)list.Content).Children.OfType<Grid>().ToArray();
        if (rows.Length != 3 || rows.Take(2).SelectMany(row => row.Children.OfType<CheckBox>()).Count(box => box.IsChecked == true) != 4 ||
            rows[2].Children.OfType<CheckBox>().Single() is not { IsEnabled: false, IsChecked: false })
            throw new InvalidOperationException("WorkBuddy 应同时开启工具调用，并跳过手动添加的同名模型。");
        InvokeButton(CommandButton(buddyDialog, "CloseButton"));
        await workBuddy.WaitAsync(timeout);
        if (fixture.WorkPreviews != 0 || fixture.WorkKeyReads != 0 || fixture.WorkKeyRequests != 0)
            throw new InvalidOperationException("配置 WorkBuddy 时不得读取或申请工作 Key。");

        var single = ChooseWorkKeyAsync(DesktopTool.Codex, workspace, [first], CancellationToken.None);
        var dialog = await WaitForDialogAsync("为 Codex 选择工作 Key");
        if (Picker(dialog).SelectedIndex != 0 || !dialog.IsPrimaryButtonEnabled)
            throw new InvalidOperationException("唯一工作 Key 应预选。");
        InvokeButton(CommandButton(dialog, "CloseButton"));
        if (await single.WaitAsync(timeout) is not null) throw new InvalidOperationException("取消后应放弃所选工作 Key。");

        var multiple = ChooseWorkKeyAsync(DesktopTool.Codex, workspace, [first, second], CancellationToken.None);
        dialog = await WaitForDialogAsync("为 Codex 选择工作 Key");
        var picker = Picker(dialog);
        if (picker.SelectedIndex != -1 || dialog.IsPrimaryButtonEnabled)
            throw new InvalidOperationException("有多把工作 Key 时应等待显式选择。");
        picker.SelectedIndex = 1;
        await App.WaitForFramesAsync();
        if (!dialog.IsPrimaryButtonEnabled) throw new InvalidOperationException("选中后应允许继续。");
        InvokeButton(CommandButton(dialog, "PrimaryButton"));
        if (await multiple.WaitAsync(timeout) != second) throw new InvalidOperationException("应采用用户所选的工作 Key。");

        fixture.WorkKeyList = new([], "eligible", "auto");
        fixture.WorkPreviewError = new InvalidOperationException("Codex 工作配置预检未通过（合成错误）。");
        await SetupWorkAsync(DesktopTool.Codex, workspace).WaitAsync(timeout);
        if (fixture.WorkPreviews != 1 || fixture.WorkKeyReads != 0 || fixture.WorkKeyRequests != 0 || activeDialog is not null)
            throw new InvalidOperationException("预检拒绝时不得发起默认工作 Key 授权。");

        fixture.WorkPreviewError = null;
        var paused = SetupWorkAsync(DesktopTool.Codex, workspace);
        dialog = await WaitForDialogAsync("给 Codex 使用工作 Key");
        var description = ((TextBlock)((ScrollViewer)dialog.Content).Content).Text;
        if (!description.Contains("默认工作 Key", StringComparison.Ordinal) || !description.Contains("auto 分组", StringComparison.Ordinal) ||
            !description.Contains("保留原有 beebridge", StringComparison.Ordinal) ||
            !description.Contains("合成企业 · 工作钱包", StringComparison.Ordinal) ||
            !Equals(dialog.PrimaryButtonText, "在浏览器确认创建") || fixture.WorkKeyRequests != 0)
            throw new InvalidOperationException("授权前应列出要创建的工作 Key、原配置和计费归属。");
        InvokeButton(CommandButton(dialog, "CloseButton"));
        await paused.WaitAsync(timeout);
        if (fixture.WorkKeyRequests != 0) throw new InvalidOperationException("授权前取消不得创建工作 Key。");

        var pending = SetupWorkAsync(DesktopTool.Codex, workspace);
        dialog = await WaitForDialogAsync("给 Codex 使用工作 Key");
        InvokeButton(CommandButton(dialog, "PrimaryButton"));
        await pending.WaitAsync(timeout);
        if (fixture.WorkKeyRequests != 1 || fixture.WorkKeyReads != 2 ||
            !Feedback.Message.Contains("请稍后重新读取工作 Key", StringComparison.Ordinal))
            throw new InvalidOperationException("同步中只应提示稍后读取工作 Key。");

        fixture.WorkKeyError = WorkspaceErrorCode.TargetChanged;
        var changed = SetupWorkAsync(DesktopTool.Codex, workspace);
        dialog = await WaitForDialogAsync("给 Codex 使用工作 Key");
        InvokeButton(CommandButton(dialog, "PrimaryButton"));
        await changed.WaitAsync(timeout);
        if (fixture.WorkKeyRequests != 2 || fixture.WorkKeyReads != 4 ||
            !Feedback.Message.Contains("已重新读取，请重新选择", StringComparison.Ordinal))
            throw new InvalidOperationException("工作 Key 变化后应只读取新列表并等待用户选择。");

        using var lifetime = new CancellationTokenSource();
        var display = ShowWorkSecretDialogAsync(() => ConfigurationDesktop.SyntheticKey, lifetime.Token, CancellationToken.None);
        dialog = await WaitForDialogAsync("所选工作 Key");
        var keyText = RevealedText(dialog);
        if (keyText.Text != ConfigurationDesktop.SyntheticKey) throw new InvalidOperationException("短时窗口应显示合成 Key。");
        await Task.Run(lifetime.Cancel);
        if (await display.WaitAsync(timeout) || keyText.Text.Length != 0 || activeDialog is not null)
            throw new InvalidOperationException("后台授权结束后应清空文本并关闭短时窗口。");

        var interrupted = RunOperationAsync(token => ShowWorkSecretDialogAsync(() => ConfigurationDesktop.SyntheticKey, CancellationToken.None, token));
        dialog = await WaitForDialogAsync("所选工作 Key");
        keyText = RevealedText(dialog);
        SwitchWorkspace(null);
        await interrupted.WaitAsync(timeout);
        await Task.WhenAll(refreshes.ToArray()).WaitAsync(timeout);
        if (keyText.Text.Length != 0 || activeDialog is not null || visibleWorkspace is not null)
            throw new InvalidOperationException("切换空间时应先清空并关闭短时窗口。");

        async Task<ContentDialog> WaitForDialogAsync(string title)
        {
            using var deadline = new CancellationTokenSource(timeout);
            while (!deadline.IsCancellationRequested)
            {
                await App.WaitForFramesAsync();
                if (activeDialog is { Content: ScrollViewer { IsLoaded: true, ActualWidth: > 0 } } current && Equals(current.Title, title))
                    return current;
            }
            throw new TimeoutException($"未打开弹窗「{title}」。");
        }

        static ComboBox Picker(ContentDialog dialog) => ((StackPanel)((ScrollViewer)dialog.Content).Content).Children.OfType<ComboBox>().Single();
        static TextBlock RevealedText(ContentDialog dialog) => ((StackPanel)((ScrollViewer)dialog.Content).Content).Children.OfType<TextBlock>().Last();
    }

    private async Task VerifyClaudeGuideAsync(ConfigurationDesktop fixture, TimeSpan timeout)
    {
        double scale = TrayIcon.WindowScale(Handle);
        AppWindow.Resize(new Windows.Graphics.SizeInt32((int)(400 * scale), (int)(360 * scale)));
        await App.WaitForFramesAsync();
        home = await fixture.ReadHomeAsync(CancellationToken.None);
        string instructions = string.Concat(Enumerable.Repeat("选择合成配置，应用变更，再重新启动 Claude。\n\n", 20));
        var guide = new ClaudeGuide(instructions, new Uri("https://example.invalid/claude-guide"));
        const string importTitle = "Claude 配置步骤";
        const string restoreTitle = "切回 Claude 原配置";
        const string applyLabel = "我已在 Claude 中应用";
        const string restoreLabel = "我已切回原配置并重启";
        fixture.ImportGuide = guide with { ActionLabel = applyLabel, Advance = () => fixture.ImportGuide = guide };
        fixture.RestoreGuide = guide with { ActionLabel = restoreLabel, Advance = () => fixture.RestoreGuide = guide };

        var import = RunOperationAsync(token => ShowClaudeGuideAsync(false, token, new KeyChoice(42, "合成 A")));
        var dialog = await WaitForDialogAsync(importTitle);
        var (advance, open, _) = VerifyFooter(dialog, applyLabel);
        var scroll = (ScrollViewer)dialog.Content;
        if (scroll.ScrollableHeight <= 0)
            throw new InvalidOperationException("窄窗口内的长向导正文应能滚动。");

        var openCompletion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.OpenResult = openCompletion.Task;
        InvokeButton(open);
        await App.WaitForFramesAsync();
        if (open.IsEnabled || !advance.IsEnabled || fixture.OpenAttempts != 1 || !ReferenceEquals(activeDialog, dialog))
            throw new InvalidOperationException("Claude 启动期间应防止重复打开，并保留向导。");

        const string openError = "Claude 暂时无法打开（合成错误）。";
        openCompletion.SetException(new InvalidOperationException(openError));
        await App.WaitForFramesAsync();
        var panel = (StackPanel)scroll.Content;
        if (!open.IsEnabled || !panel.Children.OfType<TextBlock>().Any(text => text.Text == openError && text.Visibility == Visibility.Visible))
            throw new InvalidOperationException("启动失败后应显示错误并允许重试。");

        fixture.OpenResult = Task.CompletedTask;
        InvokeButton(open);
        await App.WaitForFramesAsync();
        if (fixture.OpenAttempts != 2 || !ReferenceEquals(activeDialog, dialog))
            throw new InvalidOperationException("启动成功后应保留向导。");

        var reveal = panel.Children.OfType<Button>().Single(button => Equals(button.Content, "短时显示所选 API Key"));
        reveal.StartBringIntoView();
        await App.WaitForFramesAsync();
        InvokeButton(reveal);
        var secret = await WaitForDialogAsync("所选 API Key");
        var keyText = ((StackPanel)((ScrollViewer)secret.Content).Content).Children.OfType<TextBlock>().Last();
        if (keyText.Text != ConfigurationDesktop.SyntheticKey)
            throw new InvalidOperationException("短时显示弹窗应读取所选的合成 API Key。");
        InvokeButton(CommandButton(secret, "CloseButton"));
        dialog = await WaitForDialogAsync(importTitle);
        if (!string.IsNullOrEmpty(keyText.Text))
            throw new InvalidOperationException("关闭短时显示弹窗后应清空 API Key。");

        InvokeButton(VerifyFooter(dialog, applyLabel).Primary);
        await App.WaitForFramesAsync();
        if (!ReferenceEquals(activeDialog, dialog))
            throw new InvalidOperationException("推进配置步骤时应在当前弹窗更新向导。");
        InvokeButton(VerifyFooter(dialog, null).Close);
        await import.WaitAsync(timeout);

        var restore = RestoreAsync(DesktopTool.Claude);
        dialog = await WaitForDialogAsync(restoreTitle);
        InvokeButton(VerifyFooter(dialog, restoreLabel).Close);
        await restore.WaitAsync(timeout);
        if (fixture.RestoreGuide?.ActionLabel != restoreLabel)
            throw new InvalidOperationException("关闭恢复向导不应推进恢复步骤。");

        fixture.ClaudeInstalled = false;
        home = await fixture.ReadHomeAsync(CancellationToken.None);
        restore = RestoreAsync(DesktopTool.Claude);
        dialog = await WaitForDialogAsync(restoreTitle);
        InvokeButton(VerifyFooter(dialog, restoreLabel, "下载安装 Claude").Open);
        var install = await WaitForDialogAsync("安装 Claude");
        InvokeButton(CommandButton(install, "CloseButton"));
        await restore.WaitAsync(timeout);
        if (activeDialog is not null || Feedback.IsOpen || fixture.OpenAttempts != 2 || fixture.RestoreGuide?.ActionLabel != restoreLabel)
            throw new InvalidOperationException("取消安装应结束操作并保留当前恢复步骤。");

        async Task<ContentDialog> WaitForDialogAsync(string title)
        {
            using var deadline = new CancellationTokenSource(timeout);
            while (!deadline.IsCancellationRequested)
            {
                await App.WaitForFramesAsync();
                if (activeDialog is { Content: ScrollViewer { IsLoaded: true, ActualWidth: > 0 } } current &&
                    Equals(current.Title, title)) return current;
            }
            throw new TimeoutException($"未打开弹窗「{title}」。");
        }

        static (Button Primary, Button Open, Button Close) VerifyFooter(ContentDialog dialog, string? step, string openLabel = "打开 Claude")
        {
            var primary = CommandButton(dialog, "PrimaryButton");
            var secondary = CommandButton(dialog, "SecondaryButton");
            var close = CommandButton(dialog, "CloseButton");
            if (dialog.DefaultButton != ContentDialogButton.None || !Equals(primary.Content, step ?? openLabel) || !Equals(close.Content, "关闭") ||
                secondary.Visibility != VisibilityFor(step is not null) ||
                !MatchesBackground(primary, "AccentButtonBackground") || !MatchesBackground(close, "ButtonBackground") ||
                (step is not null && (!Equals(secondary.Content, openLabel) || !MatchesBackground(secondary, "ButtonBackground"))))
                throw new InvalidOperationException($"「{dialog.Title}」的底栏按钮或强调色错误。");

            double right = 0;
            var size = dialog.XamlRoot.Size;
            foreach (var button in new[] { primary, secondary, close }.Where(button => button.Visibility == Visibility.Visible))
            {
                var bounds = button.TransformToVisual(null).TransformBounds(new Rect(0, 0, button.ActualWidth, button.ActualHeight));
                if (Grid.GetRow(button) != Grid.GetRow(close) || bounds.X < right - 1 || bounds.Y < -1 || bounds.Right > size.Width + 1 ||
                    bounds.Bottom > size.Height + 1 || bounds.Height <= 0)
                    throw new InvalidOperationException($"「{dialog.Title}」的「{button.Content}」按钮超出可视区域。");
                right = bounds.Right;
            }
            return (primary, step is null ? primary : secondary, close);
        }
    }

    private static Grid DialogCommands(ContentDialog dialog)
    {
        DependencyObject parent = (ScrollViewer)dialog.Content;
        while (parent is not Grid { Name: "DialogSpace" })
            parent = VisualTreeHelper.GetParent(parent) ?? throw new InvalidOperationException("找不到弹窗模板。");
        return ((Grid)parent).Children.OfType<Grid>().Single(grid => grid.Name == "CommandSpace");
    }

    private static Button CommandButton(ContentDialog dialog, string name) =>
        DialogCommands(dialog).Children.OfType<Button>().Single(button => button.Name == name);

    private static void InvokeButton(Button button)
    {
        var peer = new ButtonAutomationPeer(button);
        ((IInvokeProvider)peer.GetPattern(PatternInterface.Invoke)).Invoke();
    }

    private static bool MatchesBackground(Button button, string resource) =>
        button.IsEnabled && button.ActualWidth > 0 && button.Background is SolidColorBrush actual &&
        Application.Current.Resources[resource] is SolidColorBrush expected && actual.Color.Equals(expected.Color);

    private sealed class ConfigurationDesktop : IWindowsDesktop
    {
        public const string SyntheticKey = "sk-synthetic-fixture-claude";
        public List<long> Requests { get; } = [];
        public ClaudeGuide? ImportGuide { get; set; }
        public ClaudeGuide? RestoreGuide { get; set; }
        public bool ClaudeInstalled { get; set; } = true;
        public Task OpenResult { get; set; } = Task.CompletedTask;
        public int OpenAttempts { get; private set; }
        public HomeView? CenterHome { get; set; }
        public UsageView? CenterOverview { get; set; }
        public WorkspaceDirectory? Workspaces { get; set; }
        public WorkspaceKeyList WorkKeyList { get; set; } = new([], null, null);
        public Exception? WorkPreviewError { get; set; }
        public WorkspaceErrorCode WorkKeyError { get; set; } = WorkspaceErrorCode.CachePending;
        public int WorkKeyReads { get; private set; }
        public int WorkPreviews { get; private set; }
        public int WorkKeyRequests { get; private set; }

        public Task<WorkspaceDirectory> ReadWorkspacesAsync(CancellationToken token) => Workspaces is { } directory
            ? Task.FromResult(directory) : throw new WorkspaceException(WorkspaceErrorCode.Unavailable);

        public Task<WorkspaceSummary> ReadWorkspaceSummaryAsync(WorkspaceMembership workspace, int days, CancellationToken token) =>
            Task.FromResult(new WorkspaceSummary("21", workspace.TenantId, workspace.MemberId, workspace.WorkUserId, workspace.Version,
                days, "0", "0", "0", "0", [], []));

        public Task<WorkspaceKeyList> ListWorkKeysAsync(WorkspaceMembership workspace, CancellationToken token)
        {
            WorkKeyReads++;
            return Task.FromResult(WorkKeyList);
        }

        public Task<WorkBindingPreview> PreviewWorkBindingAsync(WorkspaceMembership workspace, DesktopTool tool, CancellationToken token)
        {
            WorkPreviews++;
            if (WorkPreviewError is { } error) throw error;
            return Task.FromResult(new WorkBindingPreview("保留原有 beebridge 配置。", (_, _, _) => throw new NotSupportedException()));
        }

        public Task<AuthorizedWorkKey> AuthorizeWorkKeyAsync(WorkspaceMembership workspace, WorkspaceKey? key, DesktopTool tool,
            WorkKeyDelivery delivery, CancellationToken token)
        {
            if (key is not null || tool != DesktopTool.Codex || delivery != WorkKeyDelivery.Configure)
                throw new InvalidOperationException("未收到预期的默认工作 Key 申请。");
            WorkKeyRequests++;
            throw new WorkspaceException(WorkKeyError);
        }

        public async Task<IReadOnlyList<KeyChoice>> ListKeysAsync(CancellationToken token)
        {
            await Task.Yield();
            return [new(42, "合成 A"), new(17, "合成 B")];
        }

        public async Task<ModelChoices> ListModelsAsync(DesktopTool tool, long keyId, CancellationToken token)
        {
            Requests.Add(keyId);
            await Task.Yield();
            token.ThrowIfCancellationRequested();
            if (tool == DesktopTool.WorkBuddy) return new([$"fixture-{keyId}", "chat", "manual"], false);
            return new([$"fixture-{keyId}"], true);
        }

        public Task<HomeView> ReadHomeAsync(CancellationToken token) => Task.FromResult(CenterHome ??
            new HomeView("合成账户", "$0.00", new(true, "合成状态"), new(ClaudeInstalled, "合成状态"), new(false, "未安装"), false));
        public async Task<ToolCard> ReadCardAsync(DesktopTool tool)
        {
            var view = await ReadHomeAsync(CancellationToken.None);
            return tool switch
            {
                DesktopTool.Codex => view.Codex,
                DesktopTool.Claude => view.Claude,
                DesktopTool.WorkBuddy => view.WorkBuddy,
                _ => throw new ArgumentOutOfRangeException(nameof(tool))
            };
        }
        public Task ConnectAsync(CancellationToken token) => throw new NotSupportedException();
        public void Disconnect() => CenterHome = (CenterHome ?? throw new NotSupportedException()) with { Account = null };
        public Task<UsageView> ReadOverviewAsync(CancellationToken token) => Task.FromResult(CenterOverview ?? new UsageView("$0.00", null));
        public Task<UsageReport> ReadUsageAsync(UsageRange range, UsageCalendarSpan span, CancellationToken token) => throw new NotSupportedException();
        public Task OpenAsync(DesktopTool tool, Func<Task<bool>>? confirmRestart = null, CancellationToken token = default)
        {
            OpenAttempts++;
            return OpenResult.WaitAsync(token);
        }
        public Task<string> DownloadInstallerAsync(DesktopTool tool, IProgress<int> progress, CancellationToken token) =>
            Task.FromResult(@"C:\synthetic\Claude.msix");
        public Task InstallAsync(DesktopTool tool, string path) => throw new NotSupportedException();
        public void OpenConsole() => throw new NotSupportedException();
        public void SetStartAtLogin(bool enabled) => throw new NotSupportedException();
        public CodexContext ReadCodexContext() => throw new NotSupportedException();
        public void SaveCodexContext(CodexContext context) => throw new NotSupportedException();
        public void OpenCodexTerminal(CodexContext context) => throw new NotSupportedException();
        public bool ClaudeNeedsGuide(bool restore) => true;
        public ClaudeGuide GetClaudeGuide(bool restore) => (restore ? RestoreGuide : ImportGuide) ?? throw new NotSupportedException();
        public Task ExportClaudeProfileAsync(string destination, long keyId, string? model, CancellationToken token) => throw new NotSupportedException();
        public Task<string> RevealSelectedKeyAsync(long keyId, CancellationToken token) => keyId == 42
            ? Task.FromResult(SyntheticKey) : throw new NotSupportedException();
        public Task<ChangePreview> PreviewAsync(ChangeRequest request, CancellationToken token) => throw new NotSupportedException();
        public Task<ChangePreview> PreviewRestoreAsync(DesktopTool tool, CancellationToken token) => throw new NotSupportedException();
    }
}
