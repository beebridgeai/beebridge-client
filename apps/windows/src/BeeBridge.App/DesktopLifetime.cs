using Microsoft.UI.Dispatching;
using System.Runtime.InteropServices;

namespace BeeBridge.App;

internal sealed class DesktopLifetime : IDisposable
{
    private readonly Mutex mutex;
    private readonly EventWaitHandle showWindow;
    private RegisteredWaitHandle? listener;
    public bool IsPrimary { get; }

    public DesktopLifetime()
    {
        var name = @"Local\BeeBridge.";
        showWindow = new EventWaitHandle(false, EventResetMode.AutoReset, name + "Show." + InstalledBuild.Channel);
        mutex = new Mutex(false, name + "App." + InstalledBuild.Channel, out bool first);
        IsPrimary = first;
    }

    public void Listen(DispatcherQueue dispatcher, Action show)
    {
        listener = ThreadPool.RegisterWaitForSingleObject(showWindow,
            (_, _) => dispatcher.TryEnqueue(() => show()), null, Timeout.Infinite, executeOnlyOnce: false);
    }

    public void ShowExisting() => showWindow.Set();

    public void Dispose()
    {
        listener?.Unregister(null);
        showWindow.Dispose();
        mutex.Dispose();
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int MessageBox(IntPtr owner, string message, string title, uint flags);

    internal static int PrepareUninstall()
    {
        bool silent = Environment.GetEnvironmentVariable("BEEBRIDGE_UNINSTALL_SILENT") == "1";
        using var lifetime = new DesktopLifetime();
        if (!lifetime.IsPrimary)
        {
            if (!silent) MessageBox(IntPtr.Zero, "请先从托盘退出蜂桥，再继续卸载。", "蜂桥", 0x30);
            return 1;
        }
        try
        {
            return WindowsDesktop.PrepareUninstall(silent, text =>
                MessageBox(IntPtr.Zero, text, "卸载蜂桥", 0x124) == 6) ? 0 : 1;
        }
        catch (Exception)
        {
            if (!silent) MessageBox(IntPtr.Zero, "有工具配置或凭据未能安全清理。请在连接中心核对并恢复后重试。", "蜂桥", 0x30);
            return 1;
        }
    }
}
