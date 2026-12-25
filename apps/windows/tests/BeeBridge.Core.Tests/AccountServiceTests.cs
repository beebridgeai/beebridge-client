using System.Net;
using System.Security.Cryptography;
using System.Text;
using BeeBridge.Core;
using Xunit;

namespace BeeBridge.Core.Tests;

public sealed class AccountServiceTests
{
    [Theory]
    [InlineData(false, "beebridge://open")]
    [InlineData(true, "beebridge-preview://open")]
    public async Task BrowserOAuthVerifiesCallbackThenExchangesOnceAndRestoresWithoutNetwork(bool preview, string link)
    {
        using var fixture = new AccountFixture();
        Dictionary<string, string>? form = null;
        fixture.Respond = async (request, ct) =>
        {
            if (request.RequestUri!.AbsolutePath == "/oauth/token")
            {
                Assert.Null(request.Headers.Authorization);
                Assert.Equal(HttpMethod.Post, request.Method);
                form = AccountFixture.Fields(await request.Content!.ReadAsStringAsync(ct));
            }
            return null;
        };
        var service = fixture.Open(preview: preview);
        var login = service.ConnectAsync();
        var (url, fields) = await fixture.BrowserAsync();
        Assert.Equal("https://beeaicloud.com/oauth/authorize", url.GetLeftPart(UriPartial.Path));
        Assert.Equal("beebridge-windows", fields["client_id"]);
        Assert.Equal("S256", fields["code_challenge_method"]);
        Assert.Equal("code", fields["response_type"]);
        Assert.Equal(AccountFixture.Resource, fields["resource"]);
        Assert.Equal(43, fields["state"].Length);
        Assert.Equal(43, fields["code_challenge"].Length);
        Assert.Equal(AccountFixture.Scope.Split(' ').Order(), fields["scope"].Split(' ').Order());
        var redirect = new Uri(fields["redirect_uri"]);
        Assert.Equal("http", redirect.Scheme);
        Assert.Equal("127.0.0.1", redirect.Host);
        Assert.Equal("/beebridge/callback", redirect.AbsolutePath);
        Assert.InRange(redirect.Port, 1024, 65535);
        var good = $"state={fields["state"]}&iss={Uri.EscapeDataString(AccountFixture.Issuer)}&code={AccountFixture.Code}";
        Assert.StartsWith("HTTP/1.1 400", await AccountFixture.CallbackAsync(fields, good + "&iss=duplicate"));
        Assert.StartsWith("HTTP/1.1 400", await AccountFixture.CallbackAsync(fields, good.Replace(fields["state"], new string('Z', 43))));
        Assert.StartsWith("HTTP/1.1 400", await AccountFixture.CallbackAsync(fields, good.Replace("beeaicloud.com", "example.invalid")));
        Assert.StartsWith("HTTP/1.1 400", await AccountFixture.CallbackAsync(fields, good, host: $"localhost:{redirect.Port}"));
        Assert.StartsWith("HTTP/1.1 400", await AccountFixture.CallbackAsync(fields, good, path: "/different"));
        Assert.Empty(fixture.Requests);
        var response = await AccountFixture.CallbackAsync(fields);
        Assert.StartsWith("HTTP/1.1 200", response);
        Assert.Contains("<h1>授权成功</h1>", response);
        Assert.Contains($"href=\"{link}\"", response);
        Assert.Contains("</html>", response);
        Assert.DoesNotContain("{{", response);
        Assert.DoesNotContain(AccountFixture.Code, response);
        Assert.DoesNotContain(fields["state"], response);
        Assert.True(DesktopActivation.Accepts(["--open-url", link], preview));
        Assert.False(DesktopActivation.Accepts(["--open-url", link], !preview));
        Assert.False(DesktopActivation.Accepts(["--open-url", link, "--background"], preview));
        foreach (var suffix in new[] { "/", "?code=test", "#extra", ":81", "@other" })
            Assert.False(DesktopActivation.Accepts(["--open-url", link + suffix], preview));
        var account = await login.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.NotNull(form);
        Assert.Equal("authorization_code", form["grant_type"]);
        Assert.Equal(AccountFixture.Code, form["code"]);
        foreach (var field in new[] { "client_id", "redirect_uri", "resource" }) Assert.Equal(fields[field], form[field]);
        Assert.Equal(fields["code_challenge"], Convert.ToBase64String(SHA256.HashData(Encoding.ASCII.GetBytes(form["code_verifier"])))
            .TrimEnd('=').Replace('+', '-').Replace('/', '_'));
        Assert.NotEqual(fields["state"], form["code_verifier"]);
        Assert.Equal(123, account.Id);
        Assert.Equal(10m, account.BalanceUsd);
        Assert.Equal(["/oauth/token", "/api/user/self", "/api/status"], fixture.Requests.Select(request => request.Path));
        Assert.Equal("Bearer " + AccountFixture.PatA, fixture.Requests.ElementAt(1).Authorization);
        Assert.Null(fixture.Requests.Last().Authorization);
        Assert.Equal(AccountFixture.PatA, Assert.Single(fixture.Secrets.Values).Value);
        Assert.DoesNotContain(AccountFixture.PatA, await File.ReadAllTextAsync(Path.Combine(fixture.DirectoryPath, "account.json")));

        service.Dispose();
        using var restored = fixture.Open();
        Assert.Equal(account, restored.Restore());
        Assert.Equal(3, fixture.Requests.Count);
        restored.Disconnect();
        Assert.Null(restored.Restore());
        Assert.Empty(fixture.Secrets.Values);
        Assert.False(File.Exists(Path.Combine(fixture.DirectoryPath, "account.json")));
    }

