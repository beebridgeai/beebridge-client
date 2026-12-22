using System.Globalization;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BeeBridge.Core;

internal sealed class WorkspaceApi(DesktopHttp http)
{
    private const string Prefix = "/desktop/v1";
    private const int PageSize = 50;

    internal async Task<WorkspaceDirectory> ListAsync(string pat, long owner, CancellationToken token)
    {
        var data = await RequestAsync<WorkspaceDirectory>(pat, "/workspaces", token).ConfigureAwait(false);
        VerifyOwner(data.AccountId, owner);
        if (data.Items is null || data.Items.Count > 10_000) throw WorkspaceWire.Invalid();
        var ids = new HashSet<string>(StringComparer.Ordinal);
        foreach (var item in data.Items)
        {
            if (item is null || !ids.Add(item.TenantId)) throw WorkspaceWire.Invalid();
            WorkspaceWire.Validate(item);
            if (item.WorkUserId == data.AccountId) throw WorkspaceWire.Invalid();
        }
        return data;
    }

    internal async Task<WorkspaceSummary> ReadSummaryAsync(string pat, long owner, WorkspaceMembership target,
        int days, CancellationToken token)
    {
        WorkspaceWire.Validate(target);
        if (days is not (7 or 14 or 30)) throw new ArgumentOutOfRangeException(nameof(days));
        var data = await RequestAsync<WorkspaceSummary>(pat,
            FormattableString.Invariant($"/workspaces/{target.TenantId}/summary?days={days}"), token).ConfigureAwait(false);
        VerifyOwner(data.AccountId, owner);
        VerifyTarget(target, data.TenantId, data.MemberId, data.WorkUserId, data.Version);
        if (data.Days != days || !WorkspaceWire.Money(data.BalanceUsd) || !WorkspaceWire.Money(data.ReceivedUsd) ||
            !WorkspaceWire.Count(data.Requests) || !WorkspaceWire.Money(data.SpendUsd) || data.Series is null ||
            data.Series.Count > days || data.Models is null ||
            data.Series.Any(day => day is null || !DateOnly.TryParseExact(day.Date, "yyyy-MM-dd", CultureInfo.InvariantCulture,
                DateTimeStyles.None, out _) || !WorkspaceWire.Count(day.Requests) || !WorkspaceWire.Money(day.SpendUsd)) ||
            data.Series.Select(day => day.Date).Distinct(StringComparer.Ordinal).Count() != data.Series.Count ||
            data.Models.Any(model => model is null || !WorkspaceWire.Text(model.Name) || !WorkspaceWire.Money(model.SpendUsd)))
            throw WorkspaceWire.Invalid();
        return data;
    }

    internal async Task<WorkspaceKeyList> ReadKeysAsync(string pat, long owner, WorkspaceMembership target,
        Action check, CancellationToken token)
    {
        WorkspaceWire.Validate(target);
        var keys = new List<WorkspaceKey>();
        var ids = new HashSet<string>(StringComparer.Ordinal);
        int? total = null;
        string? defaultState = null, defaultGroup = null;
        for (int page = 1; page <= 10_000; page++)
        {
            check();
            var data = await RequestAsync<KeyPage>(pat,
                FormattableString.Invariant($"/workspaces/{target.TenantId}/keys?p={page}&page_size={PageSize}"), token).ConfigureAwait(false);
            VerifyOwner(data.AccountId, owner);
            VerifyTarget(target, data.TenantId, data.MemberId, data.WorkUserId, data.Version);
            if (data.Page != page || data.PageSize != PageSize || data.Items is null ||
                data.Total < 0 || data.Total > 500_000 || data.Items.Count > PageSize) throw WorkspaceWire.Invalid();
            if (total.HasValue && total != data.Total) throw WorkspaceWire.Changed();
            total = data.Total;
            if (page == 1)
            {
                defaultState = data.DefaultKeyState;
                defaultGroup = data.DefaultKeyGroup;
            }
            foreach (var item in data.Items)
            {
                if (item is null || !ids.Add(item.Uuid)) throw WorkspaceWire.Changed();
                WorkspaceWire.Validate(item);
                keys.Add(item);
            }
            if (keys.Count == total) return new(keys.AsReadOnly(), defaultState, defaultGroup);
            if (keys.Count > total || data.Items.Count != PageSize) throw WorkspaceWire.Changed();
        }
        throw WorkspaceWire.Invalid();
    }

    internal Task<WorkRequest> CreateRequestAsync(string pat, WorkRequestBody body, CancellationToken token) =>
        RequestAsync<WorkRequest>(pat, "/work-key-requests", token, body);

    internal Task<WorkExchange> ExchangeAsync(string pat, string requestId, WorkExchangeBody body, CancellationToken token) =>
        RequestAsync<WorkExchange>(pat, $"/work-key-requests/{requestId}/exchange", token, body);

