using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace BeeBridge.Core;

internal sealed partial class UsageApi(DesktopHttp http, AccountApi accounts)
{
    private const string AggregatePath = "/desktop/v1/usage";

    internal async Task<UsageFetch> FetchAsync(long accountId, string pat, UsageRange range, UsageCalendarSpan? span, long now,
        decimal? conversionRate, Action checkSession, CancellationToken ct)
    {
        var query = new UsageRequest(http, pat, checkSession, ct);
        try
        {
            var profile = await accounts.ReadProfileAsync(pat, ct, forUsage: true).ConfigureAwait(false);
            checkSession();
            if (profile.Id != accountId) throw new UsageException(UsageErrorCode.AccountMismatch);
            // The server rejects future end times. Anchor every window to the same second, even across Shanghai midnight.
            if (profile.ServerDate is { Year: >= 2000 and <= 2100 } serverDate)
                now = Math.Min(now, serverDate.ToUnixTimeSeconds());
            var selected = UsageTime.ForRange(range, now);
            var calendar = span is UsageCalendarSpan requestedSpan ? UsageTime.ForCalendar(requestedSpan, now) : (UsageWindow?)null;
            var shortWindow = range is UsageRange.Today or UsageRange.Yesterday or UsageRange.Last24Hours;
            var broadWindow = calendar is UsageWindow heatmap && heatmap.Start < selected.Start ? heatmap : selected;
            // In a short range, use aligned calendar evidence separately from clipped intervals.
            if (shortWindow && calendar is null) broadWindow = UsageTime.FromDays(now, 2);
            var calendarRead = await ReadCalendarAsync(query, broadWindow, now, accountId).ConfigureAwait(false);
            var aggregate = calendarRead.Aggregate;
            var legacy = calendarRead.Missing;
            UsageSelection? selection = null;
            var statDenied = false;
            var explicitCoverage = aggregate is not null;
            if (shortWindow)
            {
                if (aggregate?.SupportsExact == true || calendarRead.AdvertisesExact)
                {
                    var exact = await ReadAggregateAsync(query, selected, accountId, exact: true).ConfigureAwait(false);
                    selection = exact.Aggregate?.Interval;
                    explicitCoverage = exact.Aggregate is not null;
                    legacy = exact.Missing;
                }
                else if (aggregate is not null) legacy = true; // Calendar-only server generation.
            }
            else if (aggregate is not null)
            {
                var days = range == UsageRange.Last7Days ? 7 : 30;
                selection = aggregate.Summary.GetValueOrDefault(days) ?? CalendarSubtotal(aggregate.Days, selected);
            }

            var measuredCalendar = aggregate?.Days ?? [];
            if (legacy && selection is null)
            {
                var native = new UsageNative(query, accountId, profile.Username!);
                var hint = shortWindow ? AlignedDay(aggregate?.Days, range, selected) : null;
                var read = await native.ReadAsync(selected, calendar, shortWindow, span is null, hint).ConfigureAwait(false);
                selection = read.Selection;
                statDenied = read.StatDenied;
                explicitCoverage = hint is not null && selection.CallsScope == UsageMeasurementScope.Window;
                foreach (var (day, totals) in read.Calendar) measuredCalendar.TryAdd(day, totals);
            }
            if (shortWindow && selection is null && AlignedDay(aggregate?.Days, range, selected) is UsageTotals aligned)
            {
                selection = AlignedSelection(selected, aligned);
                explicitCoverage = true;
            }
            if (selection is null && aggregate is null) throw new UsageException(UsageErrorCode.LimitExceeded);
            selection ??= UsageSelection.Empty;
            if (span is null && selection.QuotaScope == UsageMeasurementScope.Observed && selection.Quota == 0)
                selection = selection with { Quota = null, QuotaScope = null };
            checkSession();
            return new UsageFetch(selection.Project(accountId, range, selected, calendar, measuredCalendar, now, conversionRate),
                explicitCoverage, statDenied);
        }
        catch (AccountException e)
        {
            checkSession();
            throw new UsageException(e.Code switch
            {
                AccountErrorCode.InvalidPat => UsageErrorCode.Unauthorized,
                AccountErrorCode.ScopeDenied => UsageErrorCode.Forbidden,
                AccountErrorCode.Unavailable => UsageErrorCode.Unavailable,
                _ => UsageErrorCode.InvalidResponse
            });
        }
        catch (Exception e) when (e is JsonException or OverflowException)
        {
            checkSession();
            throw new UsageException(UsageErrorCode.InvalidResponse);
        }
    }

    private static async Task<AggregateRead> ReadCalendarAsync(UsageRequest query, UsageWindow window, long now, long accountId)
    {
        var candidates = new[] { window, UsageTime.FromDays(now, 30), UsageTime.FromDays(now, 7) }
            .Where(candidate => candidate.Start >= window.Start).Distinct();
        var advertisesExact = false;
        foreach (var candidate in candidates)
        {
            var result = await ReadAggregateAsync(query, candidate, accountId, exact: false).ConfigureAwait(false);
            if (result.Aggregate is not null || result.Missing) return result with { AdvertisesExact = result.AdvertisesExact || advertisesExact };
            advertisesExact |= result.AdvertisesExact;
        }
        return new AggregateRead(null, false, advertisesExact);
    }

