using BeeBridge.App;
using Xunit;

namespace BeeBridge.Core.Tests;

public sealed class UsageHeatmapTests
{
    [Theory]
    [InlineData(0, 5)]
    [InlineData(1, 5)]
    [InlineData(2, 5)]
    [InlineData(3, 5)]
    [InlineData(4, 5)]
    [InlineData(5, 5)]
    [InlineData(6, 6)]
    public void MonthPlacesAllDatesInMondayFirstColumns(int leadingDays, int weeks)
    {
        var first = new DateOnly(2026, 12, 14).AddDays(leadingDays);
        var calendar = UnknownDays(first, 30);

        Assert.Equal(weeks, calendar.WeekCount);
        Assert.Equal((0, leadingDays), calendar.Position(0));
        Assert.Equal((weeks - 1, (leadingDays + 29) % 7), calendar.Position(29));
        for (int i = 0; i < calendar.Days.Count; i++)
        {
            var (week, weekday) = calendar.Position(i);
            Assert.Equal(i + leadingDays, 7 * week + weekday);
            Assert.Equal(((int)calendar.Days[i].Date.DayOfWeek + 6) % 7, weekday);
        }
        Assert.All(calendar.Levels(UsageHeatmapMetric.Tokens), level => Assert.Null(level));
    }

    [Fact]
    public void MonthLabelsMarkFirstDayAndMonthBoundariesAcrossNewYear()
    {
        var calendar = UnknownDays(new DateOnly(2025, 12, 31), 30);

        Assert.Equal("12/31", calendar.DayLabel(0));
        Assert.Equal("01/01", calendar.DayLabel(1));
        Assert.Equal("2", calendar.DayLabel(2));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(4)]
    [InlineData(5)]
    [InlineData(6)]
    public void YearFillsFiftyThreeWeeksThroughTheReportEndDate(int lastWeekday)
    {
        var first = new DateOnly(2023, 3, 6);
        var end = new DateOnly(2024, 3, 4).AddDays(lastWeekday);
        var calendar = UnknownDays(first, end.DayNumber - first.DayNumber + 1);

        Assert.Equal(365 + lastWeekday, calendar.Days.Count);
        Assert.Equal(53, calendar.WeekCount);
        Assert.Equal((0, 0), calendar.Position(0));
        Assert.Equal((52, lastWeekday), calendar.Position(calendar.Days.Count - 1));
        Assert.Equal(end, calendar.Days[^1].Date);
        Assert.Contains(calendar.Days, day => day.Date == new DateOnly(2024, 2, 29));
    }

    [Fact]
    public void YearMarksMonthAtTheWeekContainingItsFirstDay()
    {
        var calendar = UnknownDays(new DateOnly(2026, 12, 14), 365);
        var markers = calendar.MonthMarkers();

        Assert.Equal(12, markers[0]);
        Assert.Equal(1, markers[2]);
        Assert.Equal(2, markers[7]);
        Assert.Equal(12, markers[50]);

        var shortDecember = UnknownDays(new DateOnly(2026, 12, 28), 365).MonthMarkers();
        Assert.Equal(1, shortDecember[0]);
    }

    [Fact]
    public void LevelUsesTheUnroundedPeakOfTheSelectedMetric()
    {
        long?[] tokens = [null, 0, 25, 26, 50, 51, 75, 76, 100];
        var first = new DateOnly(2026, 12, 6);
        var calendar = new UsageHeatmapData(tokens.Select((value, index) =>
            new UsageDay(first.AddDays(index), index == 0 ? 1 : null, value, 0m)).ToArray());

        Assert.Equal(new int?[] { null, 0, 1, 2, 2, 3, 3, 4, 4 }, calendar.Levels(UsageHeatmapMetric.Tokens));
        Assert.Equal(4, calendar.Levels(UsageHeatmapMetric.Requests)[0]);
        Assert.All(calendar.Levels(UsageHeatmapMetric.Requests).Skip(1), level => Assert.Null(level));
        Assert.All(calendar.Levels(UsageHeatmapMetric.Cost), level => Assert.Equal(0, level));
    }

    [Fact]
    public void LevelDistinguishesAdjacentLongValuesAboveAQuartile()
    {
        const long quarter = 2_000_000_000_000_000_000;
        long[] tokens = [quarter, quarter + 1, quarter * 2, quarter * 2 + 1, quarter * 3, quarter * 3 + 1, quarter * 4];
        var first = new DateOnly(2026, 12, 6);
        var calendar = new UsageHeatmapData(tokens.Select((value, index) =>
            new UsageDay(first.AddDays(index), 1, value, null)).ToArray());

        Assert.Equal(new int?[] { 1, 2, 2, 3, 3, 4, 4 }, calendar.Levels(UsageHeatmapMetric.Tokens));
    }

