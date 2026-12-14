using System.ComponentModel;
using System.Diagnostics;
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
        account = new DesktopAccountService(vault, Path.Combine(InstalledBuild.Root, "Account"));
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
        var tools = Task.WhenAll(ReadCardAsync(DesktopTool.Codex), ReadCardAsync(DesktopTool.Claude));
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
        return new HomeView(profile?.Name, UsagePresentation.Money(profile?.BalanceUsd), cards[0], cards[1],
            LoginStartup.Enabled(InstalledBuild.StartupName, Environment.ProcessPath!), notice);
    }

    public async Task ConnectAsync(CancellationToken token)
    {
        Interlocked.Increment(ref accountGeneration);
        restoreAccount = false;
        await account.ConnectAsync(token);
    }

    public void Disconnect()
    {
        Interlocked.Increment(ref accountGeneration);
        restoreAccount = false;
        account.Disconnect();
    }

    public async Task<UsageView> ReadUsageAsync(UsagePeriod period, CancellationToken token)
    {
        long generation = Interlocked.Read(ref accountGeneration);
        var report = period switch
        {
            UsagePeriod.Week => await account.GetOverviewAsync(token),
            UsagePeriod.Today => await account.GetUsageAsync(UsageRange.Today, token),
            UsagePeriod.Yesterday => await account.GetUsageAsync(UsageRange.Yesterday, token),
            UsagePeriod.Last24Hours => await account.GetUsageAsync(UsageRange.Last24Hours, token),
            UsagePeriod.Month => await account.GetUsageAsync(UsageRange.Last30Days, UsageCalendarSpan.Month, token),
            UsagePeriod.Year => await account.GetUsageAsync(UsageRange.Last30Days, UsageCalendarSpan.Year, token),
            _ => throw new ArgumentOutOfRangeException(nameof(period))
        };
        EnsureSession(generation, token);
        return UsagePresentation.FromReport(report);
    }

    public Task OpenAsync(DesktopTool tool) => applications.OpenAsync(tool);
    public Task<string> DownloadInstallerAsync(DesktopTool tool, IProgress<int> progress, CancellationToken token) =>
        DesktopApplications.DownloadInstallerAsync(tool, progress, token);
    public Task ValidateInstallerAsync(DesktopTool tool, string path, CancellationToken token) =>
        Task.Run(() => DesktopApplications.ValidateInstaller(tool, path), token);

    public void OpenInstaller(string path)
    {
        try
        {
            using var installer = Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
        }
        catch (Win32Exception error)
        {
            throw new InvalidOperationException($"请确认 Windows 已安装“应用安装程序”，然后打开安装包 {path}。", error);
        }
    }

    public void OpenConsole() => DesktopApplications.OpenWeb(new Uri("https://beeaicloud.com/dashboard/overview"));
    public void SetStartAtLogin(bool enabled) => LoginStartup.Set(InstalledBuild.StartupName, Environment.ProcessPath!, enabled);
    public CodexContext ReadCodexContext() => preferences.Read();
    public void SaveCodexContext(CodexContext context) => preferences.Save(context);
    public async Task<IReadOnlyList<KeyChoice>> ListKeysAsync(CancellationToken token) =>
        (await account.GetKeysAsync(token)).Where(k => k.Usable).Select(k => new KeyChoice(k.Id, $"{k.Name}  {k.Masked}")).ToArray();
    public async Task<ModelChoices> ListModelsAsync(DesktopTool tool, long keyId, CancellationToken token) =>
        new(await account.GetModelsAsync(keyId, tool == DesktopTool.Codex ? ModelProtocol.Responses : ModelProtocol.Messages, token), true);
    public Task<string> RevealSelectedKeyAsync(long keyId, CancellationToken token) => account.RevealKeyAsync(keyId, token);

    private void EnsureSession(long generation, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (Interlocked.Read(ref accountGeneration) != generation) throw new OperationCanceledException();
    }

    public void Dispose() => account.Dispose();
}
