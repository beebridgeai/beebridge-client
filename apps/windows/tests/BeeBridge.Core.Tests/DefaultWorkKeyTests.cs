using System.Net;
using System.Text.Json;
using System.Text.Json.Nodes;
using BeeBridge.Core;
using Xunit;

namespace BeeBridge.Core.Tests;

public sealed class DefaultWorkKeyTests
{
    private const long Owner = 21;
    private const string RequestId = "RRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRR";
    private static readonly string SyntheticKey = "sk-" + new string('A', 48);

    [Theory]
    [InlineData("eligible", "auto", false, true)]
    [InlineData("eligible", "auto", true, false)]
    [InlineData("eligible", "direct", false, false)]
    [InlineData("eligible", null, false, false)]
    [InlineData(null, null, false, false)]
    [InlineData("available", "auto", false, false)]
    [InlineData("disabled", "auto", false, false)]
    [InlineData("expired", "auto", false, false)]
    [InlineData("exhausted", "auto", false, false)]
    [InlineData("revoked", "auto", false, false)]
    [InlineData("group_unavailable", "auto", false, false)]
    [InlineData("pending", "auto", false, false)]
    [InlineData("unavailable", "auto", false, false)]
    [InlineData("unknown", "auto", false, false)]
    public async Task OnlyAnEmptyListWithExplicitAutoEligibilityAllowsCreating(string? state, string? group, bool hasKeys, bool eligible)
    {
        var data = Sample()[hasKeys ? "created" : "eligible"]!.AsObject();
        SetOptional(data, "default_key_state", state);
        SetOptional(data, "default_key_group", group);
        var membership = Membership(data);
        using var fixture = new AccountFixture();
        using var account = await ConnectAsync(fixture);
        fixture.Respond = (request, _) =>
        {
            Assert.Equal(HttpMethod.Get, request.Method);
            Assert.Equal($"/desktop/v1/workspaces/{membership.TenantId}/keys?p=1&page_size=50", request.RequestUri!.PathAndQuery);
            return Task.FromResult<HttpResponseMessage?>(AccountFixture.Data(data));
        };

        var keys = await account.ReadWorkspaceKeyListAsync(membership);
        Assert.Equal(eligible, keys.CanCreateDefault);
        Assert.Equal(state, keys.DefaultKeyState);
        Assert.Equal(group, keys.DefaultKeyGroup);
        Assert.Equal(hasKeys ? 1 : 0, keys.Items.Count);
        if (!eligible)
        {
            var error = await Assert.ThrowsAsync<WorkspaceException>(() =>
                account.AuthorizeWorkKeyAsync(membership, null, WorkKeyTool.Codex, WorkKeyDelivery.Configure));
            Assert.Equal(WorkspaceErrorCode.TargetChanged, error.Code);
        }
        Assert.DoesNotContain(fixture.Requests, request => request.Path.Contains("work-key-requests", StringComparison.Ordinal));
    }

