using System.Runtime.InteropServices;
using BeeBridge.Platform;
using Microsoft.UI.Dispatching;

namespace BeeBridge.App;

internal enum TrayCommand : uint
{
    Show = 1, Usage, Codex, Claude, Terminal, SetupCodex, SetupClaude, RestoreCodex, RestoreClaude, Settings, Exit, WorkBuddy, SetupWorkBuddy, RestoreWorkBuddy
}

/// <summary>Owns a Shell notification icon and its standard Windows context menu.</summary>
internal sealed class TrayIcon : IDisposable
{
    private const uint Callback = 0x8000 + 42;
    private const uint IconId = 1;
    private const nuint SubclassId = 1;
    private const uint AddIcon = 0, ModifyIcon = 1, DeleteIcon = 2, SetIconFocus = 3, SetVersion = 4;
    private const int MaxRetries = 4;
    private const uint NotifyMessage = 1, NotifyIcon = 2, NotifyTip = 4, ShowTip = 0x80;
    private const uint ContextMenu = 0x007b, RightButtonUp = 0x0205, LeftDoubleClick = 0x0203;
    private const uint SelectIcon = 0x0400, KeyboardSelectIcon = 0x0401;
    private const uint NullMessage = 0;
    private const uint FirstWorkspace = 1000;
    private readonly nint window;
    private readonly Func<DesktopTool, string> actionLabel;
    private readonly Func<DesktopTool, string> setupLabel;
    private readonly Func<string?> walletLabel;
    private readonly Action<TrayCommand> dispatch;
    private readonly Func<IReadOnlyList<WorkspaceMenuItem>> workspaceItems;
    private readonly Action<string?> dispatchWorkspace;
    private readonly Action<bool> availabilityChanged;
    private readonly DispatcherQueueTimer retryTimer;
    private readonly SubclassProcedure procedure;
    private readonly uint taskbarCreated;
    private readonly nint icon;
    private readonly nint loadedIcon;
    private readonly bool subscribed;
    private int retryCount;
    private bool registered;
    private bool version4;
    private bool showingMenu;
    private bool disposed;

    internal TrayIcon(nint window, DispatcherQueue dispatcher, Func<DesktopTool, string> actionLabel,
        Action<TrayCommand> dispatch, Action<bool> availabilityChanged, string? iconPath,
        Func<IReadOnlyList<WorkspaceMenuItem>>? workspaceItems = null, Action<string?>? dispatchWorkspace = null,
        Func<DesktopTool, string>? setupLabel = null, Func<string?>? walletLabel = null)
    {
        this.window = window;
        this.actionLabel = actionLabel;
        this.setupLabel = setupLabel ?? (tool => $"接入 {tool}…");
        this.walletLabel = walletLabel ?? (() => null);
        this.dispatch = dispatch;
        this.workspaceItems = workspaceItems ?? (() => []);
        this.dispatchWorkspace = dispatchWorkspace ?? (_ => { });
        this.availabilityChanged = availabilityChanged;
        retryTimer = dispatcher.CreateTimer();
        retryTimer.IsRepeating = false;
        retryTimer.Tick += (_, _) => RetryRegistration();
        procedure = OnMessage;
        taskbarCreated = RegisterWindowMessage("TaskbarCreated");
        if (iconPath is not null)
        {
            uint dpi = Math.Max(GetDpiForWindow(window), 96u);
            var width = GetSystemMetricsForDpi(49 /* SM_CXSMICON */, dpi);
            var height = GetSystemMetricsForDpi(50 /* SM_CYSMICON */, dpi);
            loadedIcon = LoadImage(0, iconPath, 1 /* IMAGE_ICON */, width, height, 0x10 /* LR_LOADFROMFILE */);
        }
        icon = loadedIcon;
        if (icon == 0) icon = SendMessage(window, 0x007f /* WM_GETICON */, 0 /* ICON_SMALL */, 0);
        if (icon == 0) icon = GetClassLongPtr(window, -34 /* GCLP_HICONSM */);
        if (icon == 0) icon = LoadIcon(0, 32512 /* IDI_APPLICATION */);
        subscribed = taskbarCreated != 0 && icon != 0 && SetWindowSubclass(window, procedure, SubclassId, 0);
    }

    internal static double WindowScale(nint window) => Math.Max(1.0, GetDpiForWindow(window) / 96.0);

    internal bool EnsureRegistered(bool verifyExisting = false)
    {
        if (disposed || !subscribed) return false;
        if (registered && !verifyExisting) return true;
        if (TryRegister()) return true;
        if (!retryTimer.IsRunning)
        {
            retryCount = 0;
            ScheduleRetry();
        }
        return false;
    }

