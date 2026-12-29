using System.Diagnostics;
using System.Text.Json;
using BeeBridge.Core;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace BeeBridge.App;

public sealed partial class MainWindow
{
    private DispatcherQueueTimer? updateClock;
    private ClientUpdateService? updateService;
    private CancellationTokenSource? updateRequest;
    private UpdateSchedule updateSchedule = new();
    private ClientRelease? availableUpdate;
    private bool checkingUpdates;
    private bool knownCurrent;
    private static string SchedulePath => Path.Combine(InstalledBuild.Root, "update-check.json");

    private void StartUpdateClock()
    {
        if (updateClock?.IsRunning == true) return;
        if (InstalledBuild.Version == null || ClientRelease.NativeArchitecture is not { } arch)
        {
            UpdateButton.Visibility = Visibility.Collapsed;
            return;
        }
        if (updateClock == null)
        {
            try
            {
                var schedule = new FileInfo(SchedulePath);
                if (schedule.Exists && schedule.Length < 4096)
                    updateSchedule = JsonSerializer.Deserialize<UpdateSchedule>(File.ReadAllText(SchedulePath)) ?? new();
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { }
            updateService = new(InstalledBuild.Channel, arch);
            updateClock = DispatcherQueue.CreateTimer();
            updateClock.Tick += async (timer, _) =>
            {
                timer.Interval = TimeSpan.FromMinutes(1);
                if (AppWindow.IsVisible && AppWindow.Presenter is not OverlappedPresenter { State: OverlappedPresenterState.Minimized })
                    await CheckUpdatesAsync(false);
            };
            _ = Task.Run(CleanUpdateHelpers);
        }
        updateClock.Interval = TimeSpan.FromSeconds(5);
        updateClock.Start();
    }

    private void StopUpdateClock()
    {
        updateClock?.Stop();
        updateRequest?.Cancel();
    }

    private void SaveSchedule()
    {
        try
        {
            Directory.CreateDirectory(InstalledBuild.Root);
            File.WriteAllText(SchedulePath, JsonSerializer.Serialize(updateSchedule));
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private void ShowUpdateStatus(string? status = null)
    {
        bool highlight = availableUpdate != null && !updateSchedule.Muted(availableUpdate.Tag, DateTimeOffset.UtcNow);
        var label = status ?? (highlight ? "发现新版本" : "检查更新");
        UpdateLabel.Text = label;
        UpdateButton.Style = (Style)Application.Current.Resources[highlight ? "AccentButtonStyle" : "SubtleButtonStyle"];
        AutomationProperties.SetName(UpdateButton, label);
        ToolTipService.SetToolTip(UpdateButton, label);
        UpdateButton.IsEnabled = !checkingUpdates && operation == null;
    }

    private async void CheckUpdatesClicked(object sender, RoutedEventArgs args) => await CheckUpdatesAsync(true);

    private async Task CheckUpdatesAsync(bool manual)
    {
        if (checkingUpdates || operation != null || stopping || updateService == null ||
            InstalledBuild.Version is not { } current) return;
        var now = DateTimeOffset.UtcNow;
        bool recentOffer = manual && availableUpdate != null && !updateSchedule.Due(now, false);
        if (!recentOffer && updateSchedule.Due(now, manual))
        {
            checkingUpdates = true;
            using var source = updateRequest = new CancellationTokenSource();
            ShowUpdateStatus(manual ? "正在检查…" : null);
            updateSchedule.LastAttempt = now;
            SaveSchedule();
            try
            {
                var candidate = await updateService.FetchAsync(source.Token);
                if (source.IsCancellationRequested || stopping) return;
                availableUpdate = candidate != null && ClientRelease.Normalize(candidate.Version) > current ? candidate : null;
                knownCurrent = candidate != null && availableUpdate == null;
            }
            catch (Exception)
            {
                availableUpdate = null;
                knownCurrent = false;
                if (updateService.RetryAfter != null)
                {
                    updateSchedule.RetryAfter = updateService.RetryAfter;
                    SaveSchedule();
                }
            }
            finally
            {
                checkingUpdates = false;
                updateRequest = null;
                if (!stopping) ShowUpdateStatus();
            }
        }
        if (stopping) return;
        ShowUpdateStatus();
        if (!manual || !AppWindow.IsVisible) return;
        if (availableUpdate is { } release)
            await RunOperationAsync(token => OfferUpdateAsync(current, release, token));
        else if (knownCurrent)
        {
            ShowUpdateStatus("已是最新版本");
            await Task.Delay(TimeSpan.FromSeconds(3));
            if (!stopping && !checkingUpdates) ShowUpdateStatus();
        }
    }

    private async Task OfferUpdateAsync(Version current, ClientRelease release, CancellationToken token)
    {
        bool automatic = release.Channel == "preview" && release.SignedManifest;
        var panel = new StackPanel { Spacing = 12 };
        panel.Children.Add(DialogText($"当前版本 {current}  →  {release.Version}（{release.Architecture}）"));
        if (release.Notes.Length != 0) panel.Children.Add(DialogText(release.Notes));
        panel.Children.Add(DialogText(automatic ? "校验通过后将退出蜂桥，安装完成后自动重新打开。" : "此版本请前往 GitHub 发行页下载并手动安装。"));
        panel.Children.Add(new HyperlinkButton { Content = "查看发行说明和安装包", NavigateUri = release.Page });
        var dialog = CreateDialog("发现新版本", panel, automatic ? "立即更新" : null);
        dialog.CloseButtonText = "稍后再说";
        if (await ShowDialogAsync(dialog, token) != ContentDialogResult.Primary || !automatic)
        {
            updateSchedule.DeferredTag = release.Tag;
            updateSchedule.DeferredUntil = DateTimeOffset.UtcNow.AddDays(1);
            SaveSchedule();
            ShowUpdateStatus();
            return;
        }

        var folder = Path.Combine(InstalledBuild.Root, "Updates", Guid.NewGuid().ToString("N"));
        bool transferred = false;
        try
        {
            SetProgress("正在校验更新清单…");
            UpdateProgress.Value = 0;
            UpdateProgress.Visibility = Visibility.Visible;
            var progressReporter = new Progress<int>(percent =>
            {
                if (operation?.Token != token || committing || token.IsCancellationRequested) return;
                UpdateProgress.Value = percent;
                SetProgress(percent == 100 ? "正在校验安装包…" : $"正在下载蜂桥更新… {percent}%");
            });
            await updateService!.DownloadAsync(release, folder, progressReporter, token);
            token.ThrowIfCancellationRequested();
            await HandOffAsync(folder, release.Version, token);
            transferred = true;
            exit();
        }
        catch (Exception) when (!token.IsCancellationRequested)
        {
            var link = new HyperlinkButton { Content = "前往 GitHub 发行页手动安装", NavigateUri = release.Page };
            await ShowDialogAsync(CreateDialog("未能完成更新，请重试或手动安装", link), token);
        }
        finally
        {
            committing = false;
            UpdateProgress.Visibility = Visibility.Collapsed;
            if (!transferred)
            {
                try { Directory.Delete(folder, true); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
            }
        }
    }

    private async Task HandOffAsync(string directory, Version version, CancellationToken token)
    {
        var helper = Path.Combine(directory, "BeeBridgeCredential.exe");
        await Task.Run(() => File.Copy(InstalledBuild.VerifiedHelper(), helper), token);
        using var locked = File.OpenRead(helper);
        var path = await Task.Run(() => InstalledBuild.VerifiedHelper(helper), token);
        using var child = Process.Start(new ProcessStartInfo(path)
        {
            WorkingDirectory = directory, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardInput = true,
            ArgumentList = { "--apply-verified-update", Environment.ProcessId.ToString(), version.ToString() }
        }) ?? throw new InvalidOperationException();
        using var input = child.StandardInput;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(60));
        if (await child.StandardOutput.ReadLineAsync(timeout.Token) != "ready") throw new InvalidDataException();
        token.ThrowIfCancellationRequested();
        committing = true;
        SetProgress("正在退出蜂桥并安装更新…");
        input.WriteLine("install");
        input.Flush();
    }

    // A running helper cannot remove its own executable on Windows.
    private static void CleanUpdateHelpers()
    {
        try
        {
            var root = new DirectoryInfo(Path.Combine(InstalledBuild.Root, "Updates"));
            if (!root.Exists || root.Attributes.HasFlag(FileAttributes.ReparsePoint)) return;
            foreach (var folder in root.EnumerateDirectories())
            {
                if (!Guid.TryParseExact(folder.Name, "N", out _) || folder.Attributes.HasFlag(FileAttributes.ReparsePoint) ||
                    folder.LastWriteTimeUtc > DateTime.UtcNow.AddDays(-1)) continue;
                File.Delete(Path.Combine(folder.FullName, "BeeBridgeCredential.exe"));
                if (!folder.EnumerateFileSystemInfos().Any()) folder.Delete();
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }
}
