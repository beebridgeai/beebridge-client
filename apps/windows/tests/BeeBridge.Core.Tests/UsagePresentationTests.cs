using System.Globalization;
using BeeBridge.App;
using BeeBridge.Core;
using Xunit;

namespace BeeBridge.Core.Tests;

public sealed class UsagePresentationTests
{
    [Fact]
    public void UnmeasuredValuesAndMeasuredZeroAreDistinct()
    {
        Assert.Equal("—", UsagePresentation.Money(null));
        Assert.Equal("—", UsagePresentation.Count(null));
        Assert.Equal("—", UsagePresentation.Tokens(null));
        Assert.Equal("—", UsagePresentation.Rate(null));
        Assert.Equal("—", UsagePresentation.HourMoney(null));

        Assert.Equal("$0.00", UsagePresentation.Money(0));
        Assert.Equal("0", UsagePresentation.Count(0));
        Assert.Equal("0", UsagePresentation.Tokens(0));
        Assert.Equal("0.00%", UsagePresentation.Rate(0));
        Assert.Equal("$0.00", UsagePresentation.HourMoney(0));
    }

    [Fact]
    public void CurrencyCountsAndPercentageUseFixedUsdAndNumberFormatting()
    {
        Assert.Equal("$1,234.57", UsagePresentation.Money(1_234.565m));
        Assert.Equal("-$1.01", UsagePresentation.Money(-1.005m));
        Assert.Equal("9,223,372,036,854,775,807", UsagePresentation.Count(long.MaxValue));
        Assert.Equal("12.50%", UsagePresentation.Rate(12.5m));
        Assert.Equal("12.34%", UsagePresentation.Rate(12.345m));
    }

    [Theory]
    [InlineData(-1L, "—")]
    [InlineData(999L, "999")]
    [InlineData(1_000L, "1.00K")]
    [InlineData(1_005L, "1.01K")]
    [InlineData(999_994L, "999.99K")]
    [InlineData(999_995L, "1.00M")]
    [InlineData(999_994_999L, "999.99M")]
    [InlineData(999_995_000L, "1.00B")]
    [InlineData(1_000_000_000_000L, "1.00T")]
    [InlineData(1_000_000_000_000_000L, "1.00P")]
    [InlineData(long.MaxValue, "9.22E")]
    public void TokensRoundAndPromoteToTheNextUnit(long count, string expected) =>
        Assert.Equal(expected, UsagePresentation.Tokens(count));

    [Fact]
    public void HourMoneyPreservesSmallMeasuredAmounts()
    {
        Assert.Equal("<$0.000001", UsagePresentation.HourMoney(0.00000099m));
        Assert.Equal("$0.000001", UsagePresentation.HourMoney(0.000001m));
        Assert.Equal("$0.000002", UsagePresentation.HourMoney(0.0000015m));
        Assert.Equal("$0.015", UsagePresentation.HourMoney(0.015m));
        Assert.Equal("$1,234.50", UsagePresentation.HourMoney(1_234.5m));
    }

    [Theory]
    [InlineData(null, "")]
    [InlineData(UsageMeasurementScope.Window, "")]
    [InlineData(UsageMeasurementScope.ConsumptionLogs, "窗口内消费日志")]
    [InlineData(UsageMeasurementScope.Observed, "已记录小计（至少）")]
    [InlineData(UsageMeasurementScope.CompleteHours, "完整小时小计（至少）")]
    public void ScopeDescribesCoverage(UsageMeasurementScope? scope, string expected) =>
        Assert.Equal(expected, UsagePresentation.Scope(scope));

    [Theory]
    [InlineData(UsageRange.Last24Hours, "近24小时", "2026-12-30T16:00:12Z", "2026-12-31T16:00:11Z", "2026-12-31 00:00:12 至 2027-01-01 00:00:11")]
    [InlineData(UsageRange.Today, "今天", "2026-12-31T16:00:00Z", "2026-12-31T16:00:12Z", "2027-01-01")]
    [InlineData(UsageRange.Yesterday, "昨天", "2026-12-30T16:00:00Z", "2026-12-31T15:59:59Z", "2026-12-31")]
    [InlineData(UsageRange.Last7Days, "近7天", "2026-12-25T16:00:00Z", "2026-12-31T16:00:12Z", "2026-12-26 至 2027-01-01")]
    [InlineData(UsageRange.Last30Days, "近30天", "2028-01-30T16:00:00Z", "2028-02-29T15:59:59Z", "2028-01-31 至 2028-02-29")]
    public void RangeUsesReportedShanghaiBoundsEvenWithNoMeasurements(UsageRange range, string title,
        string startUtc, string endUtc, string expected)
    {
        var start = DateTimeOffset.Parse(startUtc, CultureInfo.InvariantCulture);
        var end = DateTimeOffset.Parse(endUtc, CultureInfo.InvariantCulture);
        var report = new UsageReport(1, range, start.ToUnixTimeSeconds(), end.ToUnixTimeSeconds(),
            null, null, null, null, [], [], [], [], end, false, false, null, null, null, null, false);

        Assert.Equal(title, UsagePresentation.RangeTitle(range));
        Assert.Equal(expected, UsagePresentation.RangeText(report));
    }

    [Theory]
    [InlineData("2026-12-31T15:59:59Z", "2026-12-31 23:59:59")]
    [InlineData("2026-12-31T16:00:00Z", "2027-01-01 00:00:00")]
    public void TimestampUsesShanghaiMidnight(string utc, string expected) => Assert.Equal(expected,
        UsagePresentation.Timestamp(DateTimeOffset.Parse(utc, CultureInfo.InvariantCulture).ToUnixTimeSeconds()));
}
