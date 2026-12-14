using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BeeBridge.Core;

internal sealed class DesktopHttp : IDisposable
{
    internal const string Issuer = "https://beeaicloud.com";
    internal const string Resource = "https://api.beeaicloud.com";
    internal const int AccountLimit = 2 * 1024 * 1024;
    internal static readonly JsonSerializerOptions WireJson = new() { PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower };

    private readonly HttpClient client;
    private readonly bool requireResponseUri;

    internal DesktopHttp(HttpMessageHandler? handler)
    {
        requireResponseUri = handler is null;
        client = new HttpClient(handler ?? new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false,
            ConnectTimeout = TimeSpan.FromSeconds(12)
        }, disposeHandler: handler is null) { Timeout = Timeout.InfiniteTimeSpan };
    }

    internal async Task<Reply> SendAsync(string origin, string path, CancellationToken ct, string? bearer = null,
        int limit = AccountLimit, HttpMethod? method = null, HttpContent? content = null, bool ndjson = false)
    {
        using var request = new HttpRequestMessage(method ?? HttpMethod.Get, origin + path) { Content = content };
        request.Headers.CacheControl = new CacheControlHeaderValue { NoStore = true };
        request.Headers.Accept.ParseAdd(ndjson ? "application/x-ndjson, application/json" : "application/json");
        request.Headers.AcceptEncoding.ParseAdd("identity");
        if (bearer is not null) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", bearer);
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromSeconds(25));
        try
        {
            using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, deadline.Token).ConfigureAwait(false);
            deadline.Token.ThrowIfCancellationRequested();
            var status = (int)response.StatusCode;
            var responseUri = response.RequestMessage?.RequestUri;
            if (status is >= 300 and < 400 || ((requireResponseUri || responseUri is not null) && responseUri != request.RequestUri))
                throw new AccountException(AccountErrorCode.InvalidResponse);
            var media = response.Content.Headers.ContentType?.MediaType;
            var advertisesExact = response.Headers.TryGetValues("X-BeeBridge-Supports-Exact-Window", out var values) &&
                values.SequenceEqual(["true"]);
            // Read small error envelopes, preserving HTTP authentication and scope status even for oversized errors.
            var boundary = response.IsSuccessStatusCode ? limit : Math.Min(limit, 16_384);
            var contentLength = response.Content.Headers.ContentLength;
            if (contentLength > boundary) return Oversized();
            using var stream = await response.Content.ReadAsStreamAsync(deadline.Token).ConfigureAwait(false);
            using var body = new MemoryStream();
            var buffer = new byte[Math.Min(16_384, boundary + 1)];
            while (true)
            {
                var count = await stream.ReadAsync(buffer.AsMemory(0, Math.Min(buffer.Length, boundary - (int)body.Length + 1)),
                    deadline.Token).ConfigureAwait(false);
                deadline.Token.ThrowIfCancellationRequested();
                if (count == 0) return new Reply(status, media, body.ToArray(), advertisesExact, false, response.Headers.Date);
                if (body.Length + count > boundary) return Oversized();
                body.Write(buffer, 0, count);
            }

            Reply Oversized() => new(status, media, [], advertisesExact, true);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            throw new AccountException(AccountErrorCode.Unavailable);
        }
        catch (Exception error) when (error is HttpRequestException or IOException)
        {
            ct.ThrowIfCancellationRequested();
            throw new AccountException(AccountErrorCode.Unavailable);
        }
    }

    internal sealed record Reply(int Status, string? Media, byte[] Body, bool AdvertisesExact, bool Oversized, DateTimeOffset? ServerDate = null)
    {
        internal bool IsJson => string.Equals(Media, "application/json", StringComparison.OrdinalIgnoreCase);
    }

    internal static T Wire<T>(byte[] data) => JsonSerializer.Deserialize<T>(data, WireJson) ?? throw new JsonException();

    internal sealed record Envelope<T>([property: JsonRequired] bool Success, T? Data, string? Code);

    public void Dispose() => client.Dispose();
}
