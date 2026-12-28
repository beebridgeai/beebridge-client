using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace BeeBridge.Core;

public static class UpdateSignature
{
    // P-256 SPKI pinned independently of the distribution channel.
    public const string PublisherKey =
        "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE65lKFRDpByKVQpr6phY6vxvCKGZqZfgpIxsnVsMCTnQMmK0i7a/SjLJG5Hnugnxd1BkL4B8J4j0Y6UHfscl5mQ==";

    public static byte[] ExpectedHash(byte[] manifest, byte[] signature, string publicKey,
        string channel, Version version, string architecture)
    {
        if (signature.Length != 64 || manifest.Length > 1024 || publicKey.Length == 0 ||
            architecture is not ("x64" or "arm64") || channel is not ("preview" or "release"))
            throw new InvalidDataException();
        using var verifier = ECDsa.Create();
        var spki = Convert.FromBase64String(publicKey);
        verifier.ImportSubjectPublicKeyInfo(spki, out int consumed);
        if (consumed != spki.Length || verifier.KeySize != 256 ||
            !verifier.VerifyData(manifest, signature, HashAlgorithmName.SHA256,
                DSASignatureFormat.IeeeP1363FixedFieldConcatenation)) throw new InvalidDataException();

        // stage_preview.py writes exactly two LF-terminated records, in this order.
        string[] lines = Encoding.ASCII.GetString(manifest).Split('\n');
        if (lines.Length != 3 || lines[2] != "") throw new InvalidDataException();
        string[] architectures = ["x64", "arm64"];
        for (int i = 0; i < architectures.Length; i++)
        {
            var name = ClientRelease.FileName(channel, version, architectures[i]);
            if (!Regex.IsMatch(lines[i], @"\A[0-9a-f]{64}  " + Regex.Escape(name) + @"\z"))
                throw new InvalidDataException();
        }
        return Convert.FromHexString(lines[architecture == "x64" ? 0 : 1][..64]);
    }
}

public sealed class ClientUpdateService : IDisposable
{
    private const string Feed = "https://api.github.com/repos/beebridgeai/beebridge-client/releases?per_page=100";
    private readonly HttpClient http;
    private readonly string channel;
    private readonly string architecture;
    private readonly string key;
    private EntityTagHeaderValue? etag;
    private ClientRelease? cached;
    public DateTimeOffset? RetryAfter { get; private set; }

