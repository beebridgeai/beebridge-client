using System.Globalization;
using System.Text.Json.Serialization;

namespace BeeBridge.Core;

public sealed record WorkspaceMembership(
    [property: JsonRequired] string TenantId, [property: JsonRequired] string Name,
    [property: JsonRequired] string Role, [property: JsonRequired] string MemberId,
    [property: JsonRequired] string WorkUserId, [property: JsonRequired] string Version);

public sealed record WorkspaceDirectory(
    [property: JsonRequired] string AccountId, [property: JsonRequired] bool WorkKeysEnabled,
    [property: JsonRequired] IReadOnlyList<WorkspaceMembership> Items);

public sealed record WorkspaceDay(
    [property: JsonRequired] string Date, [property: JsonRequired] string Requests,
    [property: JsonRequired] string? SpendUsd);

public sealed record WorkspaceModel([property: JsonRequired] string Name, [property: JsonRequired] string? SpendUsd);

public sealed record WorkspaceSummary(
    [property: JsonRequired] string AccountId, [property: JsonRequired] string TenantId,
    [property: JsonRequired] string MemberId, [property: JsonRequired] string WorkUserId,
    [property: JsonRequired] string Version, [property: JsonRequired] int Days,
    [property: JsonRequired] string? BalanceUsd, [property: JsonRequired] string? ReceivedUsd,
    [property: JsonRequired] string Requests, [property: JsonRequired] string? SpendUsd,
    [property: JsonRequired] IReadOnlyList<WorkspaceDay> Series, [property: JsonRequired] IReadOnlyList<WorkspaceModel> Models);

public sealed record WorkspaceKey(
    [property: JsonRequired] string Uuid, [property: JsonRequired] string Name,
    [property: JsonRequired] string Group, [property: JsonRequired] string MaskedKey,
    [property: JsonRequired] bool Enabled, [property: JsonRequired] string Version);

public sealed record WorkspaceKeyList(IReadOnlyList<WorkspaceKey> Items, string? DefaultKeyState, string? DefaultKeyGroup)
{
    public const string DefaultKeyName = "默认工作 Key";
    public const string DefaultGroup = "auto";
    public bool CanCreateDefault => Items.Count == 0 && DefaultKeyState == "eligible" && DefaultKeyGroup == DefaultGroup;
}

public enum WorkKeyTool { Codex, Claude }
public enum WorkKeyDelivery { Configure, ManualDisplay }

public enum WorkspaceErrorCode
{
    ConsentRequired, MembershipMissing, TargetChanged, RequestExpired, Denied, RateLimited, Unavailable, InvalidResponse, ExchangeUncertain, CachePending
}

public sealed class WorkspaceException(WorkspaceErrorCode code) : Exception(code switch
{
    WorkspaceErrorCode.ConsentRequired => "请授权蜂桥客户端访问你的企业工作账号。",
    WorkspaceErrorCode.MembershipMissing => "无法读取此企业的工作账号，请重新核对企业空间。",
    WorkspaceErrorCode.TargetChanged => "工作 Key 或工作账号已变化，请刷新后重新选择。",
    WorkspaceErrorCode.RequestExpired => "本次确认已过期或已使用，请重新发起。",
    WorkspaceErrorCode.Denied => "已拒绝本次工作 Key 授权。",
    WorkspaceErrorCode.RateLimited => "操作过于频繁，请稍后重试。",
    WorkspaceErrorCode.Unavailable => "企业空间暂不可用，请稍后重试。",
    WorkspaceErrorCode.CachePending => "工作 Key 状态正在同步。请稍后重新读取工作 Key。",
    WorkspaceErrorCode.ExchangeUncertain => "无法确认本次工作 Key 授权结果。请先重新读取工作 Key。",
    _ => "蜂桥返回了无法确认的企业空间数据。"
})
{
    public WorkspaceErrorCode Code { get; } = code;
}

/// <summary>A short-lived, single-use in-memory credential. The caller owns the final local transaction.</summary>
public sealed class AuthorizedWorkKey : IDisposable
{
    private readonly Action<CancellationToken> verify;
    private readonly (long Owner, WorkspaceMembership Workspace, WorkspaceKey Key, WorkKeyTool Tool, WorkKeyDelivery Delivery) target;
    private readonly CancellationTokenSource? expiryTimer;
    private readonly CancellationTokenSource? display;
    private readonly CancellationTokenRegistration releaseSecret;
    private string? secret;
    private int disposed;

