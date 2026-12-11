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
        var iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "BeeBridge.ico");
        var hasIcon = File.Exists(iconPath);
        if (hasIcon)
        {
            try { mainWindow.AppWindow.SetIcon(iconPath); }
            catch (Exception error) when (error is ArgumentException or COMException or IOException) { }
        }
        var dispatcher = mainWindow.DispatcherQueue;
        var trayIcon = new TrayIcon(mainWindow.Handle, mainWindow.ToolActionLabel,
            command => dispatcher.TryEnqueue(() =>
            {
                if (!exiting) mainWindow.HandleTrayCommand(command);
            }),
            () => dispatcher.TryEnqueue(() => ShowWindow()), hasIcon ? iconPath : null);
        tray = trayIcon;
        mainWindow.AppWindow.Closing += (_, closing) =>
        {
            if (exiting) return;
            closing.Cancel = true;
            if (trayIcon.IsAvailable) mainWindow.HideToTray();
            else ExitFromWindow();
        };
        lifetime?.Listen(dispatcher, ShowWindow);
        if (!background || !trayIcon.IsAvailable) ShowWindow();
        else mainWindow.Initialize();
    }

    private void ShowWindow()
    {
        if (!exiting) window?.ShowWindow();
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
