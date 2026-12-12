using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BeeBridge.Core;

internal sealed class UsageNative(UsageRequest request, long accountId, string username)
{
    private const int PageSize = 100;
    private const int PageCountCap = 10_000;

    internal async Task<(UsageSelection Selection, Dictionary<DateOnly, UsageTotals> Calendar, bool StatDenied)> ReadAsync(UsageWindow selected,
        UsageWindow? calendar, bool shortWindow, bool overview, UsageTotals? aligned)
    {
        var status = await OptionalAsync(async () =>
        {
            var reply = await request.GetAsync("/api/status", "", 131_072, authenticated: false).ConfigureAwait(false);
            return reply.Status == 200 ? UsageApi.Decode<Status>(reply) : null;
        }).ConfigureAwait(false);
        var maxDays = (int)Math.Clamp(status?.LogMaxRangeDays ?? 30, 1, 371);
        var earliest = selected.End - maxDays * 86400L + 1;
        var detail = shortWindow ? selected.CompleteHours() : selected;
        var hourly = status?.EnableDataExport != false && detail is UsageWindow hours
            ? await ReadHoursAsync(hours, Math.Max(UsageWindow.HourStart(earliest + 3599), hours.Start)).ConfigureAwait(false) : null;
        Stat? stat = null;
        var statDenied = false;
        if (selected.Start >= earliest && !string.IsNullOrWhiteSpace(username) && !username.Contains('%'))
        {
            try
            {
                stat = await OptionalAsync(async () => UsageApi.Decode<Stat>(await request.GetAsync("/api/log/self/stat",
                    selected.Query + "&type=2", 16_384).ConfigureAwait(false))).ConfigureAwait(false);
            }
            catch (UsageException e) when (overview && hourly is { Days.Count: > 0 } && e.Code == UsageErrorCode.Forbidden)
            {
                // The optional sum can have a narrower scope than the already authenticated daily observations.
                statDenied = true;
            }
        }
        var quota = stat?.Quota is >= 0 ? stat.Quota : (long?)null;
        LogEvidence? logs = null;
        if (!overview && selected.Start >= earliest && request.Remaining > 0)
        {
            if (status?.LogExportEnabled != false)
                logs = await OptionalAsync(() => ReadExportAsync(selected)).ConfigureAwait(false);
            if (logs is null && request.Remaining > 0)
                logs = await ReadPagesAsync(selected, shortWindow, reserve: calendar is null ? 0 : 1).ConfigureAwait(false);
        }
        var selection = Select(selected, shortWindow, overview, aligned, hourly, logs, quota);
        var calendarData = new Dictionary<DateOnly, UsageTotals>();
        if (calendar is UsageWindow calendarWindow)
        {
            if (status?.EnableDataExport != false)
            {
                // Read from newest to oldest so a large retained year cannot exhaust the detail budget first.
                var end = calendarWindow.End;
                while (request.Remaining > 0 && end >= calendarWindow.Start)
                {
                    var days = Math.Min(maxDays, 30);
                    var start = Math.Max(calendarWindow.Start, UsageTime.StartOf(UsageTime.DateAt(end).AddDays(1 - days)));
                    var slice = new UsageWindow(start, end);
                    var rows = detail == slice ? hourly : await ReadHoursAsync(slice, start).ConfigureAwait(false);
                    foreach (var (day, totals) in rows?.Days ?? []) calendarData.TryAdd(day, totals);
                    end = start - 1;
                }
            }
            if (!shortWindow && logs?.Complete == true && logs.Scan is { } full &&
                (hourly is null || full.Covers(hourly)) && (quota is null || full.Totals.Quota == quota))
            {
                foreach (var (day, totals) in full.Days) calendarData[day] = totals;
            }
            if (shortWindow && selected.Start == UsageTime.StartOf(UsageTime.DateAt(selected.Start)) &&
                UsageTime.DateAt(selected.Start) == UsageTime.DateAt(selected.End) &&
                (selected.End == calendarWindow.End || selected.End + 1 == UsageTime.StartOf(UsageTime.DateAt(selected.End).AddDays(1))) &&
                selection.CallsScope == UsageMeasurementScope.Window)
            {
                foreach (var (day, totals) in selection.Days) calendarData[day] = totals;
            }
        }
        return (selection, calendarData, statDenied);
    }