    [Theory]
    [InlineData("configure", null)]
    [InlineData("manual_display", null)]
    [InlineData("denied", WorkspaceErrorCode.Denied)]
    [InlineData("group", WorkspaceErrorCode.TargetChanged)]
    [InlineData("name", WorkspaceErrorCode.TargetChanged)]
    [InlineData("version", WorkspaceErrorCode.TargetChanged)]
    [InlineData("member", WorkspaceErrorCode.TargetChanged)]
    [InlineData("uuid", WorkspaceErrorCode.TargetChanged)]
    [InlineData("wrong-source", WorkspaceErrorCode.InvalidResponse)]
    [InlineData("changed", WorkspaceErrorCode.TargetChanged)]
    [InlineData("pending", WorkspaceErrorCode.CachePending)]
    [InlineData("uncertain", WorkspaceErrorCode.ExchangeUncertain)]
    [InlineData("pending-create", WorkspaceErrorCode.CachePending)]
    [InlineData("pending-read", WorkspaceErrorCode.CachePending)]
    public async Task BrowserCreationUsesTheRealKeyFromTheVerifiedReadback(string scenario, WorkspaceErrorCode? failure)
    {
        var sample = Sample();
        var eligible = sample["eligible"]!.AsObject();
        var created = sample["created"]!.AsObject();
        var membership = Membership(eligible);
        var key = created["items"]![0]!.AsObject();
        string uuid = key["uuid"]!.GetValue<string>();
        string version = key["version"]!.GetValue<string>();
        if (scenario == "group") key["group"] = "other";
        if (scenario == "name") key["name"] = "另一把工作 Key";
        if (scenario == "version") key["version"] = new string('0', 32);
        if (scenario == "uuid") key["uuid"] = Guid.NewGuid().ToString("D");
        if (scenario == "member") created["member_id"] = Guid.NewGuid().ToString("D");
        bool manual = scenario == "manual_display";
        string toolName = manual ? "claude" : "codex";
        string deliveryName = manual ? "manual_display" : "configure";
        var tool = manual ? WorkKeyTool.Claude : WorkKeyTool.Codex;
        var delivery = manual ? WorkKeyDelivery.ManualDisplay : WorkKeyDelivery.Configure;
        using var fixture = new AccountFixture();
        using var account = await ConnectAsync(fixture);
        var actions = new List<string>();
        var callback = new Dictionary<string, string>();
        fixture.Respond = async (request, ct) =>
        {
            var path = request.RequestUri!.PathAndQuery;
            Assert.Equal("Bearer " + AccountFixture.PatB, request.Headers.Authorization?.ToString());
            switch (path)
            {
                case var keys when keys == $"/desktop/v1/workspaces/{membership.TenantId}/keys?p=1&page_size=50":
                    Assert.Equal(HttpMethod.Get, request.Method);
                    actions.Add("keys");
                    if (actions.Count == 1) return AccountFixture.Data(eligible);
                    return scenario == "pending-read" ? CachePending() : AccountFixture.Data(created);
                case "/desktop/v1/work-key-requests":
                    actions.Add("create");
                    Assert.Equal(HttpMethod.Post, request.Method);
                    using (var json = JsonDocument.Parse(await request.Content!.ReadAsStringAsync(ct)))
                    {
                        var body = json.RootElement;
                        Assert.Equal(sample["request"]!.AsObject().Select(item => item.Key).Order(),
                            body.EnumerateObject().Select(item => item.Name).Order());
                        Assert.Equal(membership.TenantId, body.GetProperty("tenant_id").GetString());
                        Assert.Equal("create_default", body.GetProperty("key_source").GetString());
                        Assert.Equal(toolName, body.GetProperty("tool").GetString());
                        Assert.Equal(deliveryName, body.GetProperty("delivery").GetString());
                        foreach (var field in new[] { "redirect_uri", "state" }) callback[field] = body.GetProperty(field).GetString()!;
                        Assert.Equal("/beebridge/callback", new Uri(callback["redirect_uri"]).AbsolutePath);
                    }
                    if (scenario == "pending-create") return CachePending();
                    return AccountFixture.Data(new { request_id = RequestId, authorization_url = BrowserUrl,
                        expires_at = fixture.Clock.Now.AddMinutes(5) });
                case $"/desktop/v1/work-key-requests/{RequestId}/exchange":
                    actions.Add("exchange");
                    Assert.Equal(HttpMethod.Post, request.Method);
                    Assert.Equal(new[] { "keys", "create", "exchange" }, actions);
                    if (scenario == "pending") return CachePending();
                    if (scenario == "uncertain") return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
                    if (scenario == "changed") return AccountFixture.Json(new { success = false, code = "DESKTOP_WORK_KEY_CHANGED" }, HttpStatusCode.Conflict);
                    return AccountFixture.Data(new
                    {
                        account_id = "21", tenant_id = membership.TenantId, member_id = membership.MemberId,
                        work_user_id = membership.WorkUserId, version = membership.Version,
                        key_source = scenario == "wrong-source" ? "existing" : "create_default",
                        key_uuid = uuid, key_version = version, tool = toolName, delivery = deliveryName, key = SyntheticKey
                    });
                case $"/desktop/v1/work-key-requests/{RequestId}/cancel":
                    actions.Add("cancel");
                    return AccountFixture.Data(new { cancelled = true });
                default:
                    throw new InvalidOperationException("Unexpected work-key request");
            }
        };

        var flow = account.AuthorizeWorkKeyAsync(membership, null, tool, delivery);
        if (scenario != "pending-create")
        {
            var (uri, _) = await fixture.BrowserAsync();
            Assert.Equal(BrowserUrl, uri.AbsoluteUri);
            Assert.Equal(new[] { "keys", "create" }, actions);
            string? denial = scenario == "denied"
                ? $"state={callback["state"]}&iss={Uri.EscapeDataString(AccountFixture.Issuer)}&error=access_denied" : null;
            await AccountFixture.CallbackAsync(callback, denial);
        }
        if (failure is { } expected) Assert.Equal(expected, (await Assert.ThrowsAsync<WorkspaceException>(() => flow)).Code);
        else
        {
            using var grant = await flow;
            Assert.True(grant.CreatedDefault);
            Assert.Equal(uuid, grant.Key.Uuid);
            Assert.Equal(version, grant.Key.Version);
            Assert.Equal(WorkspaceKeyList.DefaultKeyName, grant.Key.Name);
            Assert.Equal("auto", grant.Key.Group);
            Assert.Equal(SyntheticKey, grant.TakeKey(Owner, membership, grant.Key, tool, delivery, CancellationToken.None));
            Assert.Throws<WorkspaceException>(() => grant.TakeKey(Owner, membership, grant.Key, tool, delivery, CancellationToken.None));
        }
        string[] expectedActions = scenario switch
        {
            "pending-create" => ["keys", "create"],
            "denied" => ["keys", "create", "cancel"],
            "pending" or "uncertain" => ["keys", "create", "exchange"],
            "wrong-source" or "changed" => ["keys", "create", "exchange", "cancel"],
            _ => ["keys", "create", "exchange", "keys"]
        };
        Assert.Equal(expectedActions, actions);
        Assert.DoesNotContain(fixture.Secrets.Values.Values, value => value.Contains(SyntheticKey, StringComparison.Ordinal));
    }

