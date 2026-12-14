using System.Globalization;
using BeeBridge.Core;

namespace BeeBridge.App;

internal readonly record struct UsageTrendBar(DateOnly Date, DateTimeOffset? LocalHourStart,
    long? StartTimestamp, long? EndTimestamp, decimal? Cost, long? Calls, long? Tokens, UsageMeasurementScope? Scope);

internal readonly record struct UsageTrendTick(int Index, double Left);

internal sealed class UsageTrendData
{
    private static readonly TimeZoneInfo Shanghai = TimeZoneInfo.TryFindSystemTimeZoneById("Asia/Shanghai", out var zone)
        ? zone : TimeZoneInfo.FindSystemTimeZoneById("China Standard Time");

    private readonly long accountId;
    private readonly UsageRange range;
    private readonly UsageTrendBar[] bars;

    internal bool IsHourly { get; }
    internal IReadOnlyList<UsageTrendBar> Bars => bars;
    internal bool HasCost => bars.Any(bar => bar.Cost.HasValue);
    internal bool HasUnknownCost => bars.Any(bar => bar.Cost is null);
    internal decimal Peak { get; }

    internal UsageTrendData(UsageReport report)
    {
        accountId = report.AccountId;
        range = report.Range;
        IsHourly = range is UsageRange.Last24Hours or UsageRange.Today or UsageRange.Yesterday;
        bars = IsHourly
            ? report.Hourly.Select(FromHour).ToArray()
            : report.Daily.Select(day => new UsageTrendBar(day.Date, null, null, null, day.Cost, day.Calls, day.Tokens, null)).ToArray();
        Peak = bars.Select(bar => bar.Cost.GetValueOrDefault()).DefaultIfEmpty(0).Max();
    }

    private static UsageTrendBar FromHour(UsageHour hour)
    {
        // Keep the bucket's identity even when the next rolling window clips its start differently.
        long hourStart = hour.StartTimestamp - ((hour.StartTimestamp % 3600 + 3600) % 3600);
        var localHour = TimeZoneInfo.ConvertTime(DateTimeOffset.FromUnixTimeSeconds(hourStart), Shanghai);
        return new UsageTrendBar(DateOnly.FromDateTime(localHour.DateTime), localHour, hour.StartTimestamp,
            hour.EndTimestamp, hour.Cost, hour.Calls, hour.Tokens, hour.Scope);
    }

    internal bool StartsDay(int index) => IsHourly && index > 0 && bars[index].Date != bars[index - 1].Date;

    internal string AxisLabel(int index)
    {
        var bar = bars[index];
        var date = bar.Date.ToString("MM-dd", CultureInfo.InvariantCulture);
        if (bar.LocalHourStart is not { } hour) return date;
        var clock = hour.ToString("HH:mm", CultureInfo.InvariantCulture);
        return StartsDay(index) ? $"{date} {clock}" : clock;
    }

    internal int SelectionAfterRefresh(UsageTrendData? previous, int index)
    {
        if (index >= 0 && previous is not null && previous.accountId == accountId && previous.range == range)
        {
            var selected = previous.bars[index];
            int match = Array.FindIndex(bars, bar => bar.Date == selected.Date && bar.LocalHourStart == selected.LocalHourStart);
            if (match >= 0) return match;
        }
        return bars.Length - 1;
    }

    internal double BarHeight(decimal? cost, double plotHeight) => cost switch
    {
        null => 8,
        0 => 2,
        decimal amount => Math.Max(4, (double)(amount / Peak) * plotHeight)
    };

    internal IReadOnlyList<UsageTrendTick> LayoutTicks(double width, IReadOnlyList<double> labelWidths)
    {
        var ticks = new List<UsageTrendTick>();
        if (width <= 0 || bars.Length == 0) return ticks;

        // Reserve room for the day boundary and the ends before filling in intermediate labels.
        for (int index = 1; index < bars.Length; index++)
            if (StartsDay(index)) Place(index);
        Place(0);
        if (bars.Length > 1) Place(bars.Length - 1);
        for (int index = 1; index < bars.Length - 1; index++) Place(index);
        return ticks;

        void Place(int index)
        {
            const double gap = 10;
            double labelWidth = labelWidths[index];
            if (labelWidth > width) return;
            double center = width * (index + (StartsDay(index) ? 0 : 0.5)) / bars.Length;
            double left = Math.Clamp(center - labelWidth / 2, 0, width - labelWidth);
            double right = left + labelWidth;
            if (ticks.All(tick => right + gap <= tick.Left || tick.Left + labelWidths[tick.Index] + gap <= left))
                ticks.Add(new UsageTrendTick(index, left));
        }
    }
}