    private static UsageSelection Select(UsageWindow selected, bool shortWindow, bool overview, UsageTotals? aligned,
        UsageObservation? hourly, LogEvidence? logs, long? quota)
    {
        var logScan = logs?.Scan;
        if (logScan is not null && hourly is not null && !logScan.Covers(hourly)) logScan = null;
        var used = logScan ?? hourly;
        var observed = used?.Totals ?? default;
        var days = used?.Days ?? [];
        var hours = used?.Hours ?? [];
        var models = used?.Models ?? new(StringComparer.Ordinal);
        var reconciled = logs?.Complete == true && logScan is not null && observed.Calls > 0 &&
            (quota is null || quota == observed.Quota) && (aligned is null || aligned == observed);
        if (aligned is UsageTotals known && known.Covers(observed) && (known.Calls != 0 ||
            ((quota ?? 0) == 0 && (logs?.Count ?? 0) == 0)))
        {
            if (known.Calls == 0) return UsageApi.AlignedSelection(selected, known);
            var result = UsageApi.AlignedSelection(selected, known);
            if (reconciled) FillZeroHours(selected, days, hours);
            var observedScope = logScan is null ? UsageMeasurementScope.CompleteHours : UsageMeasurementScope.Observed;
            return result with { Hours = hours, Models = models, ModelScope = models.Count > 0 ? reconciled ? UsageMeasurementScope.Window : observedScope : null,
                CacheRate = logScan is null ? null : logs?.Cache?.Rate,
                CacheIsSampled = logScan is not null && logs?.Cache?.Rate is not null && (!reconciled || logs.HasUnmeasuredCache),
                HourScope = reconciled ? UsageMeasurementScope.Window : observedScope };
        }
        var dayCoverage = days.Count == selected.Dates().Count();
        var fullWindow = reconciled && dayCoverage;
        var detailScope = fullWindow ? UsageMeasurementScope.Window : logScan is null && shortWindow
            ? UsageMeasurementScope.CompleteHours : UsageMeasurementScope.Observed;
        if (reconciled && shortWindow) FillZeroHours(selected, days, hours);
        var hasCounts = observed.Calls > 0 && !overview && (shortWindow || reconciled);
        long? calls = hasCounts ? observed.Calls : null;
        var callsScope = hasCounts ? detailScope : (UsageMeasurementScope?)null;
        if (shortWindow && logs is { Count: > 0 } page && (calls is null || page.Count > calls))
        {
            calls = page.Count;
            callsScope = page.Count >= PageCountCap ? UsageMeasurementScope.Observed : UsageMeasurementScope.ConsumptionLogs;
        }
        var logQuota = quota is long measured && measured >= observed.Quota &&
            (overview || !shortWindow || measured > 0 || observed.Calls > 0 || logs?.Count > 0) &&
            (!fullWindow || measured != observed.Quota);
        var observedQuota = observed.Quota > 0 || (observed.Calls > 0 && !overview);
        var cacheRate = logScan is null || overview ? null : logs?.Cache?.Rate;
        return new UsageSelection(days, hours, overview ? new(StringComparer.Ordinal) : models, calls,
            hasCounts ? observed.Tokens : null, logQuota ? quota : observedQuota ? observed.Quota : null,
            cacheRate, callsScope, hasCounts ? detailScope : null,
            logQuota ? UsageMeasurementScope.ConsumptionLogs : observedQuota ? detailScope : null,
            !overview && models.Count > 0 ? detailScope : null, cacheRate is not null && (!fullWindow || logs!.HasUnmeasuredCache))
        { HourScope = detailScope };
    }

    private static void FillZeroHours(UsageWindow selected, Dictionary<DateOnly, UsageTotals> days, Dictionary<long, UsageTotals> hours)
    {
        foreach (var hour in selected.Hours())
        {
            if (days.ContainsKey(UsageTime.DateAt(hour.Start))) hours.TryAdd(UsageWindow.HourStart(hour.Start), default);
        }
    }