    internal Task<WorkCancel> CancelAsync(string pat, string requestId, CancellationToken token) =>
        RequestAsync<WorkCancel>(pat, $"/work-key-requests/{requestId}/cancel", token, new { });

    private async Task<T> RequestAsync<T>(string pat, string path, CancellationToken token, object? body = null) where T : class
    {
        using var content = body is null ? null : JsonContent.Create(body, options: DesktopHttp.WireJson);
        var reply = await http.SendAsync(DesktopHttp.Resource, Prefix + path, token, pat, method: body is null ? null : HttpMethod.Post,
            content: content).ConfigureAwait(false);
        string? code = null;
        if (reply.IsJson && !reply.Oversized)
        {
            try
            {
                var envelope = DesktopHttp.Wire<DesktopHttp.Envelope<T>>(reply.Body);
                if (reply.Status is 200 or 201 && envelope.Success && envelope.Data is not null) return envelope.Data;
                if (!envelope.Success) code = envelope.Code;
            }
            catch (JsonException) { }
        }
        if (reply.Status == 401 && code == "UNAUTHENTICATED") throw new AccountException(AccountErrorCode.InvalidPat);
        throw new WorkspaceException((reply.Status, code) switch
        {
            (403, "DESKTOP_WORKSPACE_CONSENT_REQUIRED") => WorkspaceErrorCode.ConsentRequired,
            (404, "TENANT_MEMBERSHIP_NOT_FOUND") => WorkspaceErrorCode.MembershipMissing,
            (503, "TENANT_CACHE_PENDING") => WorkspaceErrorCode.CachePending,
            (409, "DESKTOP_WORK_KEY_CHANGED") => WorkspaceErrorCode.TargetChanged,
            (409, "DESKTOP_WORK_KEY_REQUEST_UNAVAILABLE") => WorkspaceErrorCode.RequestExpired,
            (409, _) when path.StartsWith("/work-key-requests", StringComparison.Ordinal) => WorkspaceErrorCode.TargetChanged,
            (404 or 410, _) when path.StartsWith("/work-key-requests/", StringComparison.Ordinal) && reply.IsJson => WorkspaceErrorCode.RequestExpired,
            (429, _) => WorkspaceErrorCode.RateLimited,
            (404, _) when path == "/workspaces" => WorkspaceErrorCode.Unavailable,
            (>= 500, _) => WorkspaceErrorCode.Unavailable,
            _ => WorkspaceErrorCode.InvalidResponse
        });
    }

    private static void VerifyOwner(string? id, long owner)
    {
        if (id != owner.ToString(CultureInfo.InvariantCulture))
            throw new AccountException(AccountErrorCode.AccountMismatch);
    }

    internal static void VerifyTarget(WorkspaceMembership target, string? tenant, string? member, string? work, string? version)
    {
        if (!WorkspaceWire.Matches(target, tenant, member, work, version)) throw WorkspaceWire.Changed();
    }

    private sealed record KeyPage(
        [property: JsonRequired] string AccountId, [property: JsonRequired] string TenantId,
        [property: JsonRequired] string MemberId, [property: JsonRequired] string WorkUserId,
        [property: JsonRequired] string Version, [property: JsonRequired] IReadOnlyList<WorkspaceKey> Items,
        [property: JsonRequired, JsonPropertyName("p")] int Page, [property: JsonRequired] int PageSize,
        [property: JsonRequired, JsonNumberHandling(JsonNumberHandling.AllowReadingFromString)] int Total,
        string? DefaultKeyState = null, string? DefaultKeyGroup = null);
}

internal sealed record WorkRequestBody(string TenantId,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? KeyUuid,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? KeyVersion,
    string Tool, string Delivery, string RedirectUri, string State, string CodeChallenge,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? KeySource);
internal sealed record WorkExchangeBody(string Code, string CodeVerifier, string RedirectUri);
internal sealed record WorkCancel([property: JsonRequired] bool Cancelled);
internal sealed record WorkRequest(
    [property: JsonRequired] string RequestId, [property: JsonRequired] string AuthorizationUrl,
    [property: JsonRequired] DateTimeOffset ExpiresAt);
internal sealed class WorkExchange
{
    [JsonRequired] public string? AccountId { get; init; }
    [JsonRequired] public string? TenantId { get; init; }
    [JsonRequired] public string? MemberId { get; init; }
    [JsonRequired] public string? WorkUserId { get; init; }
    [JsonRequired] public string? Version { get; init; }
    public string? KeySource { get; init; }
    [JsonRequired] public string? KeyUuid { get; init; }
    [JsonRequired] public string? KeyVersion { get; init; }
    [JsonRequired] public string? Tool { get; init; }
    [JsonRequired] public string? Delivery { get; init; }
    [JsonRequired] public string? Key { get; init; }
}
