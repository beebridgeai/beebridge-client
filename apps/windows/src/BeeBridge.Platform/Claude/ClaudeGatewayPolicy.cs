using Microsoft.Win32;

namespace BeeBridge.Platform;

internal enum ClaudePolicySource { None, Machine, User }
internal sealed record ClaudePolicyValue(string Name, RegistryValueKind Kind);

internal static class ClaudeGatewayPolicy
{
    private const string PolicyPath = @"SOFTWARE\Policies\Claude";

    // https://claude.com/docs/third-party/claude-desktop/mdm#update-keys-and-managed-precedence
    private static readonly HashSet<string> AppBehaviorKeys = new(StringComparer.Ordinal)
    {
        "disableAutoUpdates", "releaseChannel", "autoUpdaterEnforcementHours",
        "autoUpdaterIdleRestartHours", "installedUpdateEnforcementHours", "relaunchEnforcementHours",
        "configRecheckIntervalMinutes", "egressProxyUrl", "egressProxyPacUrl",
        "installedUpdateEnforcementEnabled", "updateViaUpdatesHost", "disableWslSessions",
        "claudeCodeProcessWrapperEnabled", "builtinBrowserClientCertificateHosts", "remoteFileDownloads",
        "organizationAnnouncement", "deploymentLogo", "disableConfigDeprecationWarnings",
        "sshHostProgramsPreinstalled"
    };

    public static ClaudePolicySource Read()
    {
        var machine = Read(RegistryHive.LocalMachine);
        return HasMachinePolicy(machine)
            ? Evaluate(machine, [])
            : Evaluate(machine, Read(RegistryHive.CurrentUser));
    }

    internal static ClaudePolicySource Evaluate(IReadOnlyList<ClaudePolicyValue> machine, IReadOnlyList<ClaudePolicyValue> user)
    {
        bool machineWins = HasMachinePolicy(machine);
        var configured = (machineWins ? machine : user)
            .Where(value => value.Name.Length != 0 && value.Kind is RegistryValueKind.String or RegistryValueKind.DWord)
            .ToArray();
        // A machine policy with only an unnamed or unreadable value still masks the user hive.
        // When its effect on local configuration cannot be established, leave the picker alone.
        if ((machineWins && configured.Length == 0) || configured.Any(value => !AppBehaviorKeys.Contains(value.Name)))
            return machineWins ? ClaudePolicySource.Machine : ClaudePolicySource.User;
        return ClaudePolicySource.None;
    }

    private static bool HasMachinePolicy(IReadOnlyList<ClaudePolicyValue> values) => values.Any(value =>
        value.Name.Length == 0 || value.Kind is RegistryValueKind.String or RegistryValueKind.ExpandString or RegistryValueKind.DWord);

    private static ClaudePolicyValue[] Read(RegistryHive hive)
    {
        // Microsoft shares SOFTWARE\Policies across Windows registry views. Read names and kinds only.
        using var root = RegistryKey.OpenBaseKey(hive, RegistryView.Registry64);
        using var register = root.OpenSubKey(PolicyPath, writable: false);
        if (register is null) return [];
        return register.GetValueNames().Select(name => new ClaudePolicyValue(name, register.GetValueKind(name))).ToArray();
    }
}
