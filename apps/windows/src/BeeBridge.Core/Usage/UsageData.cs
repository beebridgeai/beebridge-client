using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BeeBridge.Core;

internal readonly record struct UsageTotals([property: JsonRequired] long Calls, [property: JsonRequired] long Tokens,
    [property: JsonRequired] long Quota)
{
    internal bool Valid => Calls >= 0 && Tokens >= 0 && Quota >= 0 && (Calls > 0 || (Tokens == 0 && Quota == 0));

    internal UsageTotals Add(UsageTotals other) => new(checked(Calls + other.Calls), checked(Tokens + other.Tokens), checked(Quota + other.Quota));

    internal bool Covers(UsageTotals other) => Calls >= other.Calls && Tokens >= other.Tokens && Quota >= other.Quota;

    internal static UsageTotals Sum(IEnumerable<UsageTotals> items) => items.Aggregate(default(UsageTotals), (sum, item) => sum.Add(item));
}

internal readonly record struct UsageCacheCounts(decimal Read, decimal Input)
{
    internal decimal? Rate => Input > 0 ? Read / Input * 100 : null;

    internal static UsageCacheCounts? Parse(JsonElement read, JsonElement input, bool wireString)
    {
        var digits = wireString ? JsonValueKind.String : JsonValueKind.Number;
        if (read.ValueKind != digits || input.ValueKind != digits || !TryCount(read, wireString, out var hits) ||
            !TryCount(input, wireString, out var total) || hits > total) return null;
        return new UsageCacheCounts(hits, total);
    }

    internal static bool TryCount(JsonElement value, bool wireString, out decimal count)
    {
        count = 0;
        var expected = wireString ? JsonValueKind.String : JsonValueKind.Number;
        if (value.ValueKind != expected) return false;
        var text = wireString ? value.GetString()! : value.GetRawText();
        return text.Length is >= 1 and <= 36 && text.All(char.IsAsciiDigit) &&
            decimal.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out count);
    }
}

internal sealed class UsageObservation
{
    internal Dictionary<DateOnly, UsageTotals> Days { get; } = [];
    internal Dictionary<long, UsageTotals> Hours { get; } = [];
    internal Dictionary<string, UsageTotals> Models { get; } = new(StringComparer.Ordinal);
    internal UsageTotals Totals { get; private set; }

    internal void Add(long timestamp, string model, UsageTotals totals)
    {
        AddTo(Days, UsageTime.DateAt(timestamp), totals);
        AddTo(Hours, UsageWindow.HourStart(timestamp), totals);
        AddTo(Models, model, totals);
        Totals = Totals.Add(totals);
    }

    internal bool Covers(UsageObservation other) => Covers(Days, other.Days) && Covers(Hours, other.Hours) && Covers(Models, other.Models);

    internal static void AddTo<T>(Dictionary<T, UsageTotals> rows, T key, UsageTotals totals) where T : notnull =>
        rows[key] = rows.GetValueOrDefault(key).Add(totals);

    private static bool Covers<T>(Dictionary<T, UsageTotals> rows, Dictionary<T, UsageTotals> other) where T : notnull =>
        other.All(row => rows.TryGetValue(row.Key, out var measured) && measured.Covers(row.Value));

    internal static string ModelName(string? name, string pat)
    {
        // An empty model name can occur in historical consumption logs.
        if (name is null || Encoding.UTF8.GetByteCount(name) > 255 || name.Contains(pat, StringComparison.Ordinal))
            throw new UsageException(UsageErrorCode.InvalidResponse);
        return name;
    }
}

internal sealed record UsageSelection(Dictionary<DateOnly, UsageTotals> Days, Dictionary<long, UsageTotals> Hours,
    Dictionary<string, UsageTotals> Models, long? Calls, long? Tokens, long? Quota, decimal? CacheRate,
    UsageMeasurementScope? CallsScope, UsageMeasurementScope? TokensScope, UsageMeasurementScope? QuotaScope,
    UsageMeasurementScope? ModelScope, bool CacheIsSampled)
{
    internal UsageMeasurementScope? HourScope { get; init; }

    internal static UsageSelection Empty => new([], [], new(StringComparer.Ordinal), null, null, null, null, null, null, null, null, false);

    internal static UsageSelection Measured(Dictionary<DateOnly, UsageTotals> days, Dictionary<long, UsageTotals> hours,
        Dictionary<string, UsageTotals> models, UsageTotals totals, UsageMeasurementScope scope, decimal? cacheRate = null) =>
        new(days, hours, models, totals.Calls, totals.Tokens, totals.Quota, cacheRate, scope, scope, scope,
            models.Count == 0 ? null : scope, false);

    internal UsageReport Project(long accountId, UsageRange range, UsageWindow selected, UsageWindow? calendarWindow,
        IReadOnlyDictionary<DateOnly, UsageTotals> calendar, long now, decimal? rate)
    {
        var shortWindow = range is UsageRange.Today or UsageRange.Yesterday or UsageRange.Last24Hours;
        UsageDay Day(DateOnly date, IReadOnlyDictionary<DateOnly, UsageTotals> data) => data.TryGetValue(date, out var totals)
            ? new UsageDay(date, totals.Calls, totals.Tokens, AccountAmounts.ToUsd(totals.Quota, rate))
            : new UsageDay(date, null, null, null);
        UsageHour Hour(UsageWindow hour) => Hours.TryGetValue(UsageWindow.HourStart(hour.Start), out var totals)
            ? new UsageHour(hour.Start, hour.End, totals.Calls, totals.Tokens, AccountAmounts.ToUsd(totals.Quota, rate), HourScope ?? TokensScope)
            : new UsageHour(hour.Start, hour.End, null, null, null, null);
        static bool Partial(UsageMeasurementScope? scope) => scope is UsageMeasurementScope.Observed or UsageMeasurementScope.CompleteHours;
        return new UsageReport(accountId, range, selected.Start, selected.End, Calls, Tokens,
            Quota is long quota ? AccountAmounts.ToUsd(quota, rate) : null, CacheRate,
            Array.AsReadOnly(selected.Dates().Select(date => Day(date, Days)).ToArray()),
            Array.AsReadOnly(calendarWindow?.Dates().Select(date => Day(date, calendar)).ToArray() ?? []),
            Array.AsReadOnly(shortWindow ? selected.Hours().Select(Hour).ToArray() : []),
            Array.AsReadOnly(Models.OrderByDescending(row => row.Value.Tokens).ThenBy(row => row.Key, StringComparer.Ordinal)
                .Select(row => new UsageModel(row.Key, row.Value.Calls, row.Value.Tokens, AccountAmounts.ToUsd(row.Value.Quota, rate))).ToArray()),
            DateTimeOffset.FromUnixTimeSeconds(now), false, Partial(CallsScope) || Partial(TokensScope) || Partial(QuotaScope) || Partial(ModelScope),
            QuotaScope, CallsScope, TokensScope, ModelScope, CacheIsSampled);
    }
}