    [Fact]
    public void CostLevelHandlesSmallestDecimalUnitsAndMaximumValue()
    {
        const decimal unit = 0.0000000000000000000000000001m;
        var first = new DateOnly(2026, 12, 6);
        var costs = new[] { unit, unit * 2, unit * 3 };
        var calendar = new UsageHeatmapData(costs.Select((cost, index) =>
            new UsageDay(first.AddDays(index), 1, 1, cost)).ToArray());
        Assert.Equal(new int?[] { 2, 3, 4 }, calendar.Levels(UsageHeatmapMetric.Cost));

        var extremes = new UsageHeatmapData([new(first, 1, 1, unit), new(first.AddDays(1), 1, 1, decimal.MaxValue)]);
        Assert.Equal(new int?[] { 1, 4 }, extremes.Levels(UsageHeatmapMetric.Cost));
    }

    [Fact]
    public void MonthArrowsFollowDatesAndStopAtTheEdges()
    {
        var calendar = UnknownDays(new DateOnly(2026, 12, 20), 30);

        Assert.Equal(1, calendar.Move(0, UsageCalendarSpan.Month, 1, 0));
        Assert.Equal(0, calendar.Move(1, UsageCalendarSpan.Month, -1, 0));
        Assert.Equal(7, calendar.Move(0, UsageCalendarSpan.Month, 0, 1));
        Assert.Equal(0, calendar.Move(7, UsageCalendarSpan.Month, 0, -1));
        Assert.Equal(0, calendar.Move(0, UsageCalendarSpan.Month, -1, 0));
        Assert.Equal(4, calendar.Move(4, UsageCalendarSpan.Month, 0, -1));
        Assert.Equal(29, calendar.Move(29, UsageCalendarSpan.Month, 1, 0));
        Assert.Equal(27, calendar.Move(27, UsageCalendarSpan.Month, 0, 1));
    }

    [Fact]
    public void YearArrowsStayOnTheSameWeekdayOrWithinTheSameWeek()
    {
        var calendar = UnknownDays(new DateOnly(2025, 12, 8), 365);

        Assert.Equal(14, calendar.Move(7, UsageCalendarSpan.Year, 1, 0));
        Assert.Equal(7, calendar.Move(14, UsageCalendarSpan.Year, -1, 0));
        Assert.Equal(8, calendar.Move(7, UsageCalendarSpan.Year, 0, 1));
        Assert.Equal(7, calendar.Move(8, UsageCalendarSpan.Year, 0, -1));
        Assert.Equal(6, calendar.Move(6, UsageCalendarSpan.Year, 0, 1));
        Assert.Equal(7, calendar.Move(7, UsageCalendarSpan.Year, 0, -1));
        Assert.Equal(5, calendar.Move(5, UsageCalendarSpan.Year, -1, 0));
        Assert.Equal(358, calendar.Move(358, UsageCalendarSpan.Year, 1, 0));
        Assert.Equal(364, calendar.Move(364, UsageCalendarSpan.Year, 0, 1));
    }

    [Fact]
    public void RefreshRetainsAnInRangeSelectionAndDefaultsToNewestOtherwise()
    {
        var first = new DateOnly(2026, 12, 6);
        var original = UnknownDays(first, 30);
        UsageDay[] updated = original.Days.Select(day => day with { Tokens = 100 }).ToArray();
        var shifted = UnknownDays(first.AddDays(1), 30);

        Assert.True(original.HasSameDates(new UsageHeatmapData(updated)));
        Assert.False(original.HasSameDates(shifted));
        Assert.Equal(29, original.SelectionIndex(null));
        Assert.Equal(3, shifted.SelectionIndex(original.Days[4].Date));
        Assert.Equal(29, shifted.SelectionIndex(original.Days[0].Date));

        var empty = new UsageHeatmapData([]);
        Assert.Equal(-1, empty.SelectionIndex(null));
        Assert.Empty(empty.Levels(UsageHeatmapMetric.Cost));
        Assert.Empty(empty.MonthMarkers());
    }

    private static UsageHeatmapData UnknownDays(DateOnly first, int count) => new(
        Enumerable.Range(0, count).Select(i => new UsageDay(first.AddDays(i), null, null, null)).ToArray());
}
