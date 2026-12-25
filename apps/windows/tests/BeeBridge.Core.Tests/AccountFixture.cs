using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using BeeBridge.Core;
using Xunit;

namespace BeeBridge.Core.Tests;

internal sealed class AccountFixture : IDisposable
{
    internal static readonly string PatA = "nap_" + new string('A', 43);
    internal static readonly string PatB = "nap_" + new string('B', 43);
    internal static readonly string Code = new('C', 43);
    internal static readonly string Key = string.Concat("fixture", "Model", new string('K', 12));
    internal const string Issuer = "https://beeaicloud.com";
    internal const string Resource = "https://api.beeaicloud.com";
    internal const string Scope = "profile:read usage:read api_key:read api_key:reveal";
    private readonly Channel<Uri> browser = Channel.CreateUnbounded<Uri>();
    private readonly List<DesktopAccountService> clients = [];
    internal readonly MemorySecrets Secrets = new();
    internal readonly TestClock Clock = new(new DateTimeOffset(2026, 12, 7, 7, 49, 14, TimeSpan.Zero));
    internal readonly string DirectoryPath = Directory.CreateTempSubdirectory("beebridge-account-tests-").FullName;
    internal readonly ConcurrentQueue<Request> Requests = new();
    internal Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage?>>? Respond;
    internal long NextAccount = 123;
    internal string Username = "fixture-user";
    internal string Scopes = Scope;

    internal DesktopAccountService Open(TimeSpan? callbackTimeout = null, Func<Uri, bool>? openBrowser = null, bool preview = false)
    {
        var service = new DesktopAccountService(Secrets, DirectoryPath, new FixtureHandler(this),
            openBrowser ?? (url => browser.Writer.TryWrite(url)), Clock, callbackTimeout, preview);
        clients.Add(service);
        return service;
    }

    internal async Task<AccountSnapshot> LoginAsync(DesktopAccountService service)
    {
        var login = service.ConnectAsync();
        var (_, fields) = await BrowserAsync();
        Assert.StartsWith("HTTP/1.1 200", await CallbackAsync(fields));
        return await login.WaitAsync(TimeSpan.FromSeconds(5));
    }

    internal async Task<(Uri Uri, Dictionary<string, string> Fields)> BrowserAsync()
    {
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var url = await browser.Reader.ReadAsync(deadline.Token);
        return (url, Fields(url.Query.TrimStart('?')));
    }

    internal static async Task<string> CallbackAsync(Dictionary<string, string> fields, string? query = null, string? host = null,
        string? path = null)
    {
        var uri = new Uri(fields["redirect_uri"]);
        query ??= $"state={fields["state"]}&iss={Uri.EscapeDataString(Issuer)}&code={Code}";
        using var peer = new TcpClient(AddressFamily.InterNetwork);
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        await peer.ConnectAsync(IPAddress.Loopback, uri.Port, deadline.Token);
        using var stream = peer.GetStream();
        var packet = Encoding.ASCII.GetBytes($"GET {path ?? uri.AbsolutePath}?{query} HTTP/1.1\r\nHost: {host ?? uri.Authority}\r\n\r\n");
        await stream.WriteAsync(packet, deadline.Token);
        using var reader = new StreamReader(stream);
        return await reader.ReadToEndAsync(deadline.Token);
    }

    internal static Dictionary<string, string> Fields(string encoded) => encoded.Split('&', StringSplitOptions.RemoveEmptyEntries)
        .Select(field => field.Split('=', 2)).ToDictionary(parts => parts[0], parts => WebUtility.UrlDecode(parts[1]), StringComparer.Ordinal);

    internal static HttpResponseMessage Json(object value, HttpStatusCode status = HttpStatusCode.OK) =>
        new(status) { Content = new StringContent(JsonSerializer.Serialize(value), Encoding.UTF8, "application/json") };

    internal static HttpResponseMessage Data(object? value) => Json(new { success = true, data = value });

    internal static HttpResponseMessage Profile(string username, long id = 123) => Data(new
    {
        id, username, display_name = "联调账户 " + id, quota = 5_000_000
    });

    public void Dispose()
    {
        foreach (var client in clients) client.Dispose();
        Directory.Delete(DirectoryPath, recursive: true);
    }

    internal sealed record Request(string Path, Uri Uri, string? Authorization);

    internal sealed class MemorySecrets : ISecretStore
    {
        internal ConcurrentDictionary<string, string> Values { get; } = new(StringComparer.Ordinal);
        public string? Read(string name) => Values.GetValueOrDefault(name);
        public void Write(string name, string value) => Values[name] = value;
        public void Delete(string name) => Values.TryRemove(name, out _);

        internal bool FailModelCleanup { get; set; }
        public void DeletePrefix(string prefix)
        {
            if (prefix.Split('/') is not ["account", "model", var account, var grant, ""] ||
                !long.TryParse(account, out var id) || id <= 0 || !Guid.TryParseExact(grant, "D", out var auth) || auth == Guid.Empty ||
                prefix != FormattableString.Invariant($"account/model/{id}/{auth:D}/")) throw new ArgumentException(nameof(prefix));
            if (FailModelCleanup) throw new IOException("Injected fixture failure");
            foreach (var name in Values.Keys.Where(key => key.StartsWith(prefix, StringComparison.Ordinal))) Delete(name);
        }
    }

    internal sealed class TestClock(DateTimeOffset first) : TimeProvider
    {
        internal DateTimeOffset Now = first;
        public override DateTimeOffset GetUtcNow() => Now;
    }

    private sealed class FixtureHandler(AccountFixture fixture) : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var uri = request.RequestUri!;
            var path = uri.AbsolutePath;
            var auth = request.Headers.Authorization;
            Assert.False(request.Headers.Contains("Cookie"));
            Assert.False(request.Headers.Contains("New-Api-User"));
            Assert.Equal(path is "/oauth/token" or "/.well-known/oauth-authorization-server" ? Issuer : Resource, uri.GetLeftPart(UriPartial.Authority));
            fixture.Requests.Enqueue(new Request(path, uri, auth?.ToString()));
            if (fixture.Respond is { } handle && await handle(request, cancellationToken) is HttpResponseMessage custom) return custom;
            return path switch
            {
                "/.well-known/oauth-authorization-server" => Json(new { issuer = Issuer, authorization_endpoint = Issuer + "/oauth/authorize",
                    desktop_workspace_clients_supported = new[] { "beebridge-windows" } }),
                "/oauth/token" => Json(new { access_token = fixture.NextAccount == 123 ? PatA : PatB, token_type = "Bearer",
                    expires_in = 86400, scope = fixture.Scopes }),
                "/api/user/self" => Profile(fixture.Username, auth?.Parameter == PatA ? 123 : 456),
                "/api/status" => Data(new { quota_per_unit = "500000.0", enable_data_export = true,
                    log_export_enabled = true, log_max_range_days = 30 }),
                _ => throw new InvalidOperationException("Unexpected synthetic HTTP request to " + path)
            };
        }
    }
}
