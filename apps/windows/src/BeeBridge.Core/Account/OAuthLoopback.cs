using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

namespace BeeBridge.Core;

internal sealed class OAuthLoopback : IDisposable
{
    private const string Path = "/beebridge/callback";
    private const int HeaderLimit = 8192;
    private const int ClientLimit = 16;
    private static readonly UTF8Encoding Utf8 = new(false, true);
    private readonly TcpListener listener = new(IPAddress.Loopback, 0);
    private readonly string state;
    private readonly bool preview;
    private readonly string host;
    private int consumed;
    internal Uri Redirect { get; }

    internal OAuthLoopback(string state, bool preview)
    {
        this.state = state;
        this.preview = preview;
        try
        {
            listener.ExclusiveAddressUse = true;
            listener.Start(ClientLimit);
        }
        catch (SocketException)
        {
            listener.Stop();
            throw new AccountException(AccountErrorCode.CallbackUnavailable);
        }
        host = $"127.0.0.1:{((IPEndPoint)listener.LocalEndpoint).Port}";
        Redirect = new Uri($"http://{host}{Path}");
    }

    internal async Task<OAuthCallback> ReceiveAsync(CancellationToken ct)
    {
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var peers = new List<Task<OAuthCallback?>>();
        Task<TcpClient>? accepting = null;
        try
        {
            while (true)
            {
                if (accepting is null && peers.Count < ClientLimit)
                    accepting = listener.AcceptTcpClientAsync(stop.Token).AsTask();
                var ready = await Task.WhenAny(peers.Cast<Task>().Concat(accepting is null ? [] : [accepting])).ConfigureAwait(false);
                ct.ThrowIfCancellationRequested();
                if (ReferenceEquals(ready, accepting))
                {
                    var peer = await accepting!.ConfigureAwait(false);
                    accepting = null;
                    peers.Add(ReadPeerAsync(peer, stop.Token));
                    continue;
                }
                var read = (Task<OAuthCallback?>)ready;
                peers.Remove(read);
                if (await read.ConfigureAwait(false) is OAuthCallback answer) return answer;
            }
        }
        catch (SocketException)
        {
            ct.ThrowIfCancellationRequested();
            throw new AccountException(AccountErrorCode.CallbackUnavailable);
        }
        finally
        {
            listener.Stop();
            await stop.CancelAsync().ConfigureAwait(false);
            if (accepting is not null)
            {
                try { (await accepting.ConfigureAwait(false)).Dispose(); }
                catch (Exception e) when (e is OperationCanceledException or SocketException or ObjectDisposedException) { }
            }
            await Task.WhenAll(peers).ConfigureAwait(false);
        }
    }

    private async Task<OAuthCallback?> ReadPeerAsync(TcpClient peer, CancellationToken ct)
    {
        using (peer)
        using (var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct))
        {
            deadline.CancelAfter(TimeSpan.FromSeconds(2));
            OAuthCallback? answer = null;
            try
            {
                var stream = peer.GetStream();
                var buffer = new byte[HeaderLimit];
                var size = 0;
                while (size < buffer.Length)
                {
                    var added = await stream.ReadAsync(buffer.AsMemory(size), deadline.Token).ConfigureAwait(false);
                    if (added == 0) return null;
                    size += added;
                    var end = buffer.AsSpan(0, size).IndexOf("\r\n\r\n"u8);
                    if (end < 0) continue;
                    answer = Parse(Utf8.GetString(buffer, 0, end));
                    if (answer is not null && Interlocked.CompareExchange(ref consumed, 1, 0) != 0) answer = null;
                    break;
                }
                var accepted = answer is not null;
                var nonce = Convert.ToBase64String(RandomNumberGenerator.GetBytes(16));
                var body = Utf8.GetBytes(OAuthPage.Render(answer, preview, nonce));
                var status = accepted ? "200 OK" : "400 Bad Request";
                var headers = Encoding.ASCII.GetBytes($"HTTP/1.1 {status}\r\nContent-Type: text/html; charset=utf-8\r\n" +
                    $"Content-Length: {body.Length}\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'; " +
                    $"img-src data:; style-src 'nonce-{nonce}'; script-src 'nonce-{nonce}'\r\n" +
                    "Referrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n");
                await stream.WriteAsync(headers, deadline.Token).ConfigureAwait(false);
                await stream.WriteAsync(body, deadline.Token).ConfigureAwait(false);
            }
            catch (Exception e) when (e is IOException or OperationCanceledException or DecoderFallbackException or SocketException) { }
            return answer;
        }
    }

    private OAuthCallback? Parse(string header)
    {
        var lines = header.Split("\r\n", StringSplitOptions.None);
        var request = lines[0].Split(' ');
        if (request is not ["GET", var target, "HTTP/1.1"] || !target.StartsWith(Path + "?", StringComparison.Ordinal) ||
            target.Contains('#') || target.Any(c => c is < (char)33 or > (char)126)) return null;
        var hosts = lines.Skip(1).Where(line => line.StartsWith("Host:", StringComparison.OrdinalIgnoreCase))
            .Select(line => line[5..].Trim(' ', '\t'));
        if (!hosts.SequenceEqual([host], StringComparer.Ordinal)) return null;
        var fields = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var field in target[(Path.Length + 1)..].Split('&'))
        {
            var separator = field.IndexOf('=');
            if (separator < 1) return null;
            var key = Uri.UnescapeDataString(field[..separator]);
            if (!fields.TryAdd(key, Uri.UnescapeDataString(field[(separator + 1)..]))) return null;
        }
        if (!fields.TryGetValue("state", out var given) || !AccountCredentialFormat.IsOAuthValue(given) ||
            !CryptographicOperations.FixedTimeEquals(Encoding.ASCII.GetBytes(given), Encoding.ASCII.GetBytes(state)) ||
            fields.GetValueOrDefault("iss") != DesktopHttp.Issuer) return null;
        var code = fields.GetValueOrDefault("code");
        var error = fields.GetValueOrDefault("error");
        if (error is null && AccountCredentialFormat.IsOAuthValue(code)) return new OAuthCallback(code, null);
        if (code is null && error is { Length: > 0 } && error.All(c => c is >= (char)33 and <= (char)126))
            return new OAuthCallback(null, error);
        return null;
    }

    public void Dispose() => listener.Stop();
}

internal sealed class OAuthCallback(string? code, string? error)
{
    internal string? Code { get; } = code;
    internal string? Error { get; } = error;
}
