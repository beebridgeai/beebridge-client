using System.Globalization;
using BeeBridge.Core;

namespace BeeBridge.App;

internal static class UsagePresentation
{
    public static string Money(decimal? value) => value.HasValue ? "$" + value.Value.ToString("N2", CultureInfo.InvariantCulture) : "—";
    private static string Count(long? value) => value?.ToString("N0", CultureInfo.InvariantCulture) ?? "—";

    public static UsageView FromReport(UsageReport report)
    {
        var notes = new List<string>();
        if (report.IsStale) notes.Add($"上次同步 {report.UpdatedAt.ToLocalTime():yyyy-MM-dd HH:mm}");
        if (report.SummaryIsPartial || report.CostScope is UsageMeasurementScope.Observed or UsageMeasurementScope.CompleteHours)
            notes.Add("已记录小计");
        if (report.ModelScope is UsageMeasurementScope.CompleteHours) notes.Add("模型明细仅含完整小时");
        if (report.CacheIsSampled) notes.Add("缓存率来自已记录样本");
        return new UsageView(Money(report.Cost), Count(report.Calls), Count(report.Tokens),
            report.CacheRate?.ToString("0.##", CultureInfo.InvariantCulture) is string rate ? rate + "%" : "—",
            notes.Count == 0 ? null : string.Join(" · ", notes),
            report.Models.Select(x => new ModelUsageRow(x.Id, Money(x.Cost), Count(x.Calls), Count(x.Tokens))).ToArray(),
            report.Calendar.Select(x => new UsageDayView(x.Date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture), Money(x.Cost), x.Cost)).ToArray());
    }
}