    [Fact]
    public async Task LostCallbackMustReadKeysBeforeAnotherDefaultRequest()
    {
        var sample = Sample();
        var membership = Membership(sample["eligible"]!.AsObject());
        using var fixture = new AccountFixture();
        using var signedIn = await ConnectAsync(fixture);
        using var account = fixture.Open(callbackTimeout: TimeSpan.FromMilliseconds(200));
        Assert.NotNull(account.Restore());
        var actions = new List<string>();
        bool created = false;
        fixture.Respond = (request, _) =>
        {
            var path = request.RequestUri!.AbsolutePath;
            if (path.EndsWith("/keys", StringComparison.Ordinal))
            {
                Assert.Equal(HttpMethod.Get, request.Method);
                actions.Add("read");
                return Task.FromResult<HttpResponseMessage?>(AccountFixture.Data(sample[created ? "created" : "eligible"]));
            }
            Assert.Equal(HttpMethod.Post, request.Method);
            if (path == "/desktop/v1/work-key-requests")
            {
                actions.Add("create");
                return Task.FromResult<HttpResponseMessage?>(AccountFixture.Data(new { request_id = RequestId, authorization_url = BrowserUrl,
                    expires_at = fixture.Clock.Now.AddMinutes(5) }));
            }
            Assert.Equal($"/desktop/v1/work-key-requests/{RequestId}/cancel", path);
            actions.Add("cancel");
            return Task.FromResult<HttpResponseMessage?>(AccountFixture.Data(new { cancelled = true }));
        };

        var pending = account.AuthorizeWorkKeyAsync(membership, null, WorkKeyTool.Codex, WorkKeyDelivery.Configure);
        await fixture.BrowserAsync();
        var uncertain = await Assert.ThrowsAsync<WorkspaceException>(() => pending);
        Assert.Equal(WorkspaceErrorCode.ExchangeUncertain, uncertain.Code);
        Assert.Equal(new[] { "read", "create", "cancel" }, actions);
        created = true;
        var changed = await Assert.ThrowsAsync<WorkspaceException>(() =>
            account.AuthorizeWorkKeyAsync(membership, null, WorkKeyTool.Codex, WorkKeyDelivery.Configure));
        Assert.Equal(WorkspaceErrorCode.TargetChanged, changed.Code);
        Assert.Equal(new[] { "read", "create", "cancel", "read" }, actions);
    }

    private static string BrowserUrl => $"{AccountFixture.Issuer}/desktop/work-key/confirm?request_id={RequestId}";

    private static async Task<DesktopAccountService> ConnectAsync(AccountFixture fixture)
    {
        fixture.NextAccount = Owner;
        fixture.Respond = (request, _) => Task.FromResult<HttpResponseMessage?>(request.RequestUri!.AbsolutePath == "/api/user/self"
            ? AccountFixture.Profile("fixture", Owner) : null);
        var account = fixture.Open();
        await fixture.LoginAsync(account);
        return account;
    }

    private static WorkspaceMembership Membership(JsonObject page) => new(page["tenant_id"]!.GetValue<string>(), "合成企业", "member",
        page["member_id"]!.GetValue<string>(), page["work_user_id"]!.GetValue<string>(), page["version"]!.GetValue<string>());

    private static JsonObject Sample() => JsonNode.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "desktop-default-work-key.json")))!.AsObject();

    private static HttpResponseMessage CachePending() => AccountFixture.Json(new { success = false, code = "TENANT_CACHE_PENDING" }, HttpStatusCode.ServiceUnavailable);

    private static void SetOptional(JsonObject page, string field, string? value)
    {
        if (value is null) page.Remove(field);
        else page[field] = value;
    }
}
