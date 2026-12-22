using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using BeeBridge.Core;
using Xunit;

namespace BeeBridge.Core.Tests;

public sealed class WorkspaceServiceTests
{
    private const string Tenant = "a15141c1-4202-44bd-87ee-254566129112";
    private const string Member = "b15141c1-4202-44bd-87ee-254566129112";
    private const string KeyId = "c15141c1-4202-44bd-87ee-254566129112";
    private const string Version = "1234567890ab1234567890ab12345678";
    private const string RequestId = "RRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRRR";
    private static readonly string WorkSecret = "sk-" + new string('S', 48);
    private static readonly WorkspaceMembership Work = new(Tenant, "澄光科技", "member", Member, "246", "1");
    private static readonly WorkspaceKey Key = new(KeyId, "研发", "auto", "****8F2A", true, Version);

    [Fact]
    public async Task SharedServerFixtureUsesTheSameAccountAndMember()
    {
        using var sample = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "desktop-workspace.json")));
        using var fixture = new AccountFixture();
        using var account = fixture.Open();
        fixture.Respond = (request, _) => Task.FromResult<HttpResponseMessage?>(request.RequestUri!.AbsolutePath switch
        {
            "/api/user/self" => AccountFixture.Profile("person", 21),
            "/desktop/v1/workspaces" => AccountFixture.Data(sample.RootElement.GetProperty("directory")),
            var path when path.EndsWith("/keys", StringComparison.Ordinal) => AccountFixture.Data(sample.RootElement.GetProperty("keys")),
            _ => null
        });
        await fixture.LoginAsync(account);
        var member = Assert.Single((await account.ReadWorkspacesAsync()).Items);
        Assert.Equal("sk-aaaaaa****aaaa", Assert.Single(await account.ReadWorkspaceKeysAsync(member)).MaskedKey);
    }

    [Fact]
    public async Task WorkspaceConsentIsOptionalAndPreferenceIsPerPersonalAccount()
    {
        using var fixture = new AccountFixture();
        using var account = fixture.Open();
        var login = account.ConnectAsync(requestWorkspaces: true);
        var (_, fields) = await fixture.BrowserAsync();
        var discovery = Assert.Single(fixture.Requests);
        Assert.Equal("/.well-known/oauth-authorization-server", discovery.Path);
        Assert.Null(discovery.Authorization);
        Assert.Equal("member", fields["workspace_access"]);
        Assert.Equal(AccountFixture.Scope.Split(' ').Order(), fields["scope"].Split(' ').Order());
        await AccountFixture.CallbackAsync(fields);
        await login;
        Assert.Null(account.ReadPreferredWorkspace());
        account.SetPreferredWorkspace(Tenant);
        using var restored = fixture.Open();
        Assert.NotNull(restored.Restore());
        Assert.Equal(Tenant, restored.ReadPreferredWorkspace());
        fixture.NextAccount = 456;
        login = account.ConnectAsync();
        (_, fields) = await fixture.BrowserAsync();
        Assert.False(fields.ContainsKey("workspace_access"));
        await AccountFixture.CallbackAsync(fields);
        await login;
        Assert.Null(account.ReadPreferredWorkspace());
    }

    [Theory]
    [InlineData("legacy")]
    [InlineData("other-client")]
    [InlineData("wrong-issuer")]
    [InlineData("unavailable")]
    public async Task MissingWorkspaceCapabilityPreservesExistingGrantWithoutOpeningBrowser(string scenario)
    {
        using var fixture = new AccountFixture();
        using var account = fixture.Open();
        var previous = await fixture.LoginAsync(account);
        Assert.DoesNotContain(fixture.Requests, r => r.Path == "/.well-known/oauth-authorization-server");
        using var reconnect = fixture.Open(openBrowser: _ => throw new InvalidOperationException("Unexpected browser"));
        Assert.Equal(previous, reconnect.Restore());
        fixture.Respond = (request, _) =>
        {
            Assert.Null(request.Headers.Authorization);
            Assert.Equal(HttpMethod.Get, request.Method);
            Assert.Equal("/.well-known/oauth-authorization-server", request.RequestUri!.AbsolutePath);
            var body = new Dictionary<string, object>
            {
                ["issuer"] = scenario == "wrong-issuer" ? "https://invalid.example" : AccountFixture.Issuer,
                ["authorization_endpoint"] = AccountFixture.Issuer + "/oauth/authorize"
            };
            if (scenario != "legacy") body["desktop_workspace_clients_supported"] = new[]
                { scenario == "other-client" ? "beebridge-macos" : "beebridge-windows" };
            return Task.FromResult<HttpResponseMessage?>(AccountFixture.Json(body,
                scenario == "unavailable" ? HttpStatusCode.ServiceUnavailable : HttpStatusCode.OK));
        };
        var error = await Assert.ThrowsAsync<AccountException>(() => reconnect.ConnectAsync(requestWorkspaces: true));
        Assert.Equal(AccountErrorCode.WorkspaceAuthorizationUnavailable, error.Code);
        Assert.Equal(previous, reconnect.Current);
        Assert.Equal(previous, reconnect.Restore());
    }

    [Fact]
    public async Task WorkspaceReadsNeverFallBackAndRejectStaleMapping()
    {
        using var fixture = new AccountFixture();
        using var account = fixture.Open();
        await fixture.LoginAsync(account);
        string version = "1";
        fixture.Respond = (request, _) =>
        {
            Assert.Equal("Bearer " + AccountFixture.PatA, request.Headers.Authorization?.ToString());
            var path = request.RequestUri!.PathAndQuery;
            var response = path switch
            {
                "/desktop/v1/workspaces" => AccountFixture.Data(new
                {
                    account_id = "123", work_keys_enabled = true,
                    items = new[] { new { tenant_id = Tenant, name = "澄光科技", role = "member", member_id = Member, work_user_id = "246", version } }
                }),
                $"/desktop/v1/workspaces/{Tenant}/summary?days=14" => AccountFixture.Data(new
                {
                    account_id = "123", tenant_id = Tenant, member_id = Member, work_user_id = "246", version, days = 14,
                    balance_usd = "241.60000000", received_usd = "250.00", requests = "1", spend_usd = (string?)null,
                    series = new[] { new { date = "2026-12-07", requests = "1", spend_usd = (string?)null } },
                    models = new[] { new { name = "fixture-model", spend_usd = (string?)null } }
                }),
                $"/desktop/v1/workspaces/{Tenant}/keys?p=1&page_size=50" => AccountFixture.Data(new
                {
                    account_id = "123", tenant_id = Tenant, member_id = Member, work_user_id = "246", version,
                    items = new[] { new { uuid = KeyId, name = Key.Name, group = Key.Group, masked_key = Key.MaskedKey, enabled = true, version = Version } },
                    p = 1, page_size = 50, total = 1
                }),
                _ => throw new InvalidOperationException("Unexpected workspace request")
            };
            return Task.FromResult<HttpResponseMessage?>(response);
        };
        var directory = await account.ReadWorkspacesAsync();
        Assert.Equal(Work, Assert.Single(directory.Items));
        var usage = await account.ReadWorkspaceSummaryAsync(Work, 14);
        Assert.Equal("241.60000000", usage.BalanceUsd);
        Assert.Null(usage.SpendUsd);
        Assert.Null(Assert.Single(usage.Models).SpendUsd);
        Assert.Equal(Key, Assert.Single(await account.ReadWorkspaceKeysAsync(Work)));
        version = "2";
        Assert.Equal(WorkspaceErrorCode.TargetChanged,
            (await Assert.ThrowsAsync<WorkspaceException>(() => account.ReadWorkspaceSummaryAsync(Work, 14))).Code);

        fixture.Respond = (_, _) => Task.FromResult<HttpResponseMessage?>(
            AccountFixture.Json(new { success = false, code = "DESKTOP_WORKSPACE_CONSENT_REQUIRED" }, HttpStatusCode.Forbidden));
        Assert.Equal(WorkspaceErrorCode.ConsentRequired,
            (await Assert.ThrowsAsync<WorkspaceException>(() => account.ReadWorkspacesAsync())).Code);
        Assert.NotNull(account.Current);
    }

    [Theory]
    [InlineData("html", false)]
    [InlineData("unrelated-json", false)]
    [InlineData("contract-json", true)]
    public async Task OnlyContractUnauthorizedInvalidatesThePersonalGrant(string reply, bool invalidates)
    {
        using var fixture = new AccountFixture();
        using var account = fixture.Open();
        await fixture.LoginAsync(account);
        fixture.Respond = (request, _) =>
        {
            Assert.Equal("/desktop/v1/workspaces", request.RequestUri!.AbsolutePath);
            var response = reply switch
            {
                "html" => new HttpResponseMessage(HttpStatusCode.Unauthorized)
                {
                    Content = new StringContent("<html>Authorization required</html>", Encoding.UTF8, "text/html")
                },
                "unrelated-json" => AccountFixture.Json(new { success = false, code = "NOT_FOUND" }, HttpStatusCode.Unauthorized),
                _ => AccountFixture.Json(new { success = false, code = "UNAUTHENTICATED" }, HttpStatusCode.Unauthorized)
            };
            return Task.FromResult<HttpResponseMessage?>(response);
        };

        if (invalidates)
        {
            Assert.Equal(AccountErrorCode.InvalidPat,
                (await Assert.ThrowsAsync<AccountException>(() => account.ReadWorkspacesAsync())).Code);
            Assert.Null(account.Current);
            Assert.Empty(fixture.Secrets.Values);
        }
        else
        {
            Assert.Equal(WorkspaceErrorCode.InvalidResponse,
                (await Assert.ThrowsAsync<WorkspaceException>(() => account.ReadWorkspacesAsync())).Code);
            Assert.Equal(123, account.Current?.Id);
            Assert.Equal(AccountFixture.PatA, Assert.Single(fixture.Secrets.Values).Value);
        }
    }

    [Theory]
    [InlineData(ModelProtocol.Responses, "openai-response", "openai-response", true)]
    [InlineData(ModelProtocol.Responses, "openai-response", "anthropic", false)]
    [InlineData(ModelProtocol.Messages, "anthropic", "anthropic", true)]
    [InlineData(ModelProtocol.Messages, "anthropic", "openai-response", false)]
    public async Task WorkKeyMustSupportEveryFixedModelOnTheToolsProtocol(ModelProtocol protocol, string supported,
        string secondModelProtocol, bool compatible)
    {
        using var fixture = new AccountFixture();
        using var account = fixture.Open();
        await fixture.LoginAsync(account);
        int catalogRequests = 0;
        fixture.Respond = (request, _) =>
        {
            Assert.Equal("/v1/models", request.RequestUri!.AbsolutePath);
            Assert.Equal("Bearer " + WorkSecret, request.Headers.Authorization?.ToString());
            catalogRequests++;
            return Task.FromResult<HttpResponseMessage?>(AccountFixture.Json(new
            {
                data = new[]
                {
                    new { id = "fixed-a", supported_endpoint_types = new[] { supported } },
                    new { id = "fixed-b", supported_endpoint_types = new[] { secondModelProtocol } }
                }
            }));
        };

        if (compatible) await account.ValidateWorkspaceModelKeyAsync(WorkSecret, protocol, ["fixed-a", "fixed-b"], CancellationToken.None);
        else Assert.Equal(AccountErrorCode.WorkspaceFixedModelUnavailable,
            (await Assert.ThrowsAsync<AccountException>(() =>
                account.ValidateWorkspaceModelKeyAsync(WorkSecret, protocol, ["fixed-a", "fixed-b"], CancellationToken.None))).Code);

        Assert.Equal(AccountErrorCode.WorkspaceFixedModelUnavailable,
            (await Assert.ThrowsAsync<AccountException>(() =>
                account.ValidateWorkspaceModelKeyAsync(WorkSecret, protocol, ["model-not-in-this-keys-catalog"], CancellationToken.None))).Code);
        Assert.Equal(2, catalogRequests);
        Assert.Equal(AccountFixture.PatA, Assert.Single(fixture.Secrets.Values).Value);
        Assert.Equal(123, account.Current?.Id);
    }

    [Fact]
    public async Task OlderCatalogsAllowAutomaticAndCannotProveAFixedModelWithoutMetadata()
    {
        using var fixture = new AccountFixture();
        using var account = fixture.Open();
        await fixture.LoginAsync(account);
        bool priced = false;
        fixture.Respond = (request, _) =>
        {
            var response = request.RequestUri!.AbsolutePath switch
            {
                "/v1/models" => AccountFixture.Json(new { data = new[] { new { id = "older-model" } } }),
                "/api/pricing" => AccountFixture.Json(new
                {
                    success = true, data = priced
                        ? new[] { new { model_name = "older-model", supported_endpoint_types = new[] { "openai-response" } } }
                        : []
                }),
                _ => throw new InvalidOperationException("Unexpected catalog request")
            };
            return Task.FromResult<HttpResponseMessage?>(response);
        };
        await account.ValidateWorkspaceModelKeyAsync(WorkSecret, ModelProtocol.Responses, [], CancellationToken.None);
        Assert.Equal(AccountErrorCode.WorkspaceFixedModelUnavailable,
            (await Assert.ThrowsAsync<AccountException>(() =>
                account.ValidateWorkspaceModelKeyAsync(WorkSecret, ModelProtocol.Responses, ["older-model"], CancellationToken.None))).Code);
        priced = true;
        await account.ValidateWorkspaceModelKeyAsync(WorkSecret, ModelProtocol.Responses, ["older-model"], CancellationToken.None);
    }

    [Fact]
    public async Task AnOldAccountsLateWorkspaceResponseCannotReplaceTheNewAccount()
    {
        using var fixture = new AccountFixture();
        using var account = fixture.Open();
        await fixture.LoginAsync(account);
        var reading = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.Respond = async (request, _) =>
        {
            if (request.RequestUri!.AbsolutePath != "/desktop/v1/workspaces") return null;
            reading.SetResult();
            await release.Task;
            return AccountFixture.Data(new { account_id = "123", work_keys_enabled = true, items = Array.Empty<object>() });
        };

        var waiting = account.ReadWorkspacesAsync();
        await reading.Task.WaitAsync(TimeSpan.FromSeconds(5));
        try
        {
            fixture.NextAccount = 456;
            await fixture.LoginAsync(account);
        }
        finally { release.TrySetResult(); }
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => waiting);
        Assert.Equal(456, account.Current?.Id);
        Assert.Null(account.ReadPreferredWorkspace());
    }

    [Theory]
    [InlineData("ok")]
    [InlineData("cancel")]
    [InlineData("uncertain")]
    [InlineData("different-tool")]
    [InlineData("different-local-target")]
    [InlineData("expired-before-use")]
    [InlineData("expired-pat-while-visible")]
    [InlineData("expired-request-while-visible")]
    [InlineData("account-invalidated-while-visible")]
    [InlineData("account-switch-while-visible")]
    [InlineData("account-disconnect-while-visible")]
    public async Task WorkKeyBrowserConfirmationIsBoundAndExchangeIsSentOnlyOnce(string scenario)
    {
        using var fixture = new AccountFixture();
        using var account = fixture.Open();
        var snapshot = await fixture.LoginAsync(account);
        if (scenario == "expired-pat-while-visible") fixture.Clock.Now = snapshot.ExpiresAt.AddSeconds(-2);
        var requestExpiry = fixture.Clock.Now.Add(scenario == "expired-request-while-visible" ? TimeSpan.FromSeconds(2) : TimeSpan.FromMinutes(5));
        string? expectedChallenge = null;
        var callbackFields = new Dictionary<string, string>();
        int exchanges = 0;
        int cancels = 0;
        fixture.Respond = async (request, ct) =>
        {
            Assert.Equal("Bearer " + AccountFixture.PatA, request.Headers.Authorization?.ToString());
            Assert.Equal(HttpMethod.Post, request.Method);
            using var json = JsonDocument.Parse(await request.Content!.ReadAsStringAsync(ct));
            var body = json.RootElement;
            switch (request.RequestUri!.AbsolutePath)
            {
                case "/desktop/v1/work-key-requests":
                    Assert.Equal(Tenant, body.GetProperty("tenant_id").GetString());
                    Assert.Equal(KeyId, body.GetProperty("key_uuid").GetString());
                    Assert.False(body.TryGetProperty("key_source", out _));
                    Assert.Equal(Version, body.GetProperty("key_version").GetString());
                    Assert.Equal("claude", body.GetProperty("tool").GetString());
                    Assert.Equal("manual_display", body.GetProperty("delivery").GetString());
                    foreach (var key in new[] { "state", "redirect_uri" }) callbackFields[key] = body.GetProperty(key).GetString()!;
                    expectedChallenge = body.GetProperty("code_challenge").GetString();
                    return AccountFixture.Data(new { request_id = RequestId, authorization_url = $"{AccountFixture.Issuer}/desktop/work-key/confirm?request_id={RequestId}",
                        expires_at = requestExpiry });
                case $"/desktop/v1/work-key-requests/{RequestId}/exchange":
                    exchanges++;
                    Assert.Equal(AccountFixture.Code, body.GetProperty("code").GetString());
                    Assert.Equal(callbackFields["redirect_uri"], body.GetProperty("redirect_uri").GetString());
                    var verifier = body.GetProperty("code_verifier").GetString()!;
                    Assert.Equal(expectedChallenge, Convert.ToBase64String(SHA256.HashData(Encoding.ASCII.GetBytes(verifier))).TrimEnd('=').Replace('+', '-').Replace('/', '_'));
                    if (scenario == "uncertain") return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
                    return AccountFixture.Data(new { account_id = "123", tenant_id = Tenant, member_id = Member,
                        work_user_id = "246", version = "1", key_uuid = KeyId, key_version = Version,
                        tool = scenario == "different-tool" ? "codex" : "claude", delivery = "manual_display", key = WorkSecret });
                case $"/desktop/v1/work-key-requests/{RequestId}/cancel":
                    cancels++;
                    Assert.Empty(body.EnumerateObject());
                    return AccountFixture.Data(new { cancelled = true });
                default:
                    throw new InvalidOperationException("Unexpected workspace request");
            }
        };
        using var cancel = new CancellationTokenSource();
        var flow = account.AuthorizeWorkKeyAsync(Work, Key, WorkKeyTool.Claude, WorkKeyDelivery.ManualDisplay, cancel.Token);
        var (uri, _) = await fixture.BrowserAsync();
        Assert.Equal($"{AccountFixture.Issuer}/desktop/work-key/confirm?request_id={RequestId}", uri.AbsoluteUri);
        if (scenario == "cancel")
        {
            await cancel.CancelAsync();
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => flow);
        }
        else
        {
            await AccountFixture.CallbackAsync(callbackFields);
            if (scenario is "ok" or "different-local-target" or "expired-before-use" || scenario.EndsWith("-while-visible", StringComparison.Ordinal))
            {
                using var grant = await flow;
                if (scenario.EndsWith("-while-visible", StringComparison.Ordinal))
                    await VerifyDisplayLifetimeAsync(grant);
                else if (scenario == "ok") Assert.Equal(WorkSecret, Take(Key));
                else if (scenario == "different-local-target")
                    Assert.Equal(WorkspaceErrorCode.TargetChanged,
                        Assert.Throws<WorkspaceException>(() => Take(Key with { Uuid = Guid.NewGuid().ToString("D") })).Code);
                else
                {
                    fixture.Clock.Now = fixture.Clock.Now.AddSeconds(61);
                    Assert.Equal(WorkspaceErrorCode.RequestExpired, Assert.Throws<WorkspaceException>(() => Take(Key)).Code);
                }
                if (!scenario.EndsWith("-while-visible", StringComparison.Ordinal)) Assert.Throws<WorkspaceException>(() => Take(Key));

                string Take(WorkspaceKey candidate) =>
                    grant.TakeKey(123, Work, candidate, WorkKeyTool.Claude, WorkKeyDelivery.ManualDisplay, CancellationToken.None);

                async Task VerifyDisplayLifetimeAsync(AuthorizedWorkKey displayed)
                {
                    var expected = scenario switch
                    {
                        "expired-pat-while-visible" => snapshot.ExpiresAt,
                        "expired-request-while-visible" => requestExpiry,
                        _ => fixture.Clock.Now.AddSeconds(60)
                    };
                    Assert.Equal(expected, displayed.ExpiresAt);
                    Assert.Equal(WorkSecret, Take(Key));
                    Assert.False(displayed.DisplayLifetime.IsCancellationRequested);
                    var revoked = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                    using var subscription = displayed.DisplayLifetime.Register(() => revoked.TrySetResult());
                    if (scenario == "account-invalidated-while-visible")
                    {
                        fixture.Respond = (_, _) => Task.FromResult<HttpResponseMessage?>(AccountFixture.Json(
                            new { success = false, code = "UNAUTHENTICATED" }, HttpStatusCode.Unauthorized));
                        var failure = await Assert.ThrowsAsync<AccountException>(() => account.ReadWorkspacesAsync());
                        Assert.Equal(AccountErrorCode.InvalidPat, failure.Code);
                    }
                    else if (scenario == "account-switch-while-visible")
                    {
                        fixture.Respond = null;
                        fixture.NextAccount = 456;
                        var switching = account.ConnectAsync();
                        var (_, fields) = await fixture.BrowserAsync();
                        await revoked.Task.WaitAsync(TimeSpan.FromSeconds(1));
                        await AccountFixture.CallbackAsync(fields);
                        Assert.Equal(456, (await switching).Id);
                    }
                    else if (scenario == "account-disconnect-while-visible") account.Disconnect();
                    await revoked.Task.WaitAsync(TimeSpan.FromSeconds(4));
                }
            }
            else
            {
                var expected = scenario == "uncertain" ? WorkspaceErrorCode.ExchangeUncertain : WorkspaceErrorCode.InvalidResponse;
                Assert.Equal(expected, (await Assert.ThrowsAsync<WorkspaceException>(() => flow)).Code);
            }
        }
        Assert.Equal(scenario == "cancel" ? 0 : 1, exchanges);
        Assert.Equal(scenario is "ok" or "different-local-target" or "expired-before-use" || scenario.EndsWith("-while-visible", StringComparison.Ordinal)
            ? 0 : 1, cancels);
        Assert.DoesNotContain(fixture.Secrets.Values.Values, value => value.Contains(WorkSecret, StringComparison.Ordinal));
    }
}
