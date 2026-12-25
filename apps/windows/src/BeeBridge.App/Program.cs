using BeeBridge.Core;
using BeeBridge.Platform;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace BeeBridge.App;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        if (args is [DesktopApplications.InstallCommand, ..]) return DesktopApplications.RunInstaller(args);
        if (args is ["--prepare-uninstall"]) return DesktopLifetime.PrepareUninstall();
        if (args is ["--open-url", ..] && !DesktopActivation.Accepts(args, InstalledBuild.Channel == "preview")) return 1;
        using var lifetime = new DesktopLifetime();
        if (!lifetime.IsPrimary)
        {
            if (!args.Contains("--background", StringComparer.Ordinal)) lifetime.ShowExisting();
            return 0;
        }
        WinRT.ComWrappersSupport.InitializeComWrappers();
        Application.Start(_ =>
        {
            var dispatcher = DispatcherQueue.GetForCurrentThread();
            SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(dispatcher));
            var app = new App();
            app.SetLaunchOptions(lifetime, args.Contains("--background", StringComparer.Ordinal));
        });
        return 0;
    }
}