    internal AuthorizedWorkKey(string secret, long owner, WorkspaceMembership workspace, WorkspaceKey key,
        WorkKeyTool tool, WorkKeyDelivery delivery, bool createdDefault, DateTimeOffset expiresAt, TimeSpan remaining,
        TimeProvider clock, CancellationToken displaySession, CancellationToken operation, Action<CancellationToken> verify)
    {
        this.secret = secret;
        target = (owner, workspace, key, tool, delivery);
        this.verify = verify;
        Key = key;
        CreatedDefault = createdDefault;
        ExpiresAt = expiresAt;
        if (delivery == WorkKeyDelivery.ManualDisplay)
        {
            expiryTimer = new(remaining, clock);
            display = CancellationTokenSource.CreateLinkedTokenSource(expiryTimer.Token, displaySession, operation);
            DisplayLifetime = display.Token;
            releaseSecret = DisplayLifetime.Register(ReleaseSecret);
        }
    }

    public WorkspaceKey Key { get; }
    public bool CreatedDefault { get; }
    public DateTimeOffset ExpiresAt { get; }
    public CancellationToken DisplayLifetime { get; }

    public string TakeKey(long owner, WorkspaceMembership workspace, WorkspaceKey key, WorkKeyTool tool,
        WorkKeyDelivery delivery, CancellationToken token)
    {
        var value = Interlocked.Exchange(ref secret, null);
        verify(token);
        if (target != (owner, workspace, key, tool, delivery)) throw WorkspaceWire.Changed();
        if (DisplayLifetime.IsCancellationRequested || value is null) throw new WorkspaceException(WorkspaceErrorCode.RequestExpired);
        return value;
    }

    private void ReleaseSecret() => Interlocked.Exchange(ref secret, null);

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        ReleaseSecret();
        display?.Cancel();
        releaseSecret.Dispose();
        display?.Dispose();
        expiryTimer?.Dispose();
    }
}

internal static class WorkspaceWire
{
    internal static bool Uuid(string? value) =>
        value is { Length: 36 } && Guid.TryParseExact(value, "D", out var id) && id != Guid.Empty &&
        string.Equals(value, id.ToString("D"), StringComparison.Ordinal);

    internal static bool Id(string? value) => value is { Length: <= 19 } &&
        long.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out var parsed) &&
        parsed > 0 && value == parsed.ToString(CultureInfo.InvariantCulture);

    internal static bool Count(string? value) => value == "0" || Id(value);

    internal static bool KeyVersion(string? value) => value is { Length: 32 } &&
        value.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');

    internal static bool Money(string? value)
    {
        if (value is null) return true;
        if (value.Length is 0 or > 128) return false;
        var amount = value.AsSpan(value[0] == '-' ? 1 : 0);
        var point = amount.IndexOf('.');
        return point == -1 ? Digits(amount) : Digits(amount[..point]) && Digits(amount[(point + 1)..]);
    }

    private static bool Digits(ReadOnlySpan<char> value)
    {
        if (value.IsEmpty) return false;
        foreach (char digit in value) if (!char.IsAsciiDigit(digit)) return false;
        return true;
    }

    internal static bool Text(string? value, int length = 256) =>
        !string.IsNullOrWhiteSpace(value) && value.Length <= length && !value.Any(char.IsControl)
        && !System.Text.RegularExpressions.Regex.IsMatch(value, "(?:sk-|nap_)[A-Za-z0-9_-]{24,}",
            System.Text.RegularExpressions.RegexOptions.CultureInvariant);

    internal static bool Matches(WorkspaceMembership expected, string? tenant, string? member, string? work, string? version) =>
        (tenant, member, work, version) == (expected.TenantId, expected.MemberId, expected.WorkUserId, expected.Version);

    internal static void Validate(WorkspaceMembership item)
    {
        if (!Uuid(item.TenantId) || !Uuid(item.MemberId) || !Id(item.WorkUserId) || !Id(item.Version) ||
            item.Role is not ("admin" or "member") || !Text(item.Name)) throw Invalid();
    }

    internal static void Validate(WorkspaceKey item)
    {
        if (!Uuid(item.Uuid) || !KeyVersion(item.Version) || !Text(item.Name) || !Text(item.Group) ||
            !Text(item.MaskedKey, 80) || !(item.MaskedKey.Contains("****", StringComparison.Ordinal)
                || item.MaskedKey.Contains("••••", StringComparison.Ordinal)) || !item.Enabled) throw Invalid();
    }

    internal static WorkspaceException Invalid() => new(WorkspaceErrorCode.InvalidResponse);
    internal static WorkspaceException Changed() => new(WorkspaceErrorCode.TargetChanged);
}
