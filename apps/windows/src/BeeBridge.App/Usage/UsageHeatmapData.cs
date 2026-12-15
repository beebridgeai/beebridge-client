using System.Globalization;
using System.Numerics;
using BeeBridge.Core;

namespace BeeBridge.App;

internal enum UsageHeatmapMetric { Tokens, Requests, Cost }

internal sealed class UsageHeatmapData(IReadOnlyList<UsageDay> days)
{
    // Core projects consecutive Shanghai dates, including days with no measurements.
    private readonly int _leadingDays = days.Count == 0 ? 0 : ((int)days[0].Date.DayOfWeek + 6) % 7;

    internal IReadOnlyList<UsageDay> Days { get; } = days;
    internal int WeekCount => Days.Count == 0 ? 0 : (Days.Count + _leadingDays + 6) / 7;

    internal (int Week, int Weekday) Position(int index)
    {
        var position = index + _leadingDays;
        return (position / 7, position % 7);
    }

    internal string DayLabel(int index)
    {
        var date = Days[index].Date;
        return date.ToString(index == 0 || date.Day == 1 ? "MM/dd" : "%d", CultureInfo.InvariantCulture);
    }

    internal IReadOnlyDictionary<int, int> MonthMarkers()
    {
        var months = new Dictionary<int, int>();
        for (int index = 0; index < Days.Count; index++)
        {
            var date = Days[index].Date;
            if (date.Day == 1) months.Add(Position(index).Week, date.Month);
        }
        // Leave room for the next label when the first month only has a short tail.
        if (Days.Count > 0 && !months.ContainsKey(0) && !months.ContainsKey(1)) months.Add(0, Days[0].Date.Month);
        return months;
    }

    internal bool HasSameDates(UsageHeatmapData other) => Days.Count == other.Days.Count &&
        (Days.Count == 0 || Days[0].Date == other.Days[0].Date);

    internal int SelectionIndex(DateOnly? date)
    {
        if (Days.Count == 0) return -1;
        int index = date is DateOnly selected ? selected.DayNumber - Days[0].Date.DayNumber : -1;
        return index >= 0 && index < Days.Count ? index : Days.Count - 1;
    }

    internal int Move(int index, UsageCalendarSpan span, int horizontal, int vertical)
    {
        int target;
        if (span == UsageCalendarSpan.Year)
        {
            if (Position(index).Weekday + vertical is < 0 or >= 7) return index;
            target = index + horizontal * 7 + vertical;
        }
        else
        {
            target = index + horizontal + vertical * 7;
        }
        return target >= 0 && target < Days.Count ? target : index;
    }

    internal int?[] Levels(UsageHeatmapMetric metric)
    {
        var values = Days.Select(day => Value(day, metric)).ToArray();
        var peak = Units(values.Max().GetValueOrDefault());
        return values.Select(value => Level(value, peak)).ToArray();
    }

    private static decimal? Value(UsageDay day, UsageHeatmapMetric metric)
    {
        decimal? value = metric switch
        {
            UsageHeatmapMetric.Tokens => day.Tokens,
            UsageHeatmapMetric.Requests => day.Calls,
            _ => day.Cost
        };
        return value is < 0 ? null : value;
    }

    private static int? Level(decimal? value, BigInteger peak)
    {
        if (value is null) return null;
        if (value == 0) return 0;
        var scaled = Units(value.Value) * 4;
        for (int level = 1; level <= 3; level++)
            if (scaled <= peak * level) return level;
        return 4;
    }

    private static BigInteger Units(decimal value)
    {
        // Compare exact multiples of 10^-28 without overflowing decimal or rounding a quartile.
        Span<int> parts = stackalloc int[4];
        decimal.GetBits(value, parts);
        int scale = (parts[3] >> 16) & 0xff;
        var significand = ((BigInteger)(uint)parts[2] << 64) | ((BigInteger)(uint)parts[1] << 32) | (uint)parts[0];
        return significand * BigInteger.Pow(10, 28 - scale);
    }
}