    private Task<UsageObservation?> ReadHoursAsync(UsageWindow window, long start) => OptionalAsync(async () =>
    {
        if (start > window.End) return null;
        var trimmed = new UsageWindow(start, window.End);
        var reply = await request.GetAsync("/api/data/self", trimmed.Query, 1_572_864).ConfigureAwait(false);
        var rows = UsageApi.Decode<HourlyRow[]>(reply);
        if (rows is null) return null;
        var seen = new HashSet<(string Username, string Model, long Timestamp)>();
        var scan = new UsageObservation();
        foreach (var row in rows)
        {
            if (row is null) throw Invalid();
            if (row.UserId != accountId) throw new UsageException(UsageErrorCode.AccountMismatch);
            var model = UsageObservation.ModelName(row.ModelName, request.Pat);
            var bucket = new UsageTotals(row.Count, row.TokenUsed, row.Quota);
            if (row.Username is null || row.CreatedAt % 3600 != 0 || !trimmed.Contains(row.CreatedAt) ||
                !bucket.Valid || bucket.Calls == 0 || !seen.Add((row.Username, model, row.CreatedAt))) throw Invalid();
            scan.Add(row.CreatedAt, model, bucket);
        }
        return scan;
    });

    private async Task<LogEvidence?> ReadExportAsync(UsageWindow window)
    {
        var reply = await request.GetAsync("/api/log/self/export", window.Query + "&type=2",
            window.End - window.Start < 7 * 86400L ? 786_432 : 2_359_296, ndjson: true).ConfigureAwait(false);
        if (reply is not { Status: 200, Oversized: false } ||
            !string.Equals(reply.Media, "application/x-ndjson", StringComparison.OrdinalIgnoreCase)) return null;
        using var reader = new StringReader(new UTF8Encoding(false, true).GetString(reply.Body));
        var scan = new LogScan(window, request.Pat, accountId);
        while (reader.ReadLine() is string line)
        {
            var row = JsonSerializer.Deserialize<JsonElement>(line);
            if (row.ValueKind != JsonValueKind.Object) throw Invalid();
            if (row.TryGetProperty("id", out _))
            {
                scan.Add(row.Deserialize<LogRow>(DesktopHttp.WireJson) ?? throw Invalid(), false);
                continue;
            }
            var footer = row.Deserialize<DesktopHttp.Envelope<Footer>>(DesktopHttp.WireJson);
            if (footer?.Success != true || footer.Data?.Count != scan.Count || reader.ReadLine() is not null) throw Invalid();
            return scan.Result(scan.Count, true);
        }
        throw Invalid();
    }

    private async Task<LogEvidence?> ReadPagesAsync(UsageWindow window, bool allowSample, int reserve)
    {
        var scan = new LogScan(window, request.Pat, accountId);
        LogEvidence? first = null;
        for (var page = 1; request.Remaining > reserve; page++)
        {
            var query = FormattableString.Invariant($"{window.Query}&type=2&p={page}&page_size={PageSize}");
            var batch = await OptionalAsync(async () =>
            {
                var result = UsageApi.Decode<Page>(await request.GetAsync("/api/log/self", query, 262_144).ConfigureAwait(false));
                if (result is null || result.PageNumber != page || result.PageSize != PageSize || result.Total < scan.Count ||
                    (first is not null && result.Total != first.Count) ||
                    (result.Items?.Length ?? 0) != Math.Min(PageSize, result.Total - scan.Count)) throw Invalid();
                foreach (var row in result.Items ?? []) scan.Add(row ?? throw Invalid(), true);
                return result;
            }).ConfigureAwait(false);
            if (batch is null) break;
            if (scan.Count == batch.Total) return scan.Result(batch.Total, true);
            if (page == 1)
            {
                first = scan.Result(batch.Total, false);
                if (batch.Total >= PageCountCap || batch.Total > (request.Remaining - reserve + 1) * PageSize)
                    return allowSample ? first : null;
                // Retain a first-page snapshot only when more pages are affordable.
                scan = new LogScan(window, request.Pat, accountId);
                foreach (var row in batch.Items!) scan.Add(row, true);
            }
        }
        return allowSample ? first : null;
    }

