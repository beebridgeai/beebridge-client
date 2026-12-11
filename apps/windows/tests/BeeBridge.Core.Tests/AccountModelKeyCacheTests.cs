using System.Net;
using BeeBridge.Core;
using Xunit;

namespace BeeBridge.Core.Tests;

public sealed class AccountModelKeyCacheTests
{
    private const string Route = "route/12345678-1234-4321-8123-123456789abc";

    [Fact]
    public async Task SelectionChecksBothPermissionsAndConsumesOnlyItsVerifiedKeyOnce()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        fixture.Respond = (request, _) => Task.FromResult(Reply(request));
        var target = ModelPrefix(fixture) + "17";
        fixture.Requests.Clear();
        var selected = await service.SelectModelKeyAsync(17, ModelProtocol.Responses);
        Assert.Equal(new[] { "fixture" }, selected.Models);
        Assert.Equal(Key(17), fixture.Secrets.Read(target));
        Assert.DoesNotContain(Key(17), await File.ReadAllTextAsync(Path.Combine(fixture.DirectoryPath, "account.json")));
        Assert.Equal(Key(17), selected.TakeKey());
        Assert.Equal(AccountErrorCode.InvalidKeySelection, Assert.Throws<AccountException>(() => selected.TakeKey()).Code);
        Assert.Equal(["/api/token/17/key", "/v1/models"], fixture.Requests.Select(row => row.Path));
        var next = await service.SelectModelKeyAsync(17, ModelProtocol.Responses);
        fixture.Secrets.Write(target, Key(99));
        Assert.Equal(AccountErrorCode.InvalidKeySelection, Assert.Throws<AccountException>(() => next.TakeKey()).Code);
    }

    [Fact]
    public async Task CancelingASelectionOrReachingPatExpiryPreventsLocalConsumption()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        var account = await fixture.LoginAsync(service);
        fixture.Respond = (request, _) => Task.FromResult(Reply(request));
        using var canceled = new CancellationTokenSource();
        var first = await service.SelectModelKeyAsync(17, ModelProtocol.Messages, canceled.Token);
        canceled.Cancel();
        Assert.ThrowsAny<OperationCanceledException>(() => first.TakeKey());

        var next = await service.SelectModelKeyAsync(17, ModelProtocol.Messages);
        var target = ModelPrefix(fixture) + "17";
        fixture.Clock.Now = account.ExpiresAt;
        Assert.Equal(AccountErrorCode.InvalidPat, Assert.Throws<AccountException>(() => next.TakeKey()).Code);
        Assert.Null(fixture.Secrets.Read(target));
    }

    [Fact]
    public async Task KeyListScopeDenialInvalidatesOutstandingSelection()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        fixture.Respond = (request, _) => Task.FromResult(Reply(request));
        var selected = await service.SelectModelKeyAsync(17, ModelProtocol.Messages);
        fixture.Respond = (request, _) => Task.FromResult(request.RequestUri!.AbsolutePath == "/api/token/"
            ? AccountFixture.Json(new { success = false, code = "ACCESS_TOKEN_SCOPE_DENIED" }, HttpStatusCode.Forbidden) : null);
        Assert.Equal(AccountErrorCode.ScopeDenied, (await Assert.ThrowsAsync<AccountException>(() => service.GetKeysAsync())).Code);
        Assert.ThrowsAny<OperationCanceledException>(() => selected.TakeKey());
        Assert.Single(fixture.Secrets.Values);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task RestartThenSwitchRemovesOnlyPreviousGrantAndDisconnectRemovesOnlyNewGrant(bool sameAccount)
    {
        using var fixture = new AccountFixture();
        using var first = fixture.Open();
        await fixture.LoginAsync(first);
        fixture.Respond = (request, _) => Task.FromResult(Reply(request));
        var old = ModelPrefix(fixture);
        fixture.Secrets.Write(Route, "fixture-route");
        const string foreign = "account/model/321/22345678-1234-4321-8123-123456789abc/17";
        fixture.Secrets.Write(foreign, "fixture-unrelated");
        await first.GetModelsAsync(17, ModelProtocol.Messages);
        await first.RevealKeyAsync(18);
        Assert.Equal(Key(17), fixture.Secrets.Read(old + "17"));
        Assert.Equal(Key(18), fixture.Secrets.Read(old + "18"));
        first.Dispose();

        using var service = fixture.Open();
        service.Restore();
        fixture.NextAccount = sameAccount ? 123 : 456;
        await fixture.LoginAsync(service);
        var fresh = ModelPrefix(fixture);
        Assert.NotEqual(old, fresh);
        Assert.DoesNotContain(fixture.Secrets.Values.Keys, name => name.StartsWith(old, StringComparison.Ordinal));
        await service.RevealKeyAsync(17);
        Assert.Equal(Key(17), fixture.Secrets.Read(fresh + "17"));
        service.Disconnect();
        Assert.Equal(new[] { foreign, Route }, fixture.Secrets.Values.Keys.Order(StringComparer.Ordinal));
    }

    [Theory]
    [InlineData("scope")]
    [InlineData("model")]
    [InlineData("revoked")]
    public async Task DenialFencesLateSuccessAndPreventsUsingPreviouslySelectedSecret(string denial)
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        fixture.Respond = (request, _) => Task.FromResult(Reply(request));
        await service.RevealKeyAsync(18);
        var selected = await service.SelectModelKeyAsync(17, ModelProtocol.Responses);
        var prefix = ModelPrefix(fixture);
        var pending = new TaskCompletionSource<HttpResponseMessage?>(TaskCreationOptions.RunContinuationsAsynchronously);
        // Hold an authorized response across a newer denial.
        fixture.Respond = (request, _) => request.RequestUri!.AbsolutePath == "/v1/models" ? pending.Task : Task.FromResult(Reply(request));
        var oldRead = service.GetModelsAsync(17, ModelProtocol.Responses);
        fixture.Respond = (request, _) => Task.FromResult((request.RequestUri!.AbsolutePath, denial) switch
        {
            ("/api/token/17/key", "scope") => AccountFixture.Json(new { success = false, code = "ACCESS_TOKEN_SCOPE_DENIED" }, HttpStatusCode.Forbidden),
            ("/api/token/17/key", "revoked") => AccountFixture.Json(new { success = false, code = "AUTH_UNAUTHORIZED" }, HttpStatusCode.Unauthorized),
            ("/v1/models", "model") => new HttpResponseMessage(HttpStatusCode.Forbidden),
            _ => Reply(request)
        });
        var failure = await Assert.ThrowsAsync<AccountException>(() => service.GetModelsAsync(17, ModelProtocol.Responses));
        Assert.Equal(denial switch { "scope" => AccountErrorCode.ScopeDenied, "model" => AccountErrorCode.ModelKeyRejected,
            _ => AccountErrorCode.InvalidPat }, failure.Code);
        pending.SetResult(Catalog());
        var late = await Record.ExceptionAsync(() => oldRead);
        Assert.True(late is OperationCanceledException or AccountException);
        Assert.Null(fixture.Secrets.Read(prefix + "17"));
        Assert.Equal(denial == "model" ? Key(18) : null, fixture.Secrets.Read(prefix + "18"));
        Assert.NotNull(Record.Exception(() => selected.TakeKey()));
    }

    [Fact]
    public async Task DisconnectAndFailedSwitchKeepOldPrefixReachableForCleanupRetry()
    {
        using var fixture = new AccountFixture();
        using var service = fixture.Open();
        await fixture.LoginAsync(service);
        fixture.Respond = (request, _) => Task.FromResult(Reply(request));
        await service.RevealKeyAsync(17);
        var old = ModelPrefix(fixture);
        fixture.NextAccount = 456;
        fixture.Secrets.FailModelCleanup = true;
        var failure = await Assert.ThrowsAsync<AccountException>(() => fixture.LoginAsync(service));
        Assert.Equal(AccountErrorCode.LocalStorage, failure.Code);
        Assert.Equal(123, service.Current!.Id);
        Assert.Equal(Key(17), fixture.Secrets.Read(old + "17"));
        Assert.Equal(AccountErrorCode.LocalStorage, Assert.Throws<AccountException>(service.Disconnect).Code);
        fixture.Secrets.FailModelCleanup = false;
        service.Disconnect();
        Assert.Empty(fixture.Secrets.Values);
    }

    private static string ModelPrefix(AccountFixture fixture)
    {
        var pat = Assert.Single(fixture.Secrets.Values.Keys, name => name.StartsWith("account/pat/", StringComparison.Ordinal));
        return "account/model/" + pat["account/pat/".Length..] + "/";
    }

    private static string Key(long id) => "sk-" + AccountFixture.Key + id;

    private static HttpResponseMessage Catalog() => AccountFixture.Json(new
    {
        data = new[] { new { id = "fixture", supported_endpoint_types = new[] { "openai-response", "anthropic" } } }
    });

    private static HttpResponseMessage? Reply(HttpRequestMessage request) => request.RequestUri!.AbsolutePath switch
    {
        "/api/token/17/key" => AccountFixture.Data(new { key = Key(17) }),
        "/api/token/18/key" => AccountFixture.Data(new { key = Key(18) }),
        "/v1/models" => Catalog(),
        _ => null
    };
}
