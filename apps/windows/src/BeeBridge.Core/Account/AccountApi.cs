using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace BeeBridge.Core;

internal sealed partial class AccountApi(DesktopHttp http)
{
    private const int PageSize = 100;
    private static readonly HashSet<string> InvalidPatCodes = new(StringComparer.Ordinal)
    {
        "ACCESS_TOKEN_EXPIRED", "AUTH_TOKEN_EXPIRED", "AUTH_UNAUTHORIZED", "AUTH_SESSION_REVOKED"
    };

    internal async Task<Profile> ReadProfileAsync(string pat, CancellationToken ct, bool forUsage = false)
    {
        var (profile, serverDate) = await ReadAsync<Profile>("/api/user/self", pat, ct, limit: 65_536, forUsage: forUsage).ConfigureAwait(false);
        if (profile.Id <= 0 || profile.Username is null) throw new AccountException(AccountErrorCode.InvalidResponse);
        return profile with { ServerDate = serverDate };
    }

    internal async Task<decimal?> ReadQuotaPerUsdAsync(CancellationToken ct)
    {
        var (status, _) = await ReadAsync<Status>("/api/status", null, ct, limit: 131_072).ConfigureAwait(false);
        var value = status.QuotaPerUnit;
        if (value.ValueKind == JsonValueKind.Number && value.TryGetDecimal(out var number) && number > 0) return number;
        if (value.ValueKind == JsonValueKind.String && value.GetString() is { Length: <= 128 } text &&
            QuotaPattern().IsMatch(text) && decimal.TryParse(text, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var ratio) &&
            ratio > 0) return ratio;
        return null;
    }

    internal async Task<IReadOnlyList<AccountKey>> ReadKeysAsync(string pat, DateTimeOffset now, Action checkSession, CancellationToken ct)
    {
        var keys = new Dictionary<long, AccountKey>();
        var end = int.MaxValue;
        for (var page = 1; page <= end; page++)
        {
            checkSession();
            var path = FormattableString.Invariant($"/api/token/?p={page}&page_size={PageSize}");
            var (result, _) = await ReadAsync<KeyPage>(path, pat, ct).ConfigureAwait(false);
            checkSession();
            var items = result.Items ?? [];
            if (result.Page != page || result.PageSize != PageSize || result.Total < 0 || items.Length > PageSize)
                throw new AccountException(AccountErrorCode.InvalidResponse);
            end = Math.Min(end, (Math.Max(1, result.Total) - 1) / PageSize + 1);
            if (items.Length == 0 && page < end) throw new AccountException(AccountErrorCode.InvalidResponse);
            foreach (var item in items)
            {
                if (item is null || item.Id <= 0 || item.Key is null || item.Name is null)
                    throw new AccountException(AccountErrorCode.InvalidResponse);
                var masked = MaskPattern().IsMatch(item.Key);
                var rawKey = AccountCredentialFormat.ModelKey(item.Key);
                var exposesKey = !masked && item.Key.Length > 0 && (item.Name.Contains(item.Key, StringComparison.Ordinal) ||
                    (rawKey is not null && item.Name.Contains(rawKey[3..], StringComparison.Ordinal)));
                var safeName = exposesKey
                    ? item.Id.ToString(CultureInfo.InvariantCulture) : SafeLabel(item.Name, item.Id, pat);
                var usable = item.Status == 1 && (item.ExpiredTime == -1 || item.ExpiredTime > now.ToUnixTimeSeconds()) &&
                    (item.UnlimitedQuota || item.RemainQuota > 0);
                keys.TryAdd(item.Id, new AccountKey(item.Id, safeName, masked ? item.Key : "**********", usable));
            }
        }
        return Array.AsReadOnly(keys.Values.ToArray());
    }

    internal async Task<string> RevealKeyAsync(string pat, long id, CancellationToken ct)
    {
        if (id <= 0) throw new AccountException(AccountErrorCode.InvalidKeySelection);
        var (response, _) = await ReadAsync<RevealedKey>(FormattableString.Invariant($"/api/token/{id}/key"), pat, ct, HttpMethod.Post)
            .ConfigureAwait(false);
        return AccountCredentialFormat.ModelKey(response.Key) ?? throw new AccountException(AccountErrorCode.InvalidResponse);
    }

    internal async Task<IReadOnlyList<string>> ReadModelsAsync(string key, ModelProtocol protocol, Action checkSession, CancellationToken ct)
    {
        if (!Enum.IsDefined(protocol)) throw new AccountException(AccountErrorCode.InvalidKeySelection);
        var catalog = await ReadKeyCatalogAsync(key, ct).ConfigureAwait(false);
        checkSession();
        if (catalog.Rows.Count == 0) return Array.Empty<string>();
        AccountModelCatalog? pricing = null;
        if (protocol is (ModelProtocol.Responses or ModelProtocol.ChatCompletions) && catalog.Rows.Values.Any(types => types is null))
        {
            try
            {
                var reply = await http.SendAsync(DesktopHttp.Resource, "/api/pricing", ct).ConfigureAwait(false);
                if (reply is { Status: 200, IsJson: true, Oversized: false }) pricing = AccountModelCatalog.Read(reply.Body, null);
            }
            catch (AccountException) { }
        }
        return catalog.VerifiedModels(protocol, pricing);
    }