    private static async Task<T?> OptionalAsync<T>(Func<Task<T?>> read) where T : class
    {
        try { return await read().ConfigureAwait(false); }
        catch (UsageException e) when (!e.RequiresReconnect && e.Code != UsageErrorCode.Forbidden) { return null; }
        catch (Exception e) when (e is JsonException or OverflowException or DecoderFallbackException) { return null; }
    }

    private static UsageException Invalid() => new(UsageErrorCode.InvalidResponse);

    private sealed class LogScan(UsageWindow window, string pat, long accountId)
    {
        private readonly UsageObservation scan = new();
        private readonly HashSet<(string Id, string Model, long Created)> requestIds = [];
        private decimal read;
        private decimal input;
        private bool unmeasuredCache;
        internal long Count => scan.Totals.Calls;

        internal void Add(LogRow row, bool paginated)
        {
            if (row.UserId != accountId) throw new UsageException(UsageErrorCode.AccountMismatch);
            var model = UsageObservation.ModelName(row.ModelName, pat);
            if (row.Id != Count + 1 || row.Type != 2 || row.Quota < 0 || row.PromptTokens < 0 || row.CompletionTokens < 0 ||
                !window.Contains(row.CreatedAt) || (paginated && !string.IsNullOrEmpty(row.RequestId) &&
                    !requestIds.Add((row.RequestId, model, row.CreatedAt)))) throw Invalid();
            scan.Add(row.CreatedAt, model, new UsageTotals(1, checked(row.PromptTokens + row.CompletionTokens), row.Quota));
            if (ReadCache(row) is UsageCacheCounts pair) { read += pair.Read; input += pair.Input; }
            else unmeasuredCache = true;
        }

        internal LogEvidence Result(long count, bool complete) => new(scan, count, complete, new UsageCacheCounts(read, input), unmeasuredCache);

        private static UsageCacheCounts? ReadCache(LogRow row)
        {
            if (row.Other is not { } raw || Encoding.UTF8.GetByteCount(raw) > 16_384) return null;
            try
            {
                using var json = JsonDocument.Parse(raw);
                var root = json.RootElement;
                if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("cache_tokens", out var hits) ||
                    !UsageCacheCounts.TryCount(hits, false, out var read)) return null;
                decimal input = row.PromptTokens;
                if (root.TryGetProperty("usage_semantic", out var semantic) && semantic.ValueKind == JsonValueKind.String &&
                    semantic.GetString() == "anthropic")
                {
                    if (!root.TryGetProperty("cache_creation_tokens", out var creation) ||
                        !UsageCacheCounts.TryCount(creation, false, out var write)) return null;
                    input += read + write;
                }
                else if (root.TryGetProperty("claude", out var legacy) && (legacy.ValueKind == JsonValueKind.True ||
                    (legacy.ValueKind == JsonValueKind.String && legacy.GetString() == "true"))) return null;
                return input >= read ? new UsageCacheCounts(read, input) : null;
            }
            catch (Exception e) when (e is JsonException or OverflowException) { return null; }
        }
    }

    private sealed record LogEvidence(UsageObservation Scan, long Count, bool Complete, UsageCacheCounts? Cache, bool HasUnmeasuredCache);
    private sealed record Status(bool? EnableDataExport, bool? LogExportEnabled, long? LogMaxRangeDays);
    private sealed record Stat([property: JsonRequired] long Quota);
    private sealed record Footer([property: JsonRequired] long Count);
    private sealed record Page([property: JsonRequired, JsonPropertyName("page")] int PageNumber,
        [property: JsonRequired] int PageSize, [property: JsonRequired] long Total, LogRow[]? Items);
    private sealed record HourlyRow([property: JsonRequired] long UserId, [property: JsonRequired] string? Username,
        [property: JsonRequired] string? ModelName, [property: JsonRequired] long CreatedAt, [property: JsonRequired] long Count,
        [property: JsonRequired] long TokenUsed, [property: JsonRequired] long Quota);
    private sealed record LogRow([property: JsonRequired] long Id, [property: JsonRequired] long UserId,
        [property: JsonRequired] long CreatedAt, [property: JsonRequired] int Type, [property: JsonRequired] string? ModelName,
        [property: JsonRequired] long Quota, [property: JsonRequired] long PromptTokens, [property: JsonRequired] long CompletionTokens,
        string? Other, string? RequestId);
}
