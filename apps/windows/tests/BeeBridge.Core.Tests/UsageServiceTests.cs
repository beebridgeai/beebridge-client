using System.Net;
using System.Text;
using BeeBridge.Core;
using Xunit;

namespace BeeBridge.Core.Tests;

public sealed class UsageServiceTests
{
    private const string DesktopUsagePath = "/desktop/v1/usage";
    private const string Shell = """
        <!doctype html><html lang="en"><head><title>New API</title>
        <script>localStorage.getItem('newapi:theme:v1:mode')</script>
        <script defer src="/static/js/index.1ed0c91818.js"></script>
        </head><body><div id="root" translate="no" class="notranslate"></div></body></html>
        """;

    [Fact]
    public async Task RollingIntervalUsesClippedHoursAndIndependentCalendarDays()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        fixture.Requests.Clear();
        var now = fixture.Clock.Now.ToUnixTimeSeconds();
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == DesktopUsagePath
            ? Aggregate(request, now) : null);
        var report = await service.GetUsageAsync(UsageRange.Last24Hours, UsageCalendarSpan.Year);
        Assert.Equal(123, report.AccountId);
        Assert.Equal(now - 86400, report.StartTimestamp);
        Assert.Equal(now - 1, report.EndTimestamp);
        Assert.Equal(4, report.Calls);
        Assert.Equal(80, report.Tokens);
        Assert.Equal(6m, report.Cost);
        Assert.Equal(12.5m, report.CacheRate);
        Assert.Equal(UsageMeasurementScope.Window, report.CostScope);
        Assert.False(report.IsStale);
        Assert.False(report.SummaryIsPartial);
        Assert.Equal(25, report.Hourly.Count);
        Assert.Equal(report.StartTimestamp, report.Hourly[0].StartTimestamp);
        Assert.Equal(report.EndTimestamp, report.Hourly[^1].EndTimestamp);
        Assert.Equal(2m, report.Hourly[0].Cost);
        Assert.Equal(4m, report.Hourly[^1].Cost);
        Assert.Equal(0m, report.Hourly[1].Cost);
        Assert.Equal(report.Cost, report.Hourly.Sum(hour => hour.Cost));
        Assert.Equal(report.Cost, report.Models.Sum(model => model.Cost));
        Assert.Equal([new DateOnly(2026, 12, 6), new DateOnly(2026, 12, 7)], report.Daily.Select(day => day.Date));
        Assert.Equal([1L, 3L], report.Daily.Select(day => day.Calls!.Value));
        Assert.Equal(365, report.Calendar.Count);
        Assert.Equal([8L, 3L], report.Calendar.TakeLast(2).Select(day => day.Calls!.Value));
        Assert.Equal(["/api/user/self", DesktopUsagePath, DesktopUsagePath], fixture.Requests.Select(request => request.Path));
        Assert.All(fixture.Requests, request => Assert.Equal("Bearer " + AccountFixture.PatA, request.Authorization));
    }

    [Fact]
    public async Task FastWindowsClockUsesServerDayForOverviewCalendarAndExactWindows()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        var server = new DateTimeOffset(2026, 12, 7, 15, 58, 0, TimeSpan.Zero);
        fixture.Clock.Now = server.AddMinutes(6);
        await fixture.LoginAsync(service);
        fixture.Requests.Clear();
        fixture.Respond = (request, _) =>
        {
            if (request.RequestUri!.AbsolutePath == "/api/user/self")
            {
                var response = AccountFixture.Profile(fixture.Username);
                response.Headers.Date = server;
                return Task.FromResult<HttpResponseMessage?>(response);
            }
            var fields = AccountFixture.Fields(request.RequestUri.Query[1..]);
            Assert.True(long.Parse(fields["end_timestamp"]) <= server.ToUnixTimeSeconds());
            return Task.FromResult<HttpResponseMessage?>(EmptyAggregate(request, exact: true));
        };

        var overview = await service.GetOverviewAsync();
        var today = await service.GetUsageAsync(UsageRange.Today);
        var rolling = await service.GetUsageAsync(UsageRange.Last24Hours);
        Assert.Equal(server, overview.UpdatedAt);
        Assert.Equal(new DateOnly(2026, 12, 1), overview.Daily[0].Date);
        Assert.Equal(new DateOnly(2026, 12, 7), Assert.Single(today.Daily).Date);
        Assert.Equal(today.Daily[0].Date, today.Calendar[^1].Date);
        Assert.Equal(server.ToUnixTimeSeconds(), today.EndTimestamp);
        Assert.Equal(server.ToUnixTimeSeconds() - 86400, rolling.StartTimestamp);
        Assert.Equal(server.ToUnixTimeSeconds() - 1, rolling.EndTimestamp);
        Assert.Equal(8, fixture.Requests.Count);
    }

    [Fact]
    public async Task ShanghaiMidnightKeepsRollingYesterdayAndTodaySeparate()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        fixture.Clock.Now = new DateTimeOffset(2026, 12, 7, 16, 0, 0, TimeSpan.Zero);
        await fixture.LoginAsync(service);
        fixture.Requests.Clear();
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == DesktopUsagePath
            ? EmptyAggregate(request, exact: true) : null);
        var rolling = await service.GetUsageAsync(UsageRange.Last24Hours);
        var today = await service.GetUsageAsync(UsageRange.Today);
        var yesterday = await service.GetUsageAsync(UsageRange.Yesterday);
        Assert.Equal(new DateOnly(2026, 12, 7), Assert.Single(rolling.Daily).Date);
        Assert.Equal(new DateOnly(2026, 12, 8), Assert.Single(today.Daily).Date);
        Assert.Equal(rolling.StartTimestamp, yesterday.StartTimestamp);
        Assert.Equal(rolling.EndTimestamp, yesterday.EndTimestamp);
        Assert.Equal(today.StartTimestamp, today.EndTimestamp);
        Assert.Null(today.Cost);
        Assert.Null(Assert.Single(today.Hourly).Calls);
        Assert.Null(rolling.CacheRate);
    }

    [Theory]
    [InlineData("shell")]
    [InlineData("404")]
    public async Task RecognizedOldServiceUsesOwnerStatWithoutReadingRawLogsForOverview(string kind)
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        var end = fixture.Clock.Now.ToUnixTimeSeconds();
        var localToday = new DateTimeOffset(2026, 12, 7, 0, 0, 0, TimeSpan.FromHours(8)).ToUnixTimeSeconds();
        fixture.Requests.Clear();
        fixture.Respond = (request, _) =>
        {
            var uri = request.RequestUri!;
            if (uri.AbsolutePath == DesktopUsagePath) return Task.FromResult<HttpResponseMessage?>(kind == "shell" ? Html(Shell) :
                new HttpResponseMessage(HttpStatusCode.NotFound));
            if (uri.AbsolutePath == "/api/data/self") return Task.FromResult<HttpResponseMessage?>(AccountFixture.Data(new[]
            {
                Hourly(123, localToday, 1, 110, 9_500_000), Hourly(123, localToday - 6 * 86400, 1, 110, 0)
            }));
            if (uri.AbsolutePath == "/api/log/self/stat")
            {
                var query = AccountFixture.Fields(uri.Query[1..]);
                Assert.Equal("2", query["type"]);
                Assert.Equal(localToday - 6 * 86400L, long.Parse(query["start_timestamp"]));
                Assert.Equal(end, long.Parse(query["end_timestamp"]));
                return Task.FromResult<HttpResponseMessage?>(AccountFixture.Data(new { quota = 9_640_000, rpm = 5000, tpm = 9000 }));
            }
            return Task.FromResult<HttpResponseMessage?>(null);
        };
        var report = await service.GetOverviewAsync();
        Assert.Equal(19.28m, report.Cost);
        Assert.Equal(UsageMeasurementScope.ConsumptionLogs, report.CostScope);
        Assert.Null(report.Calls);
        Assert.Null(report.Tokens);
        Assert.Equal(7, report.Daily.Count);
        Assert.Null(report.Daily[1].Cost);
        Assert.Equal(0m, report.Daily[0].Cost);
        Assert.Equal(19m, report.Daily[^1].Cost);
        Assert.DoesNotContain(fixture.Requests, request => request.Path is "/api/log/self" or "/api/log/self/export");
    }

    [Theory]
    [InlineData(200, UsageErrorCode.InvalidResponse)]
    [InlineData(401, UsageErrorCode.Unauthorized)]
    [InlineData(403, UsageErrorCode.Forbidden)]
    [InlineData(429, UsageErrorCode.Unavailable)]
    [InlineData(503, UsageErrorCode.Unavailable)]
    public async Task UnrecognizedHtmlAndAggregateErrorsNeverDowngrade(int status, UsageErrorCode code)
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        fixture.Requests.Clear();
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == DesktopUsagePath
            ? status == 200 ? Html(Shell.Replace("</body>", "此页面要求登录</body>")) : new HttpResponseMessage((HttpStatusCode)status)
            : null);
        Assert.Equal(code, (await Assert.ThrowsAsync<UsageException>(() => service.GetOverviewAsync())).Code);
        Assert.Equal(["/api/user/self", DesktopUsagePath], fixture.Requests.Select(request => request.Path));
    }

    [Fact]
    public async Task SupportedServiceRejectsWrongProfileAndUnreconciledExactDetails()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        var now = fixture.Clock.Now.ToUnixTimeSeconds();
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == DesktopUsagePath
            ? Aggregate(request, now, corrupt: true) : null);
        Assert.Equal(UsageErrorCode.InvalidResponse,
            (await Assert.ThrowsAsync<UsageException>(() => service.GetUsageAsync(UsageRange.Last24Hours))).Code);
        fixture.Requests.Clear();
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == "/api/user/self"
            ? AccountFixture.Profile("fixture-user", 456) : null);
        Assert.Equal(UsageErrorCode.AccountMismatch, (await Assert.ThrowsAsync<UsageException>(() => service.GetOverviewAsync())).Code);
        Assert.Equal("/api/user/self", Assert.Single(fixture.Requests).Path);
    }

    [Fact]
    public async Task CachedRollingReportKeepsItsBoundsAndPermissionDenialPurgesIt()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        var now = fixture.Clock.Now.ToUnixTimeSeconds();
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == DesktopUsagePath ? Aggregate(request, now) : null);
        var fresh = await service.GetUsageAsync(UsageRange.Last24Hours);
        var cacheDirectory = Path.Combine(fixture.DirectoryPath, "Usage-v1");
        var cacheText = await File.ReadAllTextAsync(Assert.Single(Directory.GetFiles(cacheDirectory)));
        Assert.DoesNotContain(AccountFixture.PatA, cacheText);
        service.Dispose();
        using var restored = fixture.Open();
        Assert.NotNull(restored.Restore());
        fixture.Clock.Now = fixture.Clock.Now.AddSeconds(1);
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == DesktopUsagePath
            ? new HttpResponseMessage(HttpStatusCode.ServiceUnavailable) : null);
        var stale = await restored.GetUsageAsync(UsageRange.Last24Hours);
        Assert.True(stale.IsStale);
        Assert.Equal(fresh.StartTimestamp, stale.StartTimestamp);
        Assert.Equal(fresh.EndTimestamp, stale.EndTimestamp);
        Assert.Equal(fresh.Hourly, stale.Hourly);
        Assert.Equal(UsageErrorCode.Unavailable,
            (await Assert.ThrowsAsync<UsageException>(() => restored.GetUsageAsync(UsageRange.Today))).Code);

        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == DesktopUsagePath
            ? new HttpResponseMessage(HttpStatusCode.Forbidden) : null);
        Assert.Equal(UsageErrorCode.Forbidden,
            (await Assert.ThrowsAsync<UsageException>(() => restored.GetUsageAsync(UsageRange.Last24Hours))).Code);
        Assert.Empty(Directory.GetFiles(cacheDirectory));
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == DesktopUsagePath
            ? new HttpResponseMessage(HttpStatusCode.ServiceUnavailable) : null);
        Assert.Equal(UsageErrorCode.Unavailable,
            (await Assert.ThrowsAsync<UsageException>(() => restored.GetUsageAsync(UsageRange.Last24Hours))).Code);
    }

    [Fact]
    public async Task FreshAuthorizationCannotUsePreviousCacheOrPublishOldInFlightUsage()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        var now = fixture.Clock.Now.ToUnixTimeSeconds();
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == DesktopUsagePath ? Aggregate(request, now) : null);
        await service.GetUsageAsync(UsageRange.Last24Hours);
        var waiting = new TaskCompletionSource<HttpResponseMessage?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var reached = new TaskCompletionSource<HttpRequestMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.Respond = (request, _) =>
        {
            if (request.RequestUri!.AbsolutePath != DesktopUsagePath) return Task.FromResult<HttpResponseMessage?>(null);
            if (request.Headers.Authorization?.Parameter == AccountFixture.PatA)
            {
                reached.TrySetResult(request);
                return waiting.Task;
            }
            return Task.FromResult<HttpResponseMessage?>(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable));
        };
        var old = service.GetUsageAsync(UsageRange.Last24Hours);
        var oldRequest = await reached.Task.WaitAsync(TimeSpan.FromSeconds(5));
        fixture.NextAccount = 456;
        await fixture.LoginAsync(service);
        waiting.TrySetResult(Aggregate(oldRequest, now));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => old);
        Assert.Equal(456, service.Current!.Id);
        Assert.Empty(Directory.GetFiles(Path.Combine(fixture.DirectoryPath, "Usage-v1")));
        Assert.Equal(UsageErrorCode.Unavailable,
            (await Assert.ThrowsAsync<UsageException>(() => service.GetUsageAsync(UsageRange.Last24Hours))).Code);
    }

    [Fact]
    public async Task LegacyPaginatesClippedLogsAndUsesPairedAnthropicCacheDenominator()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        var now = fixture.Clock.Now.ToUnixTimeSeconds();
        fixture.Respond = (request, _) =>
        {
            var uri = request.RequestUri!;
            HttpResponseMessage? response = uri.AbsolutePath switch
            {
                DesktopUsagePath => Html(Shell),
                "/api/log/self/stat" => AccountFixture.Data(new { quota = 950_000, rpm = 1000, tpm = 5000 }),
                "/api/data/self" => AccountFixture.Data(Array.Empty<object>()),
                "/api/log/self/export" => new HttpResponseMessage(HttpStatusCode.NotFound),
                "/api/log/self" => AccountFixture.Data(new { page = 1, page_size = 100, total = 2, items = new[]
                {
                    Log(1, 123, now - 86400, 500_000, "fixture-claude", """{"usage_semantic":"anthropic","cache_tokens":15,"cache_creation_tokens":10}"""),
                    Log(2, 123, now - 1, 450_000, "fixture-gpt", """{"usage_semantic":"openai","cache_tokens":5}""")
                } }),
                _ => null
            };
            return Task.FromResult(response);
        };
        var report = await service.GetUsageAsync(UsageRange.Last24Hours);
        Assert.Equal(2L, report.Calls);
        Assert.Equal(250L, report.Tokens);
        Assert.Equal(1.9m, report.Cost);
        Assert.Equal(20m / 225m * 100m, report.CacheRate);
        Assert.Equal(1m, report.Hourly[0].Cost);
        Assert.Equal(0.9m, report.Hourly[^1].Cost);
        Assert.All(report.Calendar, day => Assert.Null(day.Cost));
        Assert.True(fixture.Requests.Count <= 13); // Three connection reads plus one bounded usage sync.
    }

    [Fact]
    public async Task LegacyDenialOfOptionalStatWithdrawsItsCachedTotal()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        var midnight = new DateTimeOffset(2026, 12, 7, 0, 0, 0, TimeSpan.FromHours(8)).ToUnixTimeSeconds();
        var denyStat = false;
        fixture.Respond = (request, _) => Task.FromResult<HttpResponseMessage?>(request.RequestUri!.AbsolutePath switch
        {
            DesktopUsagePath => Html(Shell),
            "/api/data/self" => AccountFixture.Data(new[] { Hourly(123, midnight, 1, 110, 9_500_000) }),
            "/api/log/self/stat" => denyStat ? new HttpResponseMessage(HttpStatusCode.Forbidden) : AccountFixture.Data(new { quota = 9_640_000 }),
            _ => null
        });
        Assert.Equal(19.28m, (await service.GetOverviewAsync()).Cost);
        denyStat = true;
        var observed = await service.GetOverviewAsync();
        Assert.Equal(19m, observed.Cost);
        Assert.Equal(UsageMeasurementScope.Observed, observed.CostScope);
        Assert.False(observed.IsStale);
        Assert.True(observed.SummaryIsPartial);
    }

    [Fact]
    public async Task LongAggregateLimitNarrowsCalendarWithoutLegacyFallback()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        fixture.Requests.Clear();
        var now = fixture.Clock.Now.ToUnixTimeSeconds();
        fixture.Respond = (request, _) =>
        {
            var uri = request.RequestUri!;
            if (uri.AbsolutePath != DesktopUsagePath) return Task.FromResult<HttpResponseMessage?>(null);
            var fields = AccountFixture.Fields(uri.Query[1..]);
            var start = long.Parse(fields["start_timestamp"]);
            if (!fields.ContainsKey("view") && start < now - 31 * 86400L)
                return Task.FromResult<HttpResponseMessage?>(new HttpResponseMessage(HttpStatusCode.UnprocessableEntity));
            return Task.FromResult<HttpResponseMessage?>(Aggregate(request, now));
        };
        var report = await service.GetUsageAsync(UsageRange.Last24Hours, UsageCalendarSpan.Year);
        Assert.Equal(6m, report.Cost);
        Assert.Equal(365, report.Calendar.Count);
        Assert.Null(report.Calendar[0].Cost);
        Assert.Equal(["/api/user/self", DesktopUsagePath, DesktopUsagePath, DesktopUsagePath], fixture.Requests.Select(request => request.Path));
    }

    [Fact]
    public async Task AggregateCoverageUsesVerifiedZeroAndDoesNotInventUnknownDates()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        var complete = true;
        fixture.Respond = (request, _) =>
        {
            if (request.RequestUri!.AbsolutePath != DesktopUsagePath) return Task.FromResult<HttpResponseMessage?>(null);
            var fields = AccountFixture.Fields(request.RequestUri.Query[1..]);
            var rows = complete ? Enumerable.Range(1, 7).Select(day => Day($"2026-12-0{day}", 0, 0, 0)).ToArray()
                : new[] { Day("2026-12-07", 1, 2, 500_000) };
            var models = complete ? Array.Empty<object>() : new object[] { new { name = "fixture", metrics = Metrics(1, 2, 500_000) } };
            return Task.FromResult<HttpResponseMessage?>(AccountFixture.Data(new
            {
                account_id = 123, timezone = "Asia/Shanghai", start_timestamp = long.Parse(fields["start_timestamp"]),
                end_timestamp = long.Parse(fields["end_timestamp"]), days = rows,
                summaries = new[] { new { days = 7, coverage = complete ? "complete" : "observed_partial", models } }
            }));
        };
        var zero = await service.GetUsageAsync(UsageRange.Last7Days);
        Assert.Equal(0m, zero.Cost);
        Assert.Equal(0L, zero.Calls);
        Assert.Equal(UsageMeasurementScope.Window, zero.CostScope);
        complete = false;
        var subtotal = await service.GetUsageAsync(UsageRange.Last7Days);
        Assert.Equal(1m, subtotal.Cost);
        Assert.Null(subtotal.Daily[0].Cost);
        Assert.True(subtotal.SummaryIsPartial);
    }

    private static HttpResponseMessage Aggregate(HttpRequestMessage request, long now, bool corrupt = false)
    {
        var query = AccountFixture.Fields(request.RequestUri!.Query[1..]);
        var start = long.Parse(query["start_timestamp"]);
        var end = long.Parse(query["end_timestamp"]);
        var dateA = "2026-12-06";
        var dateB = "2026-12-07";
        if (query.GetValueOrDefault("view") == "interval")
        {
            Assert.Equal(now - 86400, start);
            Assert.Equal(now - 1, end);
            return AccountFixture.Data(new { account_id = 123, timezone = "Asia/Shanghai", start_timestamp = start, end_timestamp = end,
                days = new[] { Day(dateA, 1, 20, 1_000_000), Day(dateB, 3, 60, 2_000_000) }, summaries = Array.Empty<object>(),
                interval = new { coverage = "complete", metrics = Metrics(4, 80, 3_000_000), cache_read_tokens = "10", cache_input_tokens = "80",
                    models = new[] { new { name = "fixture-gpt", metrics = Metrics(4, 80, corrupt ? 3 : 3_000_000) } },
                    hours = new[] { new { start_timestamp = start / 3600 * 3600, metrics = Metrics(1, 20, 1_000_000) },
                        new { start_timestamp = end / 3600 * 3600, metrics = Metrics(3, 60, 2_000_000) } } } });
        }
        return AccountFixture.Data(new { account_id = 123, timezone = "Asia/Shanghai", start_timestamp = start, end_timestamp = end,
            days = new[] { Day(dateA, 8, 200, 5_000_000), Day(dateB, 3, 60, 2_000_000) }, summaries = Array.Empty<object>(),
            supports_exact_window = true });
    }

    private static HttpResponseMessage EmptyAggregate(HttpRequestMessage request, bool exact)
    {
        var query = AccountFixture.Fields(request.RequestUri!.Query[1..]);
        return AccountFixture.Data(new { account_id = 123, timezone = "Asia/Shanghai", start_timestamp = long.Parse(query["start_timestamp"]),
            end_timestamp = long.Parse(query["end_timestamp"]), days = Array.Empty<object>(), summaries = Array.Empty<object>(),
            supports_exact_window = exact, interval = (object?)null });
    }

    private static HttpResponseMessage Html(string content) => new(HttpStatusCode.OK)
    {
        Content = new StringContent(content, Encoding.UTF8, "text/html")
    };

    private static object Day(string date, int calls, int tokens, long quota) => new { date, metrics = Metrics(calls, tokens, quota) };
    private static object Metrics(int calls, int tokens, long quota) => new { calls, tokens, quota };
    private static object Hourly(long userId, long time, long count, long tokens, long quota) =>
        new { user_id = userId, username = "fixture-user", model_name = "fixture-gpt", created_at = time, count, token_used = tokens, quota };
    private static object Log(int id, long userId, long time, long quota, string model, string other) => new
    {
        id, user_id = userId, created_at = time, type = 2, model_name = model, quota, prompt_tokens = 100, completion_tokens = 25, other
    };
}
