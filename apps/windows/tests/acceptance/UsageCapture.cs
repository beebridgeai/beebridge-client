using System.Runtime.InteropServices;
using BeeBridge.Core;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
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
            var dashboard = new UsageDashboard { MinHeight = height };
            var viewport = new ScrollViewer
            {
                Width = width,
                Height = height,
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
            dashboard.Render(CreateReport(range, span, fixture), span);
            viewport.UpdateLayout();
            await WaitForFramesAsync();
            if (Math.Abs(dashboard.ActualWidth - width) > 0.5 || Math.Abs(viewport.ActualHeight - height) > 0.5)
                throw new InvalidOperationException("用量页布局尺寸与指定的截图尺寸不符。");

            await SaveAsync(viewport, output, file, width, height);
            if (viewport.ScrollableHeight > 1)
            {
                viewport.ChangeView(null, viewport.ScrollableHeight, null, disableAnimation: true);
                await WaitForFramesAsync();
                if (viewport.ScrollableHeight - viewport.VerticalOffset > 1)
                    throw new InvalidOperationException("用量页未滚动至底部。");
                await SaveAsync(viewport, output, $"{file}-bottom", width, height);
            }
        }
        catch (Exception error)
        {
            throw new InvalidOperationException($"截图失败（{file}）。", error);
        }
    }

    private static async Task WaitForFramesAsync()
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

    private static async Task SaveAsync(UIElement viewport, StorageFolder output, string name, int width, int height)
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
            throw new InvalidOperationException("用量页背景应覆盖整个视口。");

        var file = await output.CreateFileAsync($"{name}.png", CreationCollisionOption.ReplaceExisting);
        using var stream = await file.OpenAsync(FileAccessMode.ReadWrite);
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied, (uint)width, (uint)height, 96, 96, pixels);
        await encoder.FlushAsync();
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