    private static async Task<AggregateRead> ReadAggregateAsync(UsageRequest query, UsageWindow window, long accountId, bool exact)
    {
        var reply = await query.GetAsync(AggregatePath, window.Query + (exact ? "&view=interval" : ""), exact ? 524_288 : 1_048_576)
            .ConfigureAwait(false);
        if (reply.Status == 404 || IsNewApiShell(reply)) return new AggregateRead(null, true, false);
        if (reply.Status == 422 || reply.Status == 200 && reply.Oversized)
            return new AggregateRead(null, false, reply.AdvertisesExact);
        if (reply.Status != 200 || !reply.IsJson) throw Error(reply);
        var aggregate = UsageAggregate.Read(reply, window, accountId, query.Pat, exact);
        return new AggregateRead(aggregate, false, aggregate.SupportsExact);
    }

    internal static UsageSelection AlignedSelection(UsageWindow window, UsageTotals totals)
    {
        var hours = totals.Calls == 0 ? window.Hours().ToDictionary(hour => UsageWindow.HourStart(hour.Start), _ => default(UsageTotals)) : [];
        return UsageSelection.Measured(new Dictionary<DateOnly, UsageTotals> { [UsageTime.DateAt(window.Start)] = totals },
            hours, new(StringComparer.Ordinal), totals, UsageMeasurementScope.Window);
    }

    private static UsageTotals? AlignedDay(Dictionary<DateOnly, UsageTotals>? dates, UsageRange range, UsageWindow window) =>
        range is UsageRange.Today or UsageRange.Yesterday && dates is not null && dates.TryGetValue(UsageTime.DateAt(window.Start), out var day)
            ? day : null;

    private static UsageSelection CalendarSubtotal(Dictionary<DateOnly, UsageTotals> source, UsageWindow window)
    {
        var requested = window.Dates().ToArray();
        var dates = requested.Where(source.ContainsKey).ToDictionary(date => date, date => source[date]);
        var total = UsageTotals.Sum(dates.Values);
        if (dates.Count == requested.Length)
            return UsageSelection.Measured(dates, [], new(StringComparer.Ordinal), total, UsageMeasurementScope.Window);
        return UsageSelection.Empty with { Days = dates, Quota = total.Quota > 0 ? total.Quota : null,
            QuotaScope = total.Quota > 0 ? UsageMeasurementScope.Observed : null };
    }

    internal static T? Decode<T>(DesktopHttp.Reply reply) where T : class
    {
        if (reply.Status != 200 || !reply.IsJson || reply.Oversized) throw Error(reply);
        var response = DesktopHttp.Wire<DesktopHttp.Envelope<T>>(reply.Body);
        return response.Success ? response.Data : null;
    }

    internal static UsageException Error(DesktopHttp.Reply reply) => new(reply.Status switch
    {
        401 => UsageErrorCode.Unauthorized,
        403 => UsageErrorCode.Forbidden,
        422 => UsageErrorCode.LimitExceeded,
        429 or >= 500 => UsageErrorCode.Unavailable,
        _ when reply.Oversized => UsageErrorCode.LimitExceeded,
        _ => UsageErrorCode.InvalidResponse
    });

    private static bool IsNewApiShell(DesktopHttp.Reply reply)
    {
        if (reply is not { Status: 200, Oversized: false } ||
            !string.Equals(reply.Media, "text/html", StringComparison.OrdinalIgnoreCase) || reply.Body.Length > 8192) return false;
        var html = Encoding.UTF8.GetString(reply.Body);
        return html.Contains("<title>New API</title>", StringComparison.Ordinal) &&
            html.Contains("newapi:theme:v1:mode", StringComparison.Ordinal) && Script().IsMatch(html) && Shell().IsMatch(html);
    }

    [GeneratedRegex("<script defer src=\"/static/js/index\\.[0-9a-f]{10}\\.js\"></script>")]
    private static partial Regex Script();

    [GeneratedRegex("\\A<!doctype html>\\s*<html lang=\"en\">\\s*<head>.*?</head>\\s*<body>\\s*<div id=\"root\" translate=\"no\" class=\"notranslate\"></div>\\s*</body>\\s*</html>\\s*\\z",
        RegexOptions.Singleline | RegexOptions.NonBacktracking)]
    private static partial Regex Shell();

    private sealed record AggregateRead(UsageAggregate? Aggregate, bool Missing, bool AdvertisesExact);
}

internal sealed record UsageFetch(UsageReport Report, bool ExplicitCoverage, bool StatDenied);

internal sealed class UsageRequest(DesktopHttp http, string pat, Action checkSession, CancellationToken ct)
{
    private int availableBytes = 5 * 1024 * 1024;
    internal int Remaining { get; private set; } = 9; // One of the ten calls is reserved for /api/user/self.
    internal string Pat => pat;

    internal async Task<DesktopHttp.Reply> GetAsync(string path, string parameters, int limit, bool authenticated = true, bool ndjson = false)
    {
        checkSession();
        var wireLimit = Math.Min(availableBytes, limit);
        if (Remaining == 0 || wireLimit == 0) throw new UsageException(UsageErrorCode.LimitExceeded);
        Remaining--;
        DesktopHttp.Reply reply;
        try
        {
            var target = parameters.Length == 0 ? path : $"{path}?{parameters}";
            reply = await http.SendAsync(DesktopHttp.Resource, target, ct, authenticated ? pat : null, wireLimit, ndjson: ndjson)
                .ConfigureAwait(false);
        }
        catch (AccountException e)
        {
            availableBytes -= wireLimit;
            checkSession();
            throw new UsageException(e.Code == AccountErrorCode.Unavailable ? UsageErrorCode.Unavailable : UsageErrorCode.InvalidResponse);
        }
        checkSession();
        availableBytes -= reply.Oversized ? wireLimit : reply.Body.Length;
        if (authenticated && reply.Status is 401 or 403) throw UsageApi.Error(reply);
        return reply;
    }
}
