using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BeeBridge.Core;

internal sealed class UsageAggregate
{
    internal bool SupportsExact { get; private init; }
    internal Dictionary<DateOnly, UsageTotals> Days { get; } = [];
    internal Dictionary<int, UsageSelection> Summary { get; } = [];
    internal UsageSelection? Interval { get; private set; }

    internal static UsageAggregate Read(DesktopHttp.Reply response, UsageWindow window, long accountId, string pat, bool exact)
    {
        var data = UsageApi.Decode<AggregateWire>(response) ?? throw Invalid();
        if (data.AccountId != accountId) throw new UsageException(UsageErrorCode.AccountMismatch);
        if (data.StartTimestamp != window.Start || data.EndTimestamp != window.End || data.Timezone != UsageTime.ZoneName ||
            data.Days is null || data.Summaries is null) throw Invalid();
        var result = new UsageAggregate { SupportsExact = data.SupportsExactWindow == true };
        var dates = window.Dates().ToHashSet();
        foreach (var day in data.Days)
        {
            if (day is null || !DateOnly.TryParseExact(day.Date, "yyyy-MM-dd", CultureInfo.InvariantCulture,
                DateTimeStyles.None, out var date) || !dates.Contains(date) || !day.Metrics.Valid ||
                (exact && day.Metrics.Calls == 0) || !result.Days.TryAdd(date, day.Metrics)) throw Invalid();
        }
        if (exact)
        {
            if (data.Summaries.Length != 0 || data.Interval.ValueKind == JsonValueKind.Undefined) throw Invalid();
            if (data.Interval.ValueKind == JsonValueKind.Null)
            {
                if (result.Days.Count != 0) throw Invalid();
                result.Interval = UsageSelection.Empty;
                return result;
            }
            var wire = data.Interval.Deserialize<IntervalWire>(DesktopHttp.WireJson) ?? throw Invalid();
            if (!wire.Metrics.Valid || wire.Metrics.Calls == 0 || wire.Hours is null || wire.Models is not { Length: >= 1 and <= 256 })
                throw Invalid();
            var scope = Coverage(wire.Coverage, result.Days.Count, dates.Count);
            var models = ReadModels(wire.Models, pat);
            if (UsageTotals.Sum(models.Values) != wire.Metrics || UsageTotals.Sum(result.Days.Values) != wire.Metrics) throw Invalid();
            var bucketStarts = window.Hours().ToDictionary(hour => UsageWindow.HourStart(hour.Start));
            var hoursByDay = new Dictionary<DateOnly, UsageTotals>();
            var hours = new Dictionary<long, UsageTotals>();
            foreach (var hour in wire.Hours)
            {
                if (hour is null || !bucketStarts.TryGetValue(hour.StartTimestamp, out var bucket) || !hour.Metrics.Valid ||
                    hour.Metrics.Calls == 0 || !hours.TryAdd(hour.StartTimestamp, hour.Metrics)) throw Invalid();
                UsageObservation.AddTo(hoursByDay, UsageTime.DateAt(bucket.Start), hour.Metrics);
            }
            if (hoursByDay.Count != result.Days.Count || result.Days.Any(day =>
                !hoursByDay.TryGetValue(day.Key, out var hourTotals) || hourTotals != day.Value)) throw Invalid();
            foreach (var (start, bucket) in bucketStarts)
            {
                if (result.Days.ContainsKey(UsageTime.DateAt(bucket.Start))) hours.TryAdd(start, default);
            }
            var cache = UsageCacheCounts.Parse(wire.CacheReadTokens, wire.CacheInputTokens, wireString: true);
            result.Interval = UsageSelection.Measured(result.Days, hours, models, wire.Metrics, scope, cache?.Rate);
        }
        else
        {
            var descending = dates.OrderDescending().ToArray();
            foreach (var row in data.Summaries)
            {
                if (row is null || row.Days is not (7 or 30) || row.Days > dates.Count || result.Summary.ContainsKey(row.Days) ||
                    row.Models is null) throw Invalid();
                var days = descending.Take(row.Days).Where(result.Days.ContainsKey).ToDictionary(date => date, date => result.Days[date]);
                var coverage = row.Coverage.ValueKind == JsonValueKind.Undefined ? "complete" :
                    row.Coverage.ValueKind == JsonValueKind.String ? row.Coverage.GetString() : null;
                var scope = Coverage(coverage, days.Count, row.Days);
                var models = ReadModels(row.Models, pat);
                var totals = UsageTotals.Sum(days.Values);
                if (UsageTotals.Sum(models.Values) != totals) throw Invalid();
                var cache = UsageCacheCounts.Parse(row.CacheReadTokens, row.CacheInputTokens, wireString: true);
                if ((Provided(row.CacheReadTokens) || Provided(row.CacheInputTokens)) &&
                    (cache is null || (totals.Calls == 0 && cache.Value.Input != 0))) throw Invalid();
                result.Summary.Add(row.Days, UsageSelection.Measured(days, [], models, totals, scope, cache?.Rate));
            }
        }
        return result;
    }

    private static bool Provided(JsonElement field) => field.ValueKind is not (JsonValueKind.Null or JsonValueKind.Undefined);

    private static UsageMeasurementScope Coverage(string? value, int actual, int expected) => value switch
    {
        "complete" when actual == expected => UsageMeasurementScope.Window,
        "observed_partial" when actual > 0 && actual < expected => UsageMeasurementScope.Observed,
        _ => throw Invalid()
    };

    private static Dictionary<string, UsageTotals> ReadModels(ModelWire[] rows, string pat)
    {
        var models = new Dictionary<string, UsageTotals>(StringComparer.Ordinal);
        foreach (var row in rows)
        {
            if (row is null || !row.Metrics.Valid || row.Metrics.Calls == 0 ||
                !models.TryAdd(UsageObservation.ModelName(row.Name, pat), row.Metrics)) throw Invalid();
        }
        return models;
    }

    private static UsageException Invalid() => new(UsageErrorCode.InvalidResponse);

    private sealed record AggregateWire([property: JsonRequired] long AccountId, [property: JsonRequired] string? Timezone,
        [property: JsonRequired] long StartTimestamp, [property: JsonRequired] long EndTimestamp, [property: JsonRequired] DayWire[]? Days,
        [property: JsonRequired] SummaryWire[]? Summaries, bool? SupportsExactWindow, JsonElement Interval);
    private sealed record DayWire([property: JsonRequired] string? Date, [property: JsonRequired] UsageTotals Metrics);
    private sealed record ModelWire([property: JsonRequired] string? Name, [property: JsonRequired] UsageTotals Metrics);
    private sealed record HourWire([property: JsonRequired] long StartTimestamp, [property: JsonRequired] UsageTotals Metrics);
    private sealed record SummaryWire([property: JsonRequired] int Days, JsonElement Coverage, [property: JsonRequired] ModelWire[]? Models,
        JsonElement CacheReadTokens, JsonElement CacheInputTokens);
    private sealed record IntervalWire([property: JsonRequired] string? Coverage, [property: JsonRequired] UsageTotals Metrics,
        [property: JsonRequired] ModelWire[]? Models, [property: JsonRequired] HourWire[]? Hours, JsonElement CacheReadTokens, JsonElement CacheInputTokens);
}
