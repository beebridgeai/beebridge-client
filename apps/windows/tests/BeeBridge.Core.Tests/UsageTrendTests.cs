using BeeBridge.App;
using Xunit;

namespace BeeBridge.Core.Tests;

public sealed class UsageTrendTests
{
    [Theory]
    [InlineData(UsageRange.Last24Hours)]
    [InlineData(UsageRange.Today)]
    [InlineData(UsageRange.Yesterday)]
    public void ShortRangesUseActualHoursAndMarkShanghaiMidnight(UsageRange range)
    {
        long midnight = Utc(2026, 12, 31, 16);
        var first = new UsageHour(midnight - 757, midnight - 1, 7, 10_125, 0.0000003m, UsageMeasurementScope.Observed);
        var last = new UsageHour(midnight, midnight + 73, 0, 0, 0m, UsageMeasurementScope.Window);
        var trend = new UsageTrendData(Report(range, hourly: [first, last], daily: [Day(28, 100m)]));

        Assert.True(trend.IsHourly);
        Assert.Equal(2, trend.Bars.Count);
        Assert.Equal(new DateOnly(2026, 12, 31), trend.Bars[0].Date);
        Assert.Equal(new DateOnly(2027, 1, 1), trend.Bars[1].Date);
        Assert.Equal(first.StartTimestamp, trend.Bars[0].StartTimestamp);
        Assert.Equal(first.EndTimestamp, trend.Bars[0].EndTimestamp);
        Assert.Equal(last.StartTimestamp, trend.Bars[1].StartTimestamp);
        Assert.Equal(last.EndTimestamp, trend.Bars[1].EndTimestamp);
        Assert.Equal(first.Cost, trend.Bars[0].Cost);
        Assert.Equal(first.Calls, trend.Bars[0].Calls);
        Assert.Equal(first.Tokens, trend.Bars[0].Tokens);
        Assert.Equal(first.Scope, trend.Bars[0].Scope);
        Assert.Equal("23:00", trend.AxisLabel(0));
        Assert.Equal("01-01 00:00", trend.AxisLabel(1));
        Assert.False(trend.StartsDay(0));
        Assert.True(trend.StartsDay(1));
    }

    [Theory]
    [InlineData(UsageRange.Last7Days)]
    [InlineData(UsageRange.Last30Days)]
    public void LongRangesUseDailyDataIncludingLeapDay(UsageRange range)
    {
        var leapDay = Day(29, 0m) with { Calls = 0, Tokens = 0 };
        var trend = new UsageTrendData(Report(range,
            hourly: [Hour(Utc(2028, 2, 28, 16))], daily: [Day(28, null), leapDay, new(new DateOnly(2028, 3, 1), 3, 100, 1m)]));

        Assert.False(trend.IsHourly);
        Assert.Equal(new[] { "02-28", "02-29", "03-01" }, Enumerable.Range(0, trend.Bars.Count).Select(trend.AxisLabel));
        Assert.Null(trend.Bars[0].Cost);
        Assert.Equal(leapDay.Cost, trend.Bars[1].Cost);
        Assert.Equal(leapDay.Calls, trend.Bars[1].Calls);
        Assert.Equal(leapDay.Tokens, trend.Bars[1].Tokens);
        Assert.Null(trend.Bars[1].StartTimestamp);
        Assert.False(trend.StartsDay(1));
    }

    [Fact]
    public void EmptyAndUnknownCostsDifferFromKnownZero()
    {
        var empty = new UsageTrendData(Report(UsageRange.Last7Days));
        Assert.False(empty.HasCost);
        Assert.False(empty.HasUnknownCost);
        Assert.Equal(-1, empty.SelectionAfterRefresh(null, -1));
        Assert.Empty(empty.LayoutTicks(300, []));

        var unknown = new UsageTrendData(Report(UsageRange.Last7Days, daily: [Day(28, null), Day(29, null)]));
        Assert.False(unknown.HasCost);
        Assert.True(unknown.HasUnknownCost);
        Assert.Equal(0m, unknown.Peak);

        var zero = new UsageTrendData(Report(UsageRange.Last7Days, daily: [Day(28, 0m), Day(29, 0m)]));
        Assert.True(zero.HasCost);
        Assert.False(zero.HasUnknownCost);
        Assert.Equal(0m, zero.Peak);
        Assert.Equal(2d, zero.BarHeight(0m, 192));
    }