    private bool TryRegister()
    {
        var data = IconData();
        // Explorer can lose a previous registration before TaskbarCreated reaches the window.
        // MODIFY also recognizes an existing icon if ADD's acknowledgement was lost.
        bool ok = registered
            ? ShellNotifyIcon(ModifyIcon, ref data) || ShellNotifyIcon(AddIcon, ref data)
            : ShellNotifyIcon(AddIcon, ref data) || ShellNotifyIcon(ModifyIcon, ref data);
        registered = ok;
        if (ok)
        {
            data.Version = 4; // NOTIFYICON_VERSION_4
            version4 = ShellNotifyIcon(SetVersion, ref data);
            retryTimer.Stop();
        }
        return ok;
    }

    private void ScheduleRetry()
    {
        retryTimer.Interval = TimeSpan.FromMilliseconds(500 * (1 << retryCount));
        retryTimer.Start();
    }

    private void RetryRegistration()
    {
        if (disposed || registered) return;
        if (TryRegister()) availabilityChanged(true);
        else if (++retryCount < MaxRetries) ScheduleRetry();
        else availabilityChanged(false);
    }

    private NotificationIconData IconData() => new()
    {
        Size = (uint)Marshal.SizeOf<NotificationIconData>(), Window = window, Id = IconId,
        Flags = NotifyMessage | NotifyIcon | NotifyTip | ShowTip, CallbackMessage = Callback, Icon = icon,
        Tooltip = "蜂桥", Info = "", InfoTitle = ""
    };

    private nint OnMessage(nint hwnd, uint message, nuint wParam, nint lParam, nuint id, nuint referenceData)
    {
        if (!disposed && message == taskbarCreated)
        {
            // The broadcast can precede notification-area readiness. Retry on later dispatcher turns.
            registered = false;
            retryCount = 0;
            retryTimer.Stop();
            ScheduleRetry();
            return 0;
        }
        if (!disposed && message == Callback)
        {
            uint notification = (uint)(lParam.ToInt64() & 0xffff);
            uint iconId = version4 ? (uint)((lParam.ToInt64() >> 16) & 0xffff) : (uint)wParam;
            if (iconId != IconId) return 0;
            if (notification == ContextMenu || (!version4 && notification == RightButtonUp))
            {
                var point = version4 ? new Point { X = unchecked((short)wParam), Y = unchecked((short)(wParam >> 16)) } : default;
                if (!version4 || point is { X: -1, Y: -1 }) GetCursorPos(out point);
                var spaces = workspaceItems();
                uint command = ShowMenu(point, spaces);
                if (command >= FirstWorkspace && command - FirstWorkspace < spaces.Count)
                    dispatchWorkspace(spaces[(int)(command - FirstWorkspace)].TenantId);
                else if (command != 0 && command < FirstWorkspace) dispatch((TrayCommand)command);
            }
            else if (notification is SelectIcon or KeyboardSelectIcon or LeftDoubleClick)
            {
                dispatch(TrayCommand.Show);
            }
            return 0;
        }
        return DefSubclassProc(hwnd, message, wParam, lParam);
    }