    public ClientUpdateService(string channel, string architecture) : this(channel, architecture,
        new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false }, UpdateSignature.PublisherKey) { }

    public ClientUpdateService(string channel, string architecture, HttpMessageHandler handler, string publicKey)
    {
        this.channel = channel;
        this.architecture = architecture;
        key = publicKey;
        http = new HttpClient(handler) { Timeout = Timeout.InfiniteTimeSpan };
        http.DefaultRequestHeaders.UserAgent.ParseAdd("BeeBridge-Desktop");
    }

    public void Dispose() => http.Dispose();

    public async Task<ClientRelease?> FetchAsync(CancellationToken token)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(5));
        using var request = new HttpRequestMessage(HttpMethod.Get, Feed);
        request.Headers.Accept.ParseAdd("application/vnd.github+json");
        if (etag != null) request.Headers.IfNoneMatch.Add(etag);
        using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token)
            .ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotModified && etag != null) return cached;
        if (response.StatusCode is HttpStatusCode.Forbidden or HttpStatusCode.TooManyRequests)
        {
            var now = DateTimeOffset.UtcNow;
            var until = now.AddMinutes(30);
            var retry = response.Headers.RetryAfter;
            if (retry?.Date is { } date && date > until) until = date;
            if (retry?.Delta is { } delta && now + delta > until) until = now + delta;
            if (response.Headers.TryGetValues("X-RateLimit-Reset", out var values) &&
                long.TryParse(values.FirstOrDefault(), out long reset) && reset > until.ToUnixTimeSeconds() && reset <= 253402300799)
                until = DateTimeOffset.FromUnixTimeSeconds(reset);
            RetryAfter = until;
        }
        if (response.StatusCode != HttpStatusCode.OK) throw new HttpRequestException();
        using var data = new MemoryStream();
        await CopyAsync(response, data, 4 << 20, null, timeout.Token).ConfigureAwait(false);
        cached = ClientRelease.Latest(data.ToArray(), channel, architecture);
        etag = response.Headers.ETag;
        RetryAfter = null;
        return cached;
    }

    public async Task DownloadAsync(ClientRelease release, string directory, IProgress<int>? progress,
        CancellationToken token)
    {
        if (release != cached || !release.SignedManifest || key.Length == 0) throw new InvalidDataException();
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromMinutes(20));
        async Task<byte[]> Metadata(string file, int limit)
        {
            using var data = new MemoryStream();
            await AssetAsync(release.Download(file), data, limit, null, timeout.Token).ConfigureAwait(false);
            return data.ToArray();
        }

        byte[] manifest = await Metadata("SHA256SUMS", 1024).ConfigureAwait(false);
        byte[] signature = await Metadata("SHA256SUMS.sig", 64).ConfigureAwait(false);
        byte[] expected = UpdateSignature.ExpectedHash(manifest, signature, key, channel, release.Version, architecture);
        if (release.Digest != null && !Convert.FromHexString(release.Digest).SequenceEqual(expected))
            throw new InvalidDataException();
        Directory.CreateDirectory(directory);
        await using var file = new FileStream(Path.Combine(directory, release.Installer), FileMode.CreateNew,
            FileAccess.ReadWrite, FileShare.None, 81920, true);
        await AssetAsync(release.Download(release.Installer), file, release.Size, progress, timeout.Token).ConfigureAwait(false);
        if (file.Length != release.Size) throw new InvalidDataException();
        file.Position = 0;
        var actual = await SHA256.HashDataAsync(file, timeout.Token).ConfigureAwait(false);
        if (!actual.SequenceEqual(expected)) throw new InvalidDataException();
        foreach (var (name, bytes) in new[] { ("SHA256SUMS", manifest), ("SHA256SUMS.sig", signature) })
        {
            await using var output = new FileStream(Path.Combine(directory, name), FileMode.CreateNew);
            await output.WriteAsync(bytes, timeout.Token).ConfigureAwait(false);
        }
    }

    private async Task AssetAsync(Uri url, Stream output, long limit, IProgress<int>? progress, CancellationToken token)
    {
        using var first = await http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
        if (first.StatusCode == HttpStatusCode.OK)
        {
            await CopyAsync(first, output, limit, progress, token).ConfigureAwait(false);
            return;
        }
        if (first.StatusCode is not (HttpStatusCode.Found or HttpStatusCode.TemporaryRedirect) ||
            first.Headers.Location is not { IsAbsoluteUri: true } target || target.Scheme != "https" ||
            target.Host != "release-assets.githubusercontent.com" || !target.IsDefaultPort ||
            target.Fragment != "" || target.UserInfo != "" ||
            !target.AbsolutePath.StartsWith("/github-production-release-asset/", StringComparison.Ordinal))
            throw new InvalidDataException();
        using var final = await http.GetAsync(target, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
        if (final.StatusCode != HttpStatusCode.OK) throw new HttpRequestException();
        await CopyAsync(final, output, limit, progress, token).ConfigureAwait(false);
    }

    private static async Task CopyAsync(HttpResponseMessage response, Stream output, long limit,
        IProgress<int>? progress, CancellationToken token)
    {
        if (response.Content.Headers.ContentLength > limit) throw new InvalidDataException();
        await using var input = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
        byte[] buffer = new byte[81920];
        int previous = -1;
        int count;
        while ((count = await input.ReadAsync(buffer, token).ConfigureAwait(false)) > 0)
        {
            if (output.Position + count > limit) throw new InvalidDataException();
            await output.WriteAsync(buffer.AsMemory(0, count), token).ConfigureAwait(false);
            int value = (int)(output.Position * 100 / limit);
            if (previous != value) progress?.Report(previous = value);
        }
    }
}