    [Fact]
    public void BarScaleKeepsTinyValuesVisibleWithAHighPeak()
    {
        var trend = new UsageTrendData(Report(UsageRange.Last7Days, daily: [Day(28, 0m), Day(29, decimal.MaxValue)]));
        Assert.Equal(decimal.MaxValue, trend.Peak);
        Assert.Equal(192d, trend.BarHeight(decimal.MaxValue, 192));
        Assert.Equal(96d, trend.BarHeight(decimal.MaxValue / 2, 192));
        Assert.Equal(4d, trend.BarHeight(0.0000000000000000001m, 192));
        Assert.Equal(2d, trend.BarHeight(0m, 192));
        Assert.Equal(8d, trend.BarHeight(null, 192));
    }

    [Fact]
    public void RefreshRetainsClippedBucketWithinTheSameAccountAndRange()
    {
        long firstHour = Utc(2026, 12, 14, 12);
        var first = Hour(firstHour) with { StartTimestamp = firstHour + 60 };
        var second = Hour(firstHour + 3600);
        var old = new UsageTrendData(Report(UsageRange.Last24Hours, hourly: [first, second]));
        var updated = Report(UsageRange.Last24Hours, hourly: [first with { StartTimestamp = firstHour + 125 }, second]);

        Assert.Equal(0, new UsageTrendData(updated).SelectionAfterRefresh(old, 0));
        Assert.Equal(1, new UsageTrendData(updated with { AccountId = 2 }).SelectionAfterRefresh(old, 0));
        Assert.Equal(1, new UsageTrendData(updated with { Range = UsageRange.Today }).SelectionAfterRefresh(old, 0));
        Assert.Equal(1, new UsageTrendData(updated with { Hourly = [second, Hour(firstHour + 7200)] }).SelectionAfterRefresh(old, 0));
    }

    [Theory]
    [InlineData(100)]
    [InlineData(300)]
    [InlineData(1200)]
    public void AxisPrioritizesMidnightAndKeepsLabelsInsideThePlot(double width)
    {
        long start = Utc(2026, 12, 14, 4);
        var hours = Enumerable.Range(0, 25).Select(index => Hour(start + index * 3600)).ToArray();
        var trend = new UsageTrendData(Report(UsageRange.Last24Hours, hourly: hours));
        var widths = Enumerable.Range(0, hours.Length).Select(index => index == 12 ? 68d : 30d).ToArray();
        var ticks = trend.LayoutTicks(width, widths).OrderBy(tick => tick.Left).ToArray();

        var midnight = Assert.Single(ticks, tick => tick.Index == 12);
        Assert.Equal(width * 12 / hours.Length - widths[12] / 2, midnight.Left, precision: 6);
        Assert.Equal(ticks.Length, ticks.Select(tick => tick.Index).Distinct().Count());
        for (int index = 0; index < ticks.Length; index++)
        {
            var tick = ticks[index];
            Assert.InRange(tick.Left, 0, width - widths[tick.Index]);
            if (index > 0) Assert.True(ticks[index - 1].Left + widths[ticks[index - 1].Index] <= tick.Left);
        }
        if (width == 100) Assert.Single(ticks);
        if (width == 1200) Assert.True(ticks.Length >= 20);
        Assert.Empty(trend.LayoutTicks(24, widths));
    }

    private static UsageDay Day(int day, decimal? cost) => new(new DateOnly(2028, 2, day), null, null, cost);

    private static UsageHour Hour(long start) => new(start, start + 3599, 1, 100, 1m, UsageMeasurementScope.Window);

    private static long Utc(int year, int month, int day, int hour) =>
        new DateTimeOffset(year, month, day, hour, 0, 0, TimeSpan.Zero).ToUnixTimeSeconds();

    private static UsageReport Report(UsageRange range, UsageHour[]? hourly = null, UsageDay[]? daily = null) =>
        new(1, range, hourly?.FirstOrDefault()?.StartTimestamp ?? 0, hourly?.LastOrDefault()?.EndTimestamp ?? 0,
            null, null, null, null, daily ?? [], [new(new DateOnly(2027, 1, 1), 9, 90, 9m)], hourly ?? [], [],
            DateTimeOffset.UnixEpoch, false, false, null, null, null, null, false);
}
