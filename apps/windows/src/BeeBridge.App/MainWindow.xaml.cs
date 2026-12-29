using BeeBridge.Core;
using BeeBridge.Platform;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.Storage.Pickers;
using WinRT.Interop;

namespace BeeBridge.App;

public sealed partial class MainWindow : Window
{
    private readonly IWindowsDesktop desktop;
    private readonly Action exit;
    private readonly TaskCompletionSource loaded = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly HashSet<Task> refreshes = [];
    private HomeView? home;
    private CancellationTokenSource? refresh;
    private CancellationTokenSource? operation;
    private Task operationTask = Task.CompletedTask;
    private ContentDialog? activeDialog;
    private string? progress;
    private bool committing;
    private bool refreshAfterOperation;
    private bool renderingSettings;
    private bool initialized;
    private bool stopping;
    private KeyChoice? claudeImportKey;

    internal MainWindow(IWindowsDesktop desktop, Action exit)
    {
        this.desktop = desktop;
        this.exit = exit;
        InitializeComponent();
        Shell.SizeChanged += (_, args) => ResizeSidebar(args.NewSize.Width);
        HomePage.SizeChanged += (_, args) =>
        {
            UpdateLabel.Visibility = VisibilityFor(args.NewSize.Width >= 475);
            if (args.NewSize.Width != args.PreviousSize.Width) ResizeHome(args.NewSize.Width);
        };
        Root.Loaded += (_, _) => loaded.TrySetResult();
        Activated += (_, args) =>
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated || stopping || home is null ||
                operation is not null || refresh is not null) return;
            TrackRefresh(RedetectToolsAsync(home));
        };
        Handle = WindowNative.GetWindowHandle(this);
        var display = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary);
        var area = display.WorkArea;
        var scale = TrayIcon.WindowScale(Handle);
        var width = Math.Min((int)(940 * scale), area.Width);
        var height = Math.Min((int)(760 * scale), area.Height);
        AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(
            area.X + (area.Width - width) / 2, area.Y + (area.Height - height) / 2, width, height), display);
        Navigation.SelectedItem = HomeNav;
        UsagePage.QueryChanged += () => Refresh();
        UsagePage.CancelRequested += CancelRefresh;
        UsagePage.ConnectRequested += ConnectClickedFromUsage;
    }

    internal nint Handle { get; }
    private bool SignedIn => home?.Account is not null;

    internal void Initialize()
    {
        if (initialized) return;
        initialized = true;
        Refresh(readHome: true);
    }

    internal void ShowWindow()
    {
        if (stopping) return;
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter)
            presenter.Restore();
        Activate();
        if (!AppWindow.IsVisible) AppWindow.Show();
        Initialize();
        StartUpdateClock();
    }

    internal void SetTrayUnavailable(bool unavailable) => TrayUnavailableNotice.IsOpen = unavailable;

    internal void HideToTray()
    {
        SetTrayUnavailable(false);
        CancelOperation();
        StopUpdateClock();
        AppWindow.Hide();
    }

    internal async Task StopAsync()
    {
        stopping = true;
        StopUpdateClock();
        updateService?.Dispose();
        CancelRefresh();
        workspaceSwitch?.Cancel();
        CancelOperation();
        await operationTask;
        await Task.WhenAll(refreshes.ToArray());
    }

    internal string ToolActionLabel(DesktopTool tool) => ToolCardFor(tool)?.Installed == false
        ? tool == DesktopTool.WorkBuddy && !CanInstallWorkBuddy ? "前往 WorkBuddy 官网" : $"下载安装 {ToolName(tool)}"
        : $"打开 {ToolName(tool)}";

    private static bool CanInstallWorkBuddy => System.Runtime.InteropServices.RuntimeInformation.OSArchitecture ==
        System.Runtime.InteropServices.Architecture.X64;

    private static string ToolName(DesktopTool tool) => tool.ToString();
    private ToolCard? ToolCardFor(DesktopTool tool) => tool switch
    {
        DesktopTool.Codex => home?.Codex, DesktopTool.Claude => home?.Claude, DesktopTool.WorkBuddy => home?.WorkBuddy,
        _ => throw new ArgumentOutOfRangeException(nameof(tool))
    };

    internal string TrayToolActionLabel(DesktopTool tool) => ToolCardFor(tool) is { Installed: true } card && ToolScopeLabel(card) is { } scope
        ? $"{ToolActionLabel(tool)} · {scope}" : ToolActionLabel(tool);

    internal string TraySetupLabel(DesktopTool tool) => $"{ToolName(tool)} · {SetupLabel(tool)}";

    internal void HandleTrayCommand(TrayCommand command)
    {
        switch (command)
        {
            case TrayCommand.Show:
                ShowWindow();
                Navigation.SelectedItem = HomeNav;
                break;
            case TrayCommand.Usage:
                ShowWindow();
                Navigation.SelectedItem = UsageNav;
                break;
            case TrayCommand.Settings:
                ShowWindow();
                Navigation.SelectedItem = SettingsNav;
                break;
            case TrayCommand.Codex: _ = LaunchToolAsync(DesktopTool.Codex); break;
            case TrayCommand.Claude: _ = LaunchToolAsync(DesktopTool.Claude); break;
            case TrayCommand.WorkBuddy: _ = LaunchToolAsync(DesktopTool.WorkBuddy); break;
            case TrayCommand.SetupWorkBuddy: _ = ManageFromTrayAsync(DesktopTool.WorkBuddy, restore: false); break;
            case TrayCommand.RestoreWorkBuddy: _ = ManageFromTrayAsync(DesktopTool.WorkBuddy, restore: true); break;
            case TrayCommand.Terminal: _ = OpenTerminalAsync(); break;
            case TrayCommand.SetupCodex: _ = ManageFromTrayAsync(DesktopTool.Codex, restore: false); break;
            case TrayCommand.SetupClaude: _ = ManageFromTrayAsync(DesktopTool.Claude, restore: false); break;
            case TrayCommand.RestoreCodex: _ = ManageFromTrayAsync(DesktopTool.Codex, restore: true); break;
            case TrayCommand.RestoreClaude: _ = ManageFromTrayAsync(DesktopTool.Claude, restore: true); break;
            case TrayCommand.Exit: exit(); break;
        }
    }

    private Task ManageFromTrayAsync(DesktopTool tool, bool restore)
    {
        ShowWindow();
        Navigation.SelectedItem = HomeNav;
        return restore ? RestoreAsync(tool) : SetupAsync(tool);
    }

    private void NavigationChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (!initialized) return;
        HomePage.Visibility = VisibilityFor(Equals(args.SelectedItem, HomeNav));
        RenderWorkspaceUsageVisibility();
        SettingsPage.Visibility = VisibilityFor(Equals(args.SelectedItem, SettingsNav));
        PageScroll.ChangeView(null, 0, null, disableAnimation: true);
        Refresh();
    }

    private void RefreshClicked(object sender, RoutedEventArgs args) => Refresh(readHome: true);
    private void ViewUsageClicked(object sender, RoutedEventArgs args) => Navigation.SelectedItem = UsageNav;

    private void Refresh(bool readHome = false)
    {
        if (stopping) return;
        if (operation is not null)
        {
            refreshAfterOperation = true;
            return;
        }
        CancelRefresh();
        var source = new CancellationTokenSource();
        refresh = source;
        TrackRefresh(ReadPageAsync(source, readHome));
    }

    private void TrackRefresh(Task task)
    {
        if (!task.IsCompleted)
        {
            refreshes.Add(task);
            _ = ForgetRefreshAsync(task);
        }
    }

    private async Task ForgetRefreshAsync(Task task)
    {
        try { await task; }
        finally { refreshes.Remove(task); }
    }

    private async Task RedetectToolsAsync(HomeView previous)
    {
        // Returning from an external installer should only read local tool state.
        try
        {
            var cards = await Task.WhenAll(desktop.ReadCardAsync(DesktopTool.Codex), desktop.ReadCardAsync(DesktopTool.Claude), desktop.ReadCardAsync(DesktopTool.WorkBuddy));
            if (stopping || operation is not null || !ReferenceEquals(home, previous)) return;
            home = previous with { Codex = cards[0], Claude = cards[1], WorkBuddy = cards[2] };
            RenderTools(home);
        }
        catch (Exception) when (stopping || operation is not null || !ReferenceEquals(home, previous)) { }
        catch (Exception error) { Notify(UserMessage(error), InfoBarSeverity.Error); }
    }

    private async Task ReadPageAsync(CancellationTokenSource source, bool readHome)
    {
        var token = source.Token;
        bool isUsage = Equals(Navigation.SelectedItem, UsageNav);
        bool needsWeek = Equals(Navigation.SelectedItem, HomeNav);
        try
        {
            if (isUsage && visibleWorkspace is null) UsagePage.BeginLoad();
            UpdateActivity();
            if (readHome || home is null)
            {
                var result = await desktop.ReadHomeAsync(token);
                token.ThrowIfCancellationRequested();
                home = result;
                if (workspaceOwner != home.AccountId) ResetWorkspaceState();
                if (!SignedIn) ClearAccountUsage();
                RenderHome();
                await RefreshWorkspaceDirectoryAsync(token);
                token.ThrowIfCancellationRequested();
                await RefreshBoundKeyStatusAsync(token);
                token.ThrowIfCancellationRequested();
            }
            if (!SignedIn)
            {
                if (isUsage) UsagePage.Reset(home?.Notice ?? "连接蜂桥账户后即可查看用量。");
                return;
            }
            RenderWorkspaceUsageVisibility();
            if (visibleWorkspace is not null)
            {
                if (needsWeek || isUsage) await RefreshVisibleWorkspaceAsync(isUsage ? workDays : 7, token);
                return;
            }
            if (needsWeek)
            {
                RenderOverview(new("—", "正在读取近七天消费…"));
                var result = await desktop.ReadOverviewAsync(token);
                token.ThrowIfCancellationRequested();
                personalWeek = result;
                RenderOverview(result);
            }
            else if (isUsage)
            {
                await LoadUsageAsync(source);
            }
        }
        catch (OperationCanceledException)
        {
            if (ReferenceEquals(refresh, source) && !stopping)
            {
                if (visibleWorkspace is not null) SetText(isUsage ? WorkUsageNotice : WeekNotice, "已停止读取。");
                else
                {
                    if (isUsage) UsagePage.ShowError("已停止读取。", reconnect: false);
                    if (needsWeek) SetText(WeekNotice, "已停止读取近七天消费。");
                }
                if (home is null) AccountName.Text = "请刷新以读取账户状态。";
            }
        }
        catch (Exception error) when (!token.IsCancellationRequested)
        {
            var message = UserMessage(error);
            bool reconnect = RequiresReconnect(error);
            if (reconnect) InvalidateAccount(message);
            else if (error is UsageException { Code: UsageErrorCode.Forbidden }) ClearAccountUsage();
            if (visibleWorkspace is not null) SetText(isUsage ? WorkUsageNotice : WeekNotice, message);
            else if (isUsage) UsagePage.ShowError(message, reconnect);
            else if (needsWeek && home is not null) SetText(WeekNotice, message);
            else Notify(message, InfoBarSeverity.Error);
            if (home is null) AccountName.Text = "请刷新以读取账户状态。";
        }
        catch (Exception) when (token.IsCancellationRequested) { }
        finally
        {
            if (ReferenceEquals(refresh, source)) refresh = null;
            source.Dispose();
            if (!stopping) UpdateActivity();
        }
    }

    private Task RunOperationAsync(Func<CancellationToken, Task> action, string? status = null)
    {
        if (stopping || operation is not null) return Task.CompletedTask;
        workspaceSwitch?.Cancel();
        operation = new CancellationTokenSource();
        SetProgress(status);
        return operationTask = RunAsync(operation);

        async Task RunAsync(CancellationTokenSource source)
        {
            try { await action(source.Token); }
            catch (OperationCanceledException) when (source.IsCancellationRequested || stopping) { }
            catch (Exception error) when (!stopping && !source.IsCancellationRequested)
            {
                var message = UserMessage(error);
                if (RequiresReconnect(error)) InvalidateAccount(message);
                Notify(message, InfoBarSeverity.Error);
                ShowWindow();
            }
            catch (Exception) when (stopping || source.IsCancellationRequested) { }
            finally
            {
                operation = null;
                source.Dispose();
                if (!stopping)
                {
                    SetProgress(null);
                    if (refreshAfterOperation)
                    {
                        refreshAfterOperation = false;
                        Refresh(readHome: true);
                    }
                }
            }
        }
    }

    private void CancelRefresh() => refresh?.Cancel();

    private void CancelOperation()
    {
        if (committing) return;
        var dismiss = dismissWorkKeyDisplay;
        operation?.Cancel();
        if (dismiss is not null) dismiss();
        else activeDialog?.Hide();
    }

    private void CancelWorkClicked(object sender, RoutedEventArgs args)
    {
        if (operation is not null) CancelOperation();
        else CancelRefresh();
    }

    private void SetProgress(string? value)
    {
        progress = value;
        UpdateActivity();
    }

    private void UpdateActivity()
    {
        var work = operation is not null ? progress : refresh is not null && !Equals(Navigation.SelectedItem, UsageNav)
            ? "正在同步…" : null;
        WorkStatus.Visibility = VisibilityFor(work is not null);
        WorkText.Text = work ?? "";
        WorkSpinner.IsActive = work is not null;
        CancelWork.Visibility = VisibilityFor(!committing);
        bool idle = operation is null;
        UpdateButton.IsEnabled = idle && !checkingUpdates;
        UpdateWorkspaceActions(idle);
        SignInCard.Visibility = AccountConnect.Visibility = VisibilityFor(!SignedIn);
        ConnectButton.Content = AccountConnect.Text = home?.Notice is null ? "连接账户" : "重新连接账户";
        ConnectButton.IsEnabled = AccountConnect.IsEnabled = idle && (home is not null || refresh is null);
        DisconnectButton.Visibility = VisibilityFor(SignedIn || home?.Notice is not null);
        DisconnectButton.IsEnabled = idle;
        AccountUsage.Visibility = ViewUsageButton.Visibility = OverviewCards.Visibility = VisibilityFor(SignedIn);
        CodexOpen.IsEnabled = ClaudeOpen.IsEnabled = WorkBuddyOpen.IsEnabled = idle && (home is not null || refresh is null);
        CodexOffline.IsEnabled = ClaudeOffline.IsEnabled = WorkBuddyOffline.IsEnabled = idle;
        CodexManage.IsEnabled = ClaudeManage.IsEnabled = WorkBuddyManage.IsEnabled = idle;
        TerminalButton.IsEnabled = CodexContextButton.IsEnabled = idle;
        CodexKey.IsEnabled = CodexSetup.IsEnabled = idle && SignedIn;
        WorkBuddySetup.IsEnabled = idle && SignedIn && home?.WorkBuddy.Installed == true;
        ClaudeKey.IsEnabled = ClaudeSetup.IsEnabled = idle && SignedIn && home?.Claude.Installed == true;
        CodexRestore.IsEnabled = ClaudeRestore.IsEnabled = WorkBuddyRestore.IsEnabled = idle;
        StartAtLogin.IsEnabled = idle && home is not null;
    }

    private void ClearAccountUsage()
    {
        claudeImportKey = null;
        personalWeek = null;
        ResetWorkspaceState();
        RenderOverview(new("—", null));
        UsagePage.Reset("连接蜂桥账户后即可查看用量。");
    }

    private void InvalidateAccount(string message)
    {
        CancelRefresh();
        if (home is not null) home = home with { Account = null, AccountId = null, Balance = "—", Notice = message };
        ClearAccountUsage();
        RenderHome();
    }

    private async void ConnectClicked(object sender, RoutedEventArgs args) => await ConnectAccountAsync();
    private async void ConnectClickedFromUsage() => await ConnectAccountAsync();

    private async void ConnectWorkspacesClicked(object sender, RoutedEventArgs args) => await ConnectAccountAsync(requestWorkspaces: true);

    private Task ConnectAccountAsync(bool requestWorkspaces = false) => RunOperationAsync(async token =>
    {
        CancelRefresh();
        workspaceSwitch?.Cancel();
        Feedback.IsOpen = false;
        refreshAfterOperation = true;
        if (requestWorkspaces) await desktop.ConnectWithWorkspacesAsync(token);
        else await desktop.ConnectAsync(token);
        if (home is not null) home = home with { Account = null, AccountId = null, Balance = "—", Notice = null };
        ClearAccountUsage();
        RenderHome();
        if (!stopping && !token.IsCancellationRequested) ShowWindow();
    }, "请在系统浏览器中完成蜂桥授权。");

    private async void DisconnectClicked(object sender, RoutedEventArgs args) => await RunOperationAsync(async token =>
    {
        if (!await ConfirmAsync("断开蜂桥账户", "此操作清除本机账户授权和用量。已接入的工具仍可使用，也可以离线恢复原配置。", "断开账户", token)) return;
        CancelRefresh();
        refreshAfterOperation = true;
        desktop.Disconnect();
        if (home is not null) home = home with { Account = null, AccountId = null, Balance = "—", Notice = null };
        ClearAccountUsage();
        RenderHome();
        Notify("已断开蜂桥账户。", InfoBarSeverity.Success);
    });

    private Task LaunchToolAsync(DesktopTool tool) => RunOperationAsync(async token =>
    {
        if (ToolCardFor(tool)?.Installed == false) await InstallToolAsync(tool, token);
        else await OpenDesktopAsync(tool, token);
    });

    private Task OpenDesktopAsync(DesktopTool tool, CancellationToken token) => desktop.OpenAsync(tool, () =>
    {
        ShowWindow();
        return ConfirmAsync("重新启动 Codex", "Codex 在接入蜂桥前就已启动，可能仍显示 OpenAI 登录页。请先保存工作，蜂桥将请求关闭旧窗口并重新打开 Codex。", "重启 Codex", token);
    }, token);

    private async void OfflineInstallerClicked(object sender, RoutedEventArgs args)
    {
        var tool = ReferenceEquals(sender, WorkBuddyOffline) ? DesktopTool.WorkBuddy :
            ReferenceEquals(sender, CodexOffline) ? DesktopTool.Codex : DesktopTool.Claude;
        await RunOperationAsync(async token =>
        {
            var picker = new FileOpenPicker(AppWindow.Id);
            picker.FileTypeFilter.Add(tool == DesktopTool.WorkBuddy ? ".exe" : ".msix");
            var file = await picker.PickSingleFileAsync().AsTask(token);
            if (file is not null) await InstallToolAsync(tool, token, file.Path);
        });
    }

    private async Task InstallToolAsync(DesktopTool tool, CancellationToken token, string? path = null)
    {
        string name = ToolName(tool);
        if (tool == DesktopTool.WorkBuddy && !CanInstallWorkBuddy)
        {
            DesktopApplications.OpenWeb(new Uri("https://www.workbuddy.cn/"));
            return;
        }
        // A home read started before deployment must not restore an obsolete download button.
        if (refresh is not null)
        {
            CancelRefresh();
            refreshAfterOperation = true;
        }
        if (await RefreshToolAsync(tool, token))
        {
            if (path is null) await OpenDesktopAsync(tool, token);
            return;
        }
        ShowWindow();
        Feedback.IsOpen = false;
        try
        {
            if (path is null)
            {
                SetProgress($"正在下载 {name} 安装包…");
                var percent = new Progress<int>(value =>
                {
                    if (operation?.Token == token && !token.IsCancellationRequested && path is null)
                        SetProgress($"正在下载 {name} 安装包… {value}%");
                });
                path = await desktop.DownloadInstallerAsync(tool, percent, token);
            }
            SetProgress(null);
            string description = tool == DesktopTool.WorkBuddy
                ? $"蜂桥将核验腾讯官方 WorkBuddy 5.13.2 x64 安装包，然后打开安装向导。请按向导提示完成安装。\n\n{path}"
                : $"蜂桥将校验安装包签名、发布者和架构，然后为当前 Windows 用户安装 {name}。\n\n" +
                $"安装系统服务时，Windows 可能会请求管理员批准。取消后，可用「选择本地安装包」重试。\n\n{path}";
            if (!await ConfirmAsync($"安装 {name}", description, "确认安装", token)) return;
            committing = true;
            SetProgress($"正在校验并安装 {name}…");
            await desktop.InstallAsync(tool, path);
            if (stopping) return;
            bool installed = await RefreshToolAsync(tool, token);
            if (stopping) return;
            if (installed)
                Notify($"{name} 安装完成。", InfoBarSeverity.Success);
            else
            {
                refreshAfterOperation = true;
                Notify($"安装程序已退出，暂未检测到 {name} 的启动入口，请稍后刷新。", InfoBarSeverity.Warning);
            }
        }
        catch (OperationCanceledException error) when (committing && !token.IsCancellationRequested && !stopping)
        {
            Notify(error.Message, InfoBarSeverity.Informational);
        }
        catch (Exception error) when (error is HttpRequestException or TimeoutException)
        {
            string reason = error switch
            {
                TimeoutException => "连接超时",
                HttpRequestException { StatusCode: { } code } => $"服务器返回 HTTP {(int)code}",
                _ => "无法连接下载服务器"
            };
            throw new InvalidOperationException($"{name} 下载失败，{reason}。请重试，或点击“选择本地安装包”安装官方安装包。", error);
        }
        catch (InvalidDataException error)
        {
            throw new InvalidOperationException($"{name} 安装包校验失败。{error.Message}", error);
        }
        catch (IOException error)
        {
            throw new InvalidOperationException($"无法读写 {name} 安装包，请检查文件路径和可用磁盘空间。", error);
        }
        finally { committing = false; }
    }

    private async Task<bool> RefreshToolAsync(DesktopTool tool, CancellationToken token)
    {
        var card = await desktop.ReadCardAsync(tool);
        token.ThrowIfCancellationRequested();
        if (!stopping && home is { } current)
        {
            home = tool switch
            {
                DesktopTool.Codex => current with { Codex = card },
                DesktopTool.Claude => current with { Claude = card },
                DesktopTool.WorkBuddy => current with { WorkBuddy = card },
                _ => throw new ArgumentOutOfRangeException(nameof(tool))
            };
            RenderTools(home);
        }
        return card.Installed;
    }

    private Task OpenTerminalAsync() => RunOperationAsync(_ =>
    {
        desktop.OpenCodexTerminal(desktop.ReadCodexContext());
        return Task.CompletedTask;
    });

    private async void CodexOpenClicked(object sender, RoutedEventArgs args) => await LaunchToolAsync(DesktopTool.Codex);
    private async void WorkBuddyOpenClicked(object sender, RoutedEventArgs args) => await LaunchToolAsync(DesktopTool.WorkBuddy);
    private async void ClaudeOpenClicked(object sender, RoutedEventArgs args) => await LaunchToolAsync(DesktopTool.Claude);
    private async void TerminalClicked(object sender, RoutedEventArgs args) => await OpenTerminalAsync();
    private async void ConsoleClicked(object sender, RoutedEventArgs args) => await RunOperationAsync(_ =>
    {
        desktop.OpenConsole();
        return Task.CompletedTask;
    });
    private void ExitClicked(object sender, RoutedEventArgs args) => exit();

    private void StartAtLoginChanged(object sender, RoutedEventArgs args)
    {
        if (renderingSettings || stopping || home is not { } view || view.StartAtLogin == StartAtLogin.IsOn) return;
        CancelRefresh(); // An older read must not roll back the setting in the UI.
        try
        {
            desktop.SetStartAtLogin(StartAtLogin.IsOn);
            home = view with { StartAtLogin = StartAtLogin.IsOn };
        }
        catch (Exception error)
        {
            Notify(UserMessage(error), InfoBarSeverity.Error);
            RenderHome();
        }
    }

    private long feedbackVersion;

    private void Notify(string text, InfoBarSeverity severity)
    {
        feedbackVersion++;
        Feedback.ActionButton = null;
        Feedback.Message = text;
        Feedback.Severity = severity;
        Feedback.IsOpen = true;
    }

    private static Visibility VisibilityFor(bool visible) => visible ? Visibility.Visible : Visibility.Collapsed;

    private static void SetText(TextBlock field, string? value)
    {
        field.Text = value ?? "";
        field.Visibility = VisibilityFor(!string.IsNullOrEmpty(value));
    }

    private static bool RequiresReconnect(Exception error) => error is AccountException { RequiresReconnect: true }
        or UsageException { RequiresReconnect: true };

    private static string UserMessage(Exception error) => error switch
    {
        AccountException or UsageException or WorkspaceException => error.Message,
        InvalidOperationException or IOException or UnauthorizedAccessException
            when error.Message.Any(character => character is >= '\u4e00' and <= '\u9fff') => error.Message,
        UnauthorizedAccessException => "Windows 拒绝访问所需的设置或文件。请检查权限后重试。",
        OperationCanceledException => "状态已变化，请刷新后重试。",
        _ => "操作未完成，请刷新后重试。"
    };
}
