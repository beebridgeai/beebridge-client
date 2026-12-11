using System.Globalization;
using System.Text.Json;

namespace BeeBridge.Core;

// Called under DesktopAccountService's state lock so stale requests cannot publish or rewrite cache files.
internal sealed class UsageCache(string directory)
{
    private const int FileLimit = 1_048_576;
    private readonly Dictionary<Key, long> writtenOrder = [];
    private readonly HashSet<(long Id, Guid Auth)> failedPurge = [];

    internal readonly record struct Key(long AccountId, Guid CredentialId, UsageRange Range, UsageCalendarSpan? Span)
    {
        internal string FileName => $"{Prefix(AccountId, CredentialId)}{Range}-{Span?.ToString() ?? "overview"}.json";
    }

    internal UsageReport? Read(Key key, UsageWindow requested, long now, decimal? ratio)
    {
        if (failedPurge.Contains((key.AccountId, key.CredentialId))) return null;
        try
        {
            var saved = AccountFiles.Read<Entry>(Path.Combine(directory, key.FileName), FileLimit);
            if (saved is not { Report: { } report } || saved.CredentialId != key.CredentialId || saved.QuotaPerUsd != ratio ||
                report.AccountId != key.AccountId || report.Range != key.Range || report.Daily is null || report.Calendar is null ||
                report.Hourly is null || report.Models is null || report.CacheRate is < 0 or > 100) return null;
            var measured = report.UpdatedAt.ToUnixTimeSeconds();
            if (measured > now || UsageTime.DateAt(measured) != UsageTime.DateAt(now)) return null;
            var original = UsageTime.ForRange(key.Range, measured);
            if (report.StartTimestamp != original.Start || report.EndTimestamp != original.End || original.End > requested.End ||
                (key.Range == UsageRange.Last24Hours ? original.End < requested.Start : original.Start != requested.Start)) return null;
            if (!report.Daily.Select(day => day.Date).SequenceEqual(original.Dates())) return null;
            var dates = key.Span is UsageCalendarSpan span ? UsageTime.ForCalendar(span, measured).Dates() : Enumerable.Empty<DateOnly>();
            if (!report.Calendar.Select(day => day.Date).SequenceEqual(dates)) return null;
            return report with
            {
                IsStale = true, Daily = Array.AsReadOnly(report.Daily.ToArray()), Calendar = Array.AsReadOnly(report.Calendar.ToArray()),
                Hourly = Array.AsReadOnly(report.Hourly.ToArray()), Models = Array.AsReadOnly(report.Models.ToArray())
            };
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or ArgumentException or NullReferenceException)
        {
            return null;
        }
    }

    internal void Write(Key key, UsageReport report, decimal? ratio, long order)
    {
        if (writtenOrder.GetValueOrDefault(key) > order) return;
        writtenOrder[key] = order;
        try { AccountFiles.Write(Path.Combine(directory, key.FileName), new Entry(key.CredentialId, ratio, report)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    internal void Purge(long accountId, Guid credentialId)
    {
        foreach (var key in writtenOrder.Keys.Where(key => key.AccountId == accountId && key.CredentialId == credentialId).ToArray())
            writtenOrder.Remove(key);
        try
        {
            foreach (var path in Directory.EnumerateFiles(directory, Prefix(accountId, credentialId) + "*")) File.Delete(path);
            failedPurge.Remove((accountId, credentialId));
        }
        catch (DirectoryNotFoundException) { }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { failedPurge.Add((accountId, credentialId)); }
    }

    private static string Prefix(long accountId, Guid credentialId) => $"{accountId.ToString(CultureInfo.InvariantCulture)}-{credentialId:N}-";

    private sealed record Entry(Guid CredentialId, decimal? QuotaPerUsd, UsageReport Report);
}
