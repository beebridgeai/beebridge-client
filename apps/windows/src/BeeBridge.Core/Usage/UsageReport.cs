using System.Globalization;

namespace BeeBridge.Core;

public enum UsageRange { Today, Yesterday, Last24Hours, Last7Days, Last30Days }
public enum UsageCalendarSpan { Month, Year }
public enum UsageMeasurementScope { Window, ConsumptionLogs, Observed, CompleteHours }

public sealed record UsageDay(DateOnly Date, long? Calls, long? Tokens, decimal? Cost);

/// <summary>Start and end are inclusive Unix seconds. Edge hours may be clipped to the selected interval.</summary>
public sealed record UsageHour(long StartTimestamp, long EndTimestamp, long? Calls, long? Tokens, decimal? Cost,
    UsageMeasurementScope? Scope);

public sealed record UsageModel(string Id, long Calls, long Tokens, decimal? Cost);

public sealed record UsageReport(long AccountId, UsageRange Range, long StartTimestamp, long EndTimestamp,
    long? Calls, long? Tokens, decimal? Cost, decimal? CacheRate, IReadOnlyList<UsageDay> Daily,
    IReadOnlyList<UsageDay> Calendar, IReadOnlyList<UsageHour> Hourly, IReadOnlyList<UsageModel> Models,
    DateTimeOffset UpdatedAt, bool IsStale, bool SummaryIsPartial, UsageMeasurementScope? CostScope,
    UsageMeasurementScope? CallsScope, UsageMeasurementScope? TokensScope, UsageMeasurementScope? ModelScope,
    bool CacheIsSampled);

public enum UsageErrorCode { InvalidInput, AccountMismatch, Unauthorized, Forbidden, InvalidResponse, Unavailable, LimitExceeded }

public sealed class UsageException(UsageErrorCode code) : Exception(code switch
{
    UsageErrorCode.InvalidInput => "无法读取此账户的用量。",
    UsageErrorCode.AccountMismatch => "账户与授权不一致，请重新连接。",
    UsageErrorCode.Unauthorized => "账户授权已失效，请重新连接。",
    UsageErrorCode.Forbidden => "当前授权无法读取用量。",
    UsageErrorCode.InvalidResponse => "用量服务返回的数据不完整。",
    UsageErrorCode.LimitExceeded => "用量超出单次同步范围。",
    _ => "暂时无法获取用量，请稍后重试。"
})
{
    public UsageErrorCode Code { get; } = code;
    public bool RequiresReconnect => Code is UsageErrorCode.AccountMismatch or UsageErrorCode.Unauthorized;
}

internal readonly record struct UsageWindow(long Start, long End)
{
    internal IEnumerable<DateOnly> Dates()
    {
        var last = UsageTime.DateAt(End);
        for (var date = UsageTime.DateAt(Start); date <= last; date = date.AddDays(1)) yield return date;
    }

    internal static long HourStart(long seconds) => seconds - ((seconds % 3600 + 3600) % 3600);

    internal IEnumerable<UsageWindow> Hours()
    {
        for (var hour = HourStart(Start); hour <= End; hour += 3600)
            yield return new UsageWindow(Math.Max(hour, Start), Math.Min(hour + 3599, End));
    }

    internal bool Contains(long timestamp) => timestamp >= Start && timestamp <= End;

    internal UsageWindow? CompleteHours()
    {
        var first = HourStart(Start + 3599);
        var last = HourStart(End + 1) - 1;
        return first <= last ? new UsageWindow(first, last) : null;
    }

    internal string Query => $"start_timestamp={Start.ToString(CultureInfo.InvariantCulture)}&end_timestamp={End.ToString(CultureInfo.InvariantCulture)}";
}

internal static class UsageTime
{
    internal const string ZoneName = "Asia/Shanghai";
    private static readonly TimeZoneInfo Zone = TimeZoneInfo.TryFindSystemTimeZoneById(ZoneName, out var iana)
        ? iana : TimeZoneInfo.FindSystemTimeZoneById("China Standard Time");

    internal static DateOnly DateAt(long timestamp) => DateOnly.FromDateTime(
        TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeSeconds(timestamp), Zone).DateTime);

    internal static long StartOf(DateOnly date)
    {
        var midnight = date.ToDateTime(TimeOnly.MinValue);
        return new DateTimeOffset(midnight, Zone.GetUtcOffset(midnight)).ToUnixTimeSeconds();
    }

    internal static UsageWindow ForRange(UsageRange range, long now)
    {
        var today = DateAt(now);
        var midnight = StartOf(today);
        return range switch
        {
            UsageRange.Today => new(midnight, now),
            UsageRange.Yesterday => new(StartOf(today.AddDays(-1)), midnight - 1),
            UsageRange.Last24Hours => new(now - 86400, now - 1),
            UsageRange.Last7Days => FromDays(now, 7),
            UsageRange.Last30Days => FromDays(now, 30),
            _ => throw new UsageException(UsageErrorCode.InvalidInput)
        };
    }

    internal static UsageWindow FromDays(long now, int days) => new(StartOf(DateAt(now).AddDays(1 - days)), now);

    internal static UsageWindow ForCalendar(UsageCalendarSpan span, long now) => span switch
    {
        UsageCalendarSpan.Month => FromDays(now, 30),
        UsageCalendarSpan.Year => FromDays(now, 365 + ((int)DateAt(now).DayOfWeek + 6) % 7),
        _ => throw new UsageException(UsageErrorCode.InvalidInput)
    };
}