    private uint ShowMenu(Point point, IReadOnlyList<WorkspaceMenuItem> spaces)
    {
        if (showingMenu) return 0;
        nint menu = CreatePopupMenu();
        if (menu == 0) return 0;
        showingMenu = true;
        try
        {
            if (walletLabel() is { } wallet && !AppendMenu(menu, 0x0001, 0, MenuText(wallet))) return 0;
            if (!Item(TrayCommand.Show, "打开蜂桥") || !Item(TrayCommand.Usage, "账户用量") ||
                !AppendWorkspaces() || !Separator() ||
                !Item(TrayCommand.Codex, actionLabel(DesktopTool.Codex)) || !Item(TrayCommand.Claude, actionLabel(DesktopTool.Claude)) ||
                !Item(TrayCommand.WorkBuddy, actionLabel(DesktopTool.WorkBuddy)) ||
                !Item(TrayCommand.Terminal, "打开 Codex 终端") || !Separator() ||
                !Item(TrayCommand.SetupCodex, setupLabel(DesktopTool.Codex)) || !Item(TrayCommand.SetupClaude, setupLabel(DesktopTool.Claude)) ||
                !Item(TrayCommand.SetupWorkBuddy, setupLabel(DesktopTool.WorkBuddy)) ||
                !Item(TrayCommand.RestoreCodex, "恢复 Codex 配置…") || !Item(TrayCommand.RestoreClaude, "恢复 Claude 配置…") ||
                !Item(TrayCommand.RestoreWorkBuddy, "恢复 WorkBuddy 配置…") ||
                !Separator() || !Item(TrayCommand.Settings, "设置") || !Item(TrayCommand.Exit, "退出蜂桥")) return 0;
            SetMenuDefaultItem(menu, (uint)TrayCommand.Show, false);
            // Shell menus need a foreground owner and a posted message after TrackPopupMenuEx returns.
            SetForegroundWindow(window);
            const uint rightButton = 0x02, bottomAlign = 0x20, noNotify = 0x80, returnCommand = 0x100;
            return TrackPopupMenuEx(menu, rightButton | bottomAlign | noNotify | returnCommand, point.X, point.Y, window, 0);
        }
        finally
        {
            DestroyMenu(menu);
            showingMenu = false;
            PostMessage(window, NullMessage, 0, 0);
            if (!disposed && registered)
            {
                var data = IconData();
                ShellNotifyIcon(SetIconFocus, ref data);
            }
        }

        bool AppendWorkspaces()
        {
            if (spaces.Count == 0) return true;
            nint submenu = CreatePopupMenu();
            if (submenu == 0) return false;
            bool attached = false;
            try
            {
                for (int i = 0; i < spaces.Count; i++)
                {
                    var item = spaces[i];
                    if (i == 1 && !AppendMenu(submenu, 0x0800, 0, null)) return false;
                    if (!AppendMenu(submenu, item.Selected ? 0x0008u : 0, FirstWorkspace + (uint)i, MenuText(item.Label)))
                        return false;
                }
                var active = spaces.FirstOrDefault(item => item.Selected)?.Label ?? "个人空间";
                attached = AppendMenu(menu, 0x0010, unchecked((nuint)submenu), MenuText($"查看空间 · {active}"));
                return attached;
            }
            finally { if (!attached) DestroyMenu(submenu); }
        }

        static string MenuText(string value) => value.Replace("&", "&&", StringComparison.Ordinal);
        bool Item(TrayCommand command, string text) => AppendMenu(menu, 0, (nuint)command, MenuText(text));
        bool Separator() => AppendMenu(menu, 0x0800, 0, null);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        retryTimer.Stop();
        if (subscribed)
        {
            var data = IconData();
            ShellNotifyIcon(DeleteIcon, ref data);
            RemoveWindowSubclass(window, procedure, SubclassId);
        }
        if (loadedIcon != 0) DestroyIcon(loadedIcon);
        registered = false;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Point
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NotificationIconData
    {
        public uint Size;
        public nint Window;
        public uint Id;
        public uint Flags;
        public uint CallbackMessage;
        public nint Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Tooltip;
        public uint State;
        public uint StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Info;
        public uint Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string InfoTitle;
        public uint InfoFlags;
        public Guid IconGuid;
        public nint BalloonIcon;
    }

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate nint SubclassProcedure(nint window, uint message, nuint wParam, nint lParam, nuint id, nuint referenceData);
    [DllImport("comctl32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowSubclass(nint window, SubclassProcedure procedure, nuint id, nuint referenceData);
    [DllImport("comctl32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RemoveWindowSubclass(nint window, SubclassProcedure procedure, nuint id);
    [DllImport("comctl32.dll", ExactSpelling = true)]
    private static extern nint DefSubclassProc(nint window, uint message, nuint wParam, nint lParam);
    [DllImport("shell32.dll", EntryPoint = "Shell_NotifyIconW", ExactSpelling = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ShellNotifyIcon(uint message, ref NotificationIconData data);
    [DllImport("user32.dll", EntryPoint = "RegisterWindowMessageW", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern uint RegisterWindowMessage(string message);
    [DllImport("user32.dll", EntryPoint = "LoadIconW", ExactSpelling = true)]
    private static extern nint LoadIcon(nint module, nint resource);
    [DllImport("user32.dll", EntryPoint = "LoadImageW", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern nint LoadImage(nint module, string name, uint type, int width, int height, uint flags);
    [DllImport("user32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyIcon(nint icon);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern int GetSystemMetricsForDpi(int index, uint dpi);
    [DllImport("user32.dll", EntryPoint = "GetClassLongPtrW", ExactSpelling = true)]
    private static extern nint GetClassLongPtr(nint window, int index);
    [DllImport("user32.dll", EntryPoint = "SendMessageW", ExactSpelling = true)]
    private static extern nint SendMessage(nint window, uint message, nuint wParam, nint lParam);
    [DllImport("user32.dll", EntryPoint = "PostMessageW", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PostMessage(nint window, uint message, nuint wParam, nint lParam);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetDpiForWindow(nint window);
    [DllImport("user32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(nint window);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern nint CreatePopupMenu();
    [DllImport("user32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyMenu(nint menu);
    [DllImport("user32.dll", EntryPoint = "AppendMenuW", ExactSpelling = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AppendMenu(nint menu, uint flags, nuint item, string? text);
    [DllImport("user32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetMenuDefaultItem(nint menu, uint item, [MarshalAs(UnmanagedType.Bool)] bool byPosition);
    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint TrackPopupMenuEx(nint menu, uint flags, int x, int y, nint window, nint parameters);
}