    internal async Task ValidateModelKeyAsync(string key, CancellationToken ct) =>
        _ = await ReadKeyCatalogAsync(key, ct).ConfigureAwait(false);

    private async Task<AccountModelCatalog> ReadKeyCatalogAsync(string key, CancellationToken ct)
    {
        var response = await http.SendAsync(DesktopHttp.Resource, "/v1/models", ct, key).ConfigureAwait(false);
        switch (response.Status)
        {
            case 401 or 402 or 403: throw new AccountException(AccountErrorCode.ModelKeyRejected);
            case 429 or >= 500: throw new AccountException(AccountErrorCode.Unavailable);
            case < 200 or >= 300: throw new AccountException(AccountErrorCode.RequestRejected);
        }
        if (response.Oversized || !response.IsJson) throw new AccountException(AccountErrorCode.InvalidResponse);
        return AccountModelCatalog.Read(response.Body, key);
    }

    private async Task<(T Data, DateTimeOffset? ServerDate)> ReadAsync<T>(string path, string? pat, CancellationToken ct, HttpMethod? method = null,
        int limit = DesktopHttp.AccountLimit, bool forUsage = false)
    {
        if (pat is not null && !AccountCredentialFormat.IsPat(pat)) throw new AccountException(AccountErrorCode.InvalidPat);
        // The scoped PAT identifies the user on this origin. No browser cookies or New-Api-User override are needed.
        var reply = await http.SendAsync(DesktopHttp.Resource, path, ct, pat, limit, method).ConfigureAwait(false);
        if (pat is not null && reply.Status is 401 or 403)
        {
            string? code = null;
            if (reply.IsJson && !reply.Oversized)
            {
                try
                {
                    var error = DesktopHttp.Wire<DesktopHttp.Envelope<JsonElement>>(reply.Body);
                    if (!error.Success) code = error.Code;
                }
                catch (JsonException) { }
            }
            if (reply.Status == 401 && (forUsage || code is not null && InvalidPatCodes.Contains(code)))
                throw new AccountException(AccountErrorCode.InvalidPat);
            if (reply.Status == 403 && (forUsage || code == "ACCESS_TOKEN_SCOPE_DENIED"))
                throw new AccountException(AccountErrorCode.ScopeDenied);
        }
        if (reply.Status == 429 || reply.Status >= 500) throw new AccountException(AccountErrorCode.Unavailable);
        if (reply.Status is < 200 or >= 300) throw new AccountException(AccountErrorCode.RequestRejected);
        if (!reply.IsJson || reply.Oversized) throw new AccountException(AccountErrorCode.InvalidResponse);
        try
        {
            var body = DesktopHttp.Wire<DesktopHttp.Envelope<T>>(reply.Body);
            if (!body.Success) throw new AccountException(AccountErrorCode.RequestRejected);
            return (body.Data ?? throw new JsonException(), reply.ServerDate);
        }
        catch (JsonException) { throw new AccountException(AccountErrorCode.InvalidResponse); }
    }

    private static string SafeLabel(string? label, long id, string secret)
    {
        var trimmed = label?.Trim();
        return string.IsNullOrEmpty(trimmed) || trimmed.Contains(secret, StringComparison.Ordinal) || trimmed.Any(char.IsControl)
            ? id.ToString(CultureInfo.InvariantCulture) : trimmed;
    }

    internal sealed record Profile([property: JsonRequired] long Id, [property: JsonRequired] string? Username,
        string? DisplayName, [property: JsonRequired] long Quota)
    {
        internal DateTimeOffset? ServerDate { get; init; }

        internal string Label(string pat) => SafeLabel(
            string.IsNullOrWhiteSpace(DisplayName) || DisplayName.Contains(pat, StringComparison.Ordinal) || DisplayName.Any(char.IsControl)
                ? Username : DisplayName, Id, pat);
    }

    private sealed record Status(JsonElement QuotaPerUnit);
    private sealed record KeyPage([property: JsonRequired] int Page, [property: JsonRequired] int PageSize,
        [property: JsonRequired] int Total, KeyWire[]? Items);
    private sealed record KeyWire([property: JsonRequired] long Id, [property: JsonRequired] string? Name,
        [property: JsonRequired] string? Key, [property: JsonRequired] int Status, [property: JsonRequired] long ExpiredTime,
        [property: JsonRequired] long RemainQuota, [property: JsonRequired] bool UnlimitedQuota);
    private sealed record RevealedKey([property: JsonRequired] string? Key);

    [GeneratedRegex(@"\A(?:\*{1,4}|[a-zA-Z0-9]{2}\*{4}[a-zA-Z0-9]{2}|[a-zA-Z0-9]{4}\*{10}[a-zA-Z0-9]{4})\z")]
    private static partial Regex MaskPattern();

    [GeneratedRegex(@"\A[0-9]+(?:\.[0-9]+)?\z")]
    private static partial Regex QuotaPattern();
}
