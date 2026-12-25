using BeeBridge.Core;
using BeeBridge.Platform;

namespace BeeBridge.App;

internal sealed partial class WindowsDesktop : IWindowsDesktop, IDisposable
{
    private readonly DesktopApplications applications = new();
    private readonly CredentialManager vault;
    private readonly RouteTransaction routes;
    private readonly CodexPreferences preferences;
    private readonly DesktopAccountService account;
    private long accountGeneration;
    private bool restoreAccount = true;

    public WindowsDesktop()
    {
        vault = new CredentialManager(InstalledBuild.Channel);
        routes = new RouteTransaction(Path.Combine(InstalledBuild.Root, "Routes"));
        preferences = new CodexPreferences(vault);
        account = new DesktopAccountService(vault, Path.Combine(InstalledBuild.Root, "Account"),
            preview: InstalledBuild.Channel == "preview");
        InitializeTools();
    }

    public async Task<HomeView> ReadHomeAsync(CancellationToken token)
    {
        var generation = Interlocked.Read(ref accountGeneration);
        string? notice = null;
        if (restoreAccount)
        {
            restoreAccount = false;
            try { account.Restore(); }
            catch (AccountException error) { notice = error.Message; }
        }
        var tools = Task.WhenAll(ReadCardAsync(DesktopTool.Codex), ReadCardAsync(DesktopTool.Claude), ReadCardAsync(DesktopTool.WorkBuddy));
        var profile = account.Current;
        if (profile != null)
        {
            try { profile = await account.RefreshAsync(token); }
            catch (AccountException error) when (error.RequiresReconnect)
            {
                profile = null;
                notice = error.Message;
            }
            catch (AccountException error)
            {
                notice = "账户摘要为上次同步结果。" + error.Message;
            }
        }
        var cards = await tools;
        EnsureSession(generation, token);
        return new HomeView(profile?.Name, UsagePresentation.Money(profile?.BalanceUsd), cards[0], cards[1], cards[2],
            LoginStartup.Enabled(InstalledBuild.StartupName, Environment.ProcessPath!), notice, profile?.Id);
    }

    public Task ConnectAsync(CancellationToken token) => ConnectAsync(requestWorkspaces: false, token);

    public Task ConnectWithWorkspacesAsync(CancellationToken token) => ConnectAsync(requestWorkspaces: true, token);

    private async Task ConnectAsync(bool requestWorkspaces, CancellationToken token)
    {
        Interlocked.Increment(ref accountGeneration);
        restoreAccount = false;
        await account.ConnectAsync(token, requestWorkspaces);
    }

    public void Disconnect()
    {
        Interlocked.Increment(ref accountGeneration);
        restoreAccount = false;
        account.Disconnect();
    }

    public async Task<UsageView> ReadOverviewAsync(CancellationToken token)
    {
        long generation = Interlocked.Read(ref accountGeneration);
        var report = await account.GetOverviewAsync(token);
        EnsureSession(generation, token);

        string? notice = report.Cost.HasValue && report.CostScope is (UsageMeasurementScope.Observed or UsageMeasurementScope.CompleteHours)
            ? "已记录小计" : null;
        var timestamp = UsagePresentation.Timestamp(report.UpdatedAt.ToUnixTimeSeconds());
        var sync = report.IsStale ? $"用量上次同步 · {timestamp}" : $"用量已同步 · {timestamp}";
        return new UsageView(UsagePresentation.Money(report.Cost), notice, report.Daily, sync);
    }

    public async Task<UsageReport> ReadUsageAsync(UsageRange range, UsageCalendarSpan span, CancellationToken token)
    {
        long generation = Interlocked.Read(ref accountGeneration);
        var report = await account.GetUsageAsync(range, span, token);
        EnsureSession(generation, token);
        return report;
    }

    public Task OpenAsync(DesktopTool tool, Func<Task<bool>>? confirmRestart = null, CancellationToken token = default)
    {
        string? config = null;
        if (tool == DesktopTool.Codex)
        {
            try
            {
                var context = PlatformContext(preferences.Read());
                config = codex.Inspect(context).ManagedConfig;
            }
            catch (Exception error) when (error is IOException or InvalidOperationException or UnauthorizedAccessException
                or System.Text.Json.JsonException or System.ComponentModel.Win32Exception)
            {
                // An unreadable preference or recovery journal must not prevent an ordinary desktop launch.
            }
        }
        return applications.OpenAsync(tool, config, confirmRestart, token);
    }

    public Task<string> DownloadInstallerAsync(DesktopTool tool, IProgress<int> progress, CancellationToken token) =>
        DesktopApplications.DownloadInstallerAsync(tool, progress, token);
    public Task InstallAsync(DesktopTool tool, string path) => Task.Run(() => DesktopApplications.InstallAsync(tool, path));

    public void OpenConsole() => DesktopApplications.OpenWeb(new Uri("https://beeaicloud.com/dashboard/overview"));
    public void SetStartAtLogin(bool enabled) => LoginStartup.Set(InstalledBuild.StartupName, Environment.ProcessPath!, enabled);
    public CodexContext ReadCodexContext() => preferences.Read();
    public void SaveCodexContext(CodexContext context) => preferences.Save(context);
    public async Task<IReadOnlyList<KeyChoice>> ListKeysAsync(CancellationToken token) =>
        (await account.GetKeysAsync(token)).Where(k => k.Usable).Select(k => new KeyChoice(k.Id, $"{k.Name}  {k.Masked}")).ToArray();
    public async Task<ModelChoices> ListModelsAsync(DesktopTool tool, long keyId, CancellationToken token) =>
        new(await account.GetModelsAsync(keyId, tool switch
        {
            DesktopTool.Codex => ModelProtocol.Responses,
            DesktopTool.Claude => ModelProtocol.Messages,
            DesktopTool.WorkBuddy => ModelProtocol.ChatCompletions,
            _ => throw new ArgumentOutOfRangeException(nameof(tool))
        }, token), tool != DesktopTool.WorkBuddy);
    public Task<string> RevealSelectedKeyAsync(long keyId, CancellationToken token) => account.RevealKeyAsync(keyId, token);

    private void EnsureSession(long generation, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (Interlocked.Read(ref accountGeneration) != generation) throw new OperationCanceledException();
    }

    public void Dispose() => account.Dispose();
}
