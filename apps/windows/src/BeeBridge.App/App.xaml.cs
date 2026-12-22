using System.Runtime.InteropServices;
using Microsoft.UI.Xaml;

namespace BeeBridge.App;

public partial class App : Application
{
    private DesktopLifetime? lifetime;
    private bool background;
    private bool exiting;
    private WindowsDesktop? desktop;
    private MainWindow? window;
    private TrayIcon? tray;

    public App() => InitializeComponent();

    internal void SetLaunchOptions(DesktopLifetime lifetime, bool background)
    {
        this.lifetime = lifetime;
        this.background = background;
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var services = new WindowsDesktop();
        desktop = services;
        var mainWindow = new MainWindow(services, ExitFromWindow);
        window = mainWindow;
        // Install the close guard before anything can activate the first HWND.
        mainWindow.AppWindow.Closing += (_, closing) =>
        {
            if (exiting) return;
            closing.Cancel = true;
            if (tray?.EnsureRegistered(verifyExisting: true) == true) mainWindow.HideToTray();
            else ShowTrayFallback();
        };
        var iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "BeeBridge.ico");
        var hasIcon = File.Exists(iconPath);
        if (hasIcon)
        {
            try { mainWindow.AppWindow.SetIcon(iconPath); }
            catch (Exception error) when (error is ArgumentException or COMException or IOException) { }
        }
        var dispatcher = mainWindow.DispatcherQueue;
        tray = new TrayIcon(mainWindow.Handle, dispatcher, mainWindow.TrayToolActionLabel,
            command => dispatcher.TryEnqueue(() =>
            {
                if (!exiting) mainWindow.HandleTrayCommand(command);
            }),
            available =>
            {
                if (exiting) return;
                if (available) mainWindow.SetTrayUnavailable(false);
                else ShowTrayFallback();
            }, hasIcon ? iconPath : null, mainWindow.WorkspaceMenuItems,
            selected => dispatcher.TryEnqueue(() =>
            {
                if (!exiting) mainWindow.SwitchWorkspace(selected);
            }), mainWindow.TraySetupLabel, mainWindow.TrayWalletLabel);
        lifetime?.Listen(dispatcher, ShowWindow);
        if (background && tray.EnsureRegistered()) mainWindow.Initialize();
        else ShowWindow();
    }

    private void ShowWindow()
    {
        if (exiting || window is null) return;
        window.ShowWindow();
        // Some Shell sessions only accept the icon once the window has been activated.
        window.SetTrayUnavailable(tray?.EnsureRegistered() != true);
    }

    private void ShowTrayFallback()
    {
        if (exiting || window is null) return;
        window.ShowWindow();
        window.SetTrayUnavailable(true);
    }

    private async void ExitFromWindow()
    {
        if (exiting || window is not { } mainWindow) return;
        exiting = true;
        // WM_CLOSE and the tray callback must return before we destroy the window.
        await Task.Yield();
        await mainWindow.StopAsync();
        tray?.Dispose();
        mainWindow.Close();
        desktop?.Dispose();
        Exit();
    }
}
