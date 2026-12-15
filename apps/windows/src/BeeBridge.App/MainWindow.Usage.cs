namespace BeeBridge.App;

public sealed partial class MainWindow
{
    private async Task LoadUsageAsync(CancellationTokenSource source)
    {
        var range = UsagePage.Range;
        var span = UsagePage.Span;
        var token = source.Token;
        var report = await desktop.ReadUsageAsync(range, span, token);
        token.ThrowIfCancellationRequested();
        if (!ReferenceEquals(source, refresh) || UsagePage.Range != range || UsagePage.Span != span) return;
        UsagePage.Render(report, span);
    }
}