    [Fact]
    public async Task CancellationTimeoutDenialAndTokenScopeMismatchDoNotSaveAnAccount()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        var canceled = service.ConnectAsync();
        await fixture.BrowserAsync();
        service.CancelConnect();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => canceled.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Empty(fixture.Requests);

        using var timed = fixture.Open(TimeSpan.FromMilliseconds(40));
        var timeout = timed.ConnectAsync();
        await fixture.BrowserAsync();
        Assert.Equal(AccountErrorCode.AuthorizationTimedOut, (await Assert.ThrowsAsync<AccountException>(() => timeout)).Code);
        Assert.Empty(fixture.Requests);

        var denied = service.ConnectAsync();
        var (_, auth) = await fixture.BrowserAsync();
        await AccountFixture.CallbackAsync(auth, $"state={auth["state"]}&iss={Uri.EscapeDataString(AccountFixture.Issuer)}&error=access_denied");
        Assert.Equal(AccountErrorCode.AuthorizationDenied, (await Assert.ThrowsAsync<AccountException>(() => denied)).Code);
        Assert.Empty(fixture.Requests);

        fixture.Scopes = "profile:read";
        var badScope = service.ConnectAsync();
        (_, auth) = await fixture.BrowserAsync();
        await AccountFixture.CallbackAsync(auth);
        Assert.Equal(AccountErrorCode.ExchangeUncertain, (await Assert.ThrowsAsync<AccountException>(() => badScope)).Code);
        Assert.Equal("/oauth/token", Assert.Single(fixture.Requests).Path);
        Assert.Null(service.Current);
        Assert.Empty(fixture.Secrets.Values);
    }

    [Theory]
    [InlineData("invalid_scope", AccountErrorCode.AuthorizationScopeRejected,
        "蜂桥的授权配置与 Windows 客户端所需权限不匹配，请联系蜂桥支持。")]
    [InlineData("access_denied", AccountErrorCode.AuthorizationDenied, "本次授权已拒绝。")]
    [InlineData("INVALID_SCOPE", AccountErrorCode.AuthorizationRejected, "蜂桥无法完成本次授权。")]
    public async Task BrowserOAuthMapsValidatedErrorCallbacksToFixedMessages(string oauthError, AccountErrorCode expectedCode,
        string expectedMessage)
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        var login = service.ConnectAsync();
        var (_, auth) = await fixture.BrowserAsync();
        var state = auth["state"];
        var issuer = Uri.EscapeDataString(AccountFixture.Issuer);
        const string detail = "synthetic-oauth-secret";
        var errorUri = Uri.EscapeDataString($"https://example.invalid/{detail}");
        var errorQuery = $"error={oauthError}&error_description={detail}&error_uri={errorUri}";
        Assert.StartsWith("HTTP/1.1 400", await AccountFixture.CallbackAsync(auth,
            $"state={AccountFixture.Code}&iss={issuer}&{errorQuery}"));
        Assert.StartsWith("HTTP/1.1 400", await AccountFixture.CallbackAsync(auth,
            $"state={state}&iss={Uri.EscapeDataString("https://example.invalid")}&{errorQuery}"));

        var response = await AccountFixture.CallbackAsync(auth, $"state={state}&iss={issuer}&{errorQuery}");
        Assert.StartsWith("HTTP/1.1 200", response);
        Assert.DoesNotContain(state, response);
        Assert.Contains(oauthError == "access_denied" ? "已取消授权" : "授权未完成", response);
        Assert.DoesNotContain("授权成功", response);
        Assert.DoesNotContain(oauthError, response);
        Assert.DoesNotContain(detail, response);
        var error = await Assert.ThrowsAsync<AccountException>(() => login.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Equal(expectedCode, error.Code);
        Assert.Equal(expectedMessage, error.Message);
        Assert.Empty(fixture.Requests);
        Assert.Null(service.Current);
        Assert.Empty(fixture.Secrets.Values);
        Assert.False(File.Exists(Path.Combine(fixture.DirectoryPath, "account.json")));
    }

    [Fact]
    public async Task KeysAreMaskedAndPagedAndOnlySelectedKeyCallsModelOrigin()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        fixture.Requests.Clear();
        var rejected = false;
        fixture.Respond = (request, _) =>
        {
            var uri = request.RequestUri!;
            object Row(long id, string name, string key, int status) => new
            {
                id, name, key, status, expired_time = -1, remain_quota = 0, unlimited_quota = true
            };
            HttpResponseMessage result = uri.AbsolutePath switch
            {
                "/api/token/" when uri.Query.Contains("p=1&") => AccountFixture.Data(new { page = 1, page_size = 100, total = 101,
                    items = Enumerable.Range(1, 100).Select(id => Row(id, id == 1 ? "key " + AccountFixture.Key : $"model {id}",
                        id == 1 ? AccountFixture.Key : "abcd**********1234", 1)).ToArray() }),
                "/api/token/" => AccountFixture.Data(new { page = 2, page_size = 100, total = 101,
                    items = new[] { Row(101, "disabled", "****", 2) } }),
                "/api/token/1/key" => AccountFixture.Data(new { key = AccountFixture.Key }),
                "/v1/models" when rejected => new HttpResponseMessage(HttpStatusCode.Forbidden),
                "/v1/models" => AccountFixture.Json(new { data = new object[]
                {
                    new { id = "claude", supported_endpoint_types = new[] { "anthropic" } },
                    new { id = "gpt", supported_endpoint_types = new[] { "openai-response" } },
                    new { id = "chat", supported_endpoint_types = new[] { "openai" } },
                    new { id = "image", supported_endpoint_types = new[] { "openai", "image-generation" } },
                    new { id = "possible" }
                } }),
                "/api/pricing" => AccountFixture.Data(new[] { new { model_name = "possible", supported_endpoint_types = new[] { "openai-response", "openai" } },
                    new { model_name = "unavailable-to-key", supported_endpoint_types = new[] { "openai-response" } } }),
                _ => throw new InvalidOperationException("Unexpected request")
            };
            if (uri.AbsolutePath == "/v1/models") Assert.Equal("sk-" + AccountFixture.Key, request.Headers.Authorization!.Parameter);
            else if (uri.AbsolutePath == "/api/pricing") Assert.Null(request.Headers.Authorization);
            else Assert.Equal(AccountFixture.PatA, request.Headers.Authorization!.Parameter);
            if (uri.AbsolutePath == "/api/token/1/key") Assert.Equal(HttpMethod.Post, request.Method);
            return Task.FromResult<HttpResponseMessage?>(result);
        };
        var keys = await service.GetKeysAsync();
        Assert.Equal(101, keys.Count);
        Assert.Equal("**********", keys[0].Masked);
        Assert.Equal("1", keys[0].Name);
        Assert.True(keys[0].Usable);
        Assert.False(keys[^1].Usable);
        Assert.All(fixture.Requests, request => Assert.Equal("/api/token/", request.Path));
        Assert.Equal(["gpt", "possible"], await service.GetModelsAsync(1, ModelProtocol.Responses));
        Assert.Equal(["claude"], await service.GetModelsAsync(1, ModelProtocol.Messages));
        Assert.Equal(["chat", "possible"], await service.GetModelsAsync(1, ModelProtocol.ChatCompletions));
        rejected = true;
        Assert.Equal(AccountErrorCode.ModelKeyRejected,
            (await Assert.ThrowsAsync<AccountException>(() => service.GetModelsAsync(1, ModelProtocol.Responses))).Code);
        Assert.Equal(AccountErrorCode.ModelKeyRejected, (await Assert.ThrowsAsync<AccountException>(() => service.RevealKeyAsync(1))).Code);
        Assert.Equal(AccountFixture.PatA, Assert.Single(fixture.Secrets.Values).Value);
        rejected = false;
        Assert.Equal("sk-" + AccountFixture.Key, await service.RevealKeyAsync(1));
        Assert.Equal(2, fixture.Secrets.Values.Count);
        Assert.Contains(AccountFixture.PatA, fixture.Secrets.Values.Values);
        Assert.Contains("sk-" + AccountFixture.Key, fixture.Secrets.Values.Values);
    }

    [Fact]
    public async Task LateProfileAndKeyResponsesAreDiscardedOnAccountSwitch()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        var refresh = new TaskCompletionSource<HttpResponseMessage?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var reveal = new TaskCompletionSource<HttpResponseMessage?>(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.Respond = (request, _) => (request.Headers.Authorization?.Parameter, request.RequestUri!.AbsolutePath) switch
        {
            (var pat, "/api/user/self") when pat == AccountFixture.PatA => refresh.Task,
            (var pat, "/api/token/1/key") when pat == AccountFixture.PatA => reveal.Task,
            _ => Task.FromResult<HttpResponseMessage?>(null)
        };
        var oldProfile = service.RefreshAsync();
        var oldKey = service.RevealKeyAsync(1);
        fixture.NextAccount = 456;
        Assert.Equal(456, (await fixture.LoginAsync(service)).Id);
        refresh.SetResult(AccountFixture.Profile("old-account"));
        reveal.SetResult(AccountFixture.Data(new { key = AccountFixture.Key }));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => oldProfile);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => oldKey);
        Assert.Equal(456, service.Current!.Id);
        Assert.Equal(AccountFixture.PatB, Assert.Single(fixture.Secrets.Values).Value);
    }

    [Fact]
    public async Task FailedSnapshotPublishRemovesStagedPat()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        var login = service.ConnectAsync();
        var (_, fields) = await fixture.BrowserAsync();
        Directory.CreateDirectory(Path.Combine(fixture.DirectoryPath, "account.json"));
        await AccountFixture.CallbackAsync(fields);
        Assert.Equal(AccountErrorCode.LocalStorage, (await Assert.ThrowsAsync<AccountException>(() => login)).Code);
        Assert.Empty(fixture.Secrets.Values);
        Assert.Null(service.Current);
        Assert.Empty(Directory.GetFiles(fixture.DirectoryPath));
    }

    [Fact]
    public async Task ProfileProxyErrorDoesNotDiscardPatButKnownRevocationDoes()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == "/api/user/self"
            ? new HttpResponseMessage(HttpStatusCode.Unauthorized) { Content = new StringContent("<html>fixture proxy</html>") }
            : null);
        Assert.Equal(AccountErrorCode.RequestRejected, (await Assert.ThrowsAsync<AccountException>(() => service.RefreshAsync())).Code);
        Assert.NotNull(service.Current);
        Assert.Single(fixture.Secrets.Values);
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == "/api/user/self"
            ? AccountFixture.Json(new { success = false, code = "AUTH_UNAUTHORIZED" }, HttpStatusCode.Unauthorized) : null);
        var old = Assert.Single(fixture.Secrets.Values);
        Assert.Equal(AccountErrorCode.InvalidPat, (await Assert.ThrowsAsync<AccountException>(() => service.RefreshAsync())).Code);
        Assert.Null(service.Current);
        Assert.Empty(fixture.Secrets.Values);
        // Even if an OS deletion failure left the old value, a rejected state is never restored.
        fixture.Secrets.Values[old.Key] = old.Value;
        using var restored = fixture.Open();
        Assert.Equal(AccountErrorCode.InvalidPat, Assert.Throws<AccountException>(() => restored.Restore()).Code);
        restored.Disconnect();
        Assert.Empty(fixture.Secrets.Values);
    }

    [Fact]
    public async Task RedirectAndForeignResponseUriAreRejectedAtTokenExchange()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        foreach (var redirects in new[] { true, false })
        {
            fixture.Respond = (request, _) =>
            {
                Assert.Equal("/oauth/token", request.RequestUri!.AbsolutePath);
                var response = redirects ? new HttpResponseMessage(HttpStatusCode.Found) : AccountFixture.Json(new
                {
                    access_token = AccountFixture.PatA, token_type = "Bearer", expires_in = 86400, scope = AccountFixture.Scope
                });
                if (redirects) response.Headers.Location = new Uri("https://example.invalid/oauth/token");
                else response.RequestMessage = new HttpRequestMessage(HttpMethod.Post, "https://example.invalid/oauth/token");
                return Task.FromResult<HttpResponseMessage?>(response);
            };
            var login = service.ConnectAsync();
            var (_, fields) = await fixture.BrowserAsync();
            await AccountFixture.CallbackAsync(fields);
            Assert.Equal(AccountErrorCode.ExchangeUncertain, (await Assert.ThrowsAsync<AccountException>(() => login)).Code);
            Assert.Empty(fixture.Secrets.Values);
        }
        Assert.Equal(2, fixture.Requests.Count);
    }

    [Fact]
    public async Task InFlightPageStopsBeforeReadingNextPageAfterSwitch()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        var first = new TaskCompletionSource<HttpResponseMessage?>(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.Respond = (request, _) => request.RequestUri!.AbsolutePath == "/api/token/" ? first.Task : Task.FromResult<HttpResponseMessage?>(null);
        var oldKeys = service.GetKeysAsync();
        fixture.NextAccount = 456;
        await fixture.LoginAsync(service);
        first.SetResult(AccountFixture.Data(new { page = 1, page_size = 100, total = 101, items = new[]
        {
            new { id = 1, name = "first", key = "****", status = 1, expired_time = -1, remain_quota = 1, unlimited_quota = false }
        } }));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => oldKeys.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Single(fixture.Requests, request => request.Path == "/api/token/");
    }

    [Fact]
    public async Task RefreshRejectsChangedAccountAndExpiryRestoresMetadataWithoutMakingRequests()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        var first = await fixture.LoginAsync(service);
        fixture.Clock.Now = first.ExpiresAt.AddSeconds(1);
        using var restored = fixture.Open();
        Assert.Equal(first, restored.Restore());
        var before = fixture.Requests.Count;
        Assert.Equal(AccountErrorCode.InvalidPat, (await Assert.ThrowsAsync<AccountException>(() => restored.RefreshAsync())).Code);
        Assert.Equal(before, fixture.Requests.Count);
        fixture.Clock.Now = first.ExpiresAt.AddDays(-1);
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == "/api/user/self"
            ? AccountFixture.Profile("foreign", 456) : null);
        Assert.Equal(AccountErrorCode.AccountMismatch, (await Assert.ThrowsAsync<AccountException>(() => service.RefreshAsync())).Code);
        Assert.Equal(AccountErrorCode.InvalidPat, (await Assert.ThrowsAsync<AccountException>(() => service.GetKeysAsync())).Code);
    }
}
