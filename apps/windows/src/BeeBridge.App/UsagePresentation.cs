using System.Globalization;
using BeeBridge.Core;

namespace BeeBridge.App;

internal static class UsagePresentation
{
    private const string Unknown = "—";
    private static readonly CultureInfo Culture = CultureInfo.InvariantCulture;
    private static readonly string[] TokenSuffixes = ["K", "M", "B", "T", "P", "E"];
    private static readonly TimeZoneInfo Shanghai = TimeZoneInfo.TryFindSystemTimeZoneById("Asia/Shanghai", out var zone)
        ? zone : TimeZoneInfo.FindSystemTimeZoneById("China Standard Time");

    public static string Money(decimal? value) => value is decimal amount ? FormatUsd(amount, 2, "N2") : Unknown;

    public static string Count(long? value) => value?.ToString("N0", Culture) ?? Unknown;

    public static string Tokens(long? value)
    {
        if (value is not long count || count < 0) return Unknown;
        if (count < 1_000) return count.ToString(Culture);

        decimal scaled = count / 1_000m;
        var suffix = 0;
        // Promote values that would round to 1,000.00 in the smaller unit.
        while (suffix < TokenSuffixes.Length - 1 && scaled >= 999.995m)
        {
            scaled /= 1_000;
            suffix++;
        }
        return decimal.Round(scaled, 2, MidpointRounding.AwayFromZero).ToString("F2", Culture) + TokenSuffixes[suffix];
    }

    public static string Rate(decimal? value) => value is decimal rate
        ? decimal.Round(rate, 2, MidpointRounding.ToEven).ToString("F2", Culture) + "%" : Unknown;

    public static string HourMoney(decimal? value) => value switch
    {
        null => Unknown,
        > 0m and < 0.000001m => "<$0.000001",
        decimal amount => FormatUsd(amount, 6, "#,0.00####")
    };

    public static string Scope(UsageMeasurementScope? scope) => scope switch
    {
        UsageMeasurementScope.ConsumptionLogs => "窗口内消费日志",
        UsageMeasurementScope.Observed => "已记录小计（至少）",
        UsageMeasurementScope.CompleteHours => "完整小时小计（至少）",
        _ => ""
    };

    public static string RangeText(UsageReport report)
    {
        if (report.Range == UsageRange.Last24Hours)
            return $"{Timestamp(report.StartTimestamp)} 至 {Timestamp(report.EndTimestamp)}";

        var start = ShanghaiTime(report.StartTimestamp).ToString("yyyy-MM-dd", Culture);
        var end = ShanghaiTime(report.EndTimestamp).ToString("yyyy-MM-dd", Culture);
        return start == end ? start : $"{start} 至 {end}";
    }

    public static string RangeTitle(UsageRange range) => range switch
    {
        UsageRange.Last24Hours => "近24小时",
        UsageRange.Today => "今天",
        UsageRange.Yesterday => "昨天",
        UsageRange.Last7Days => "近7天",
        UsageRange.Last30Days => "近30天",
        _ => throw new ArgumentOutOfRangeException(nameof(range))
    };

    public static string Timestamp(long unixSeconds) => ShanghaiTime(unixSeconds).ToString("yyyy-MM-dd HH:mm:ss", Culture);

    private static DateTimeOffset ShanghaiTime(long unixSeconds) =>
        TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeSeconds(unixSeconds), Shanghai);

    private static string FormatUsd(decimal amount, int precision, string format)
    {
        var rounded = decimal.Round(Math.Abs(amount), precision, MidpointRounding.AwayFromZero);
        return (amount < 0 ? "-$" : "$") + rounded.ToString(format, Culture);
    }
}
