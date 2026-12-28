using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using BeeBridge.Core;
using Xunit;

namespace BeeBridge.Core.Tests;

public sealed class ClientUpdateTests
{
    private const string VersionText = "0.1.14.100";
    private static readonly Version Target = new(VersionText);
    private static readonly byte[] Setup = "synthetic installer"u8.ToArray();
    private static string Hash(byte[] data) => Convert.ToHexStringLower(SHA256.HashData(data));
    private static byte[] Manifest() => Encoding.ASCII.GetBytes(
        $"{Hash(Setup)}  BeeBridge-preview-{VersionText}-x64-Setup.exe\n" +
        $"{Hash([1])}  BeeBridge-preview-{VersionText}-arm64-Setup.exe\n");

    private static object Item(string version = VersionText, string arch = "x64", bool signed = true,
        bool draft = false, bool preview = true, string? tag = null)
    {
        string channel = preview ? "preview" : "release";
        var assets = new List<object>
        {
            new { name = $"BeeBridge-{channel}-{version}-{arch}-Setup.exe", state = "uploaded", size = Setup.Length,
                digest = "sha256:" + Hash(Setup), browser_download_url = "https://example.invalid/" },
            new { name = "SHA256SUMS", state = "uploaded", size = Manifest().Length }
        };
        if (signed) assets.Add(new { name = "SHA256SUMS.sig", state = "uploaded", size = 64 });
        return new { tag_name = tag ?? $"windows-v{version}" + (preview ? "-preview.1" : ""),
            draft, prerelease = preview, body = "更新", assets };
    }

    [Fact]
    public void NumericOrderAndPublishedChannelAndArchitectureAreRequired()
    {
        var json = JsonSerializer.SerializeToUtf8Bytes(new[] { Item("2.0.0", preview: false), Item("0.1.14.99"),
            Item("0.1.15", "arm64"), Item("0.1.16", draft: true), Item("1.0.0", tag: "macos-v1.0.0-build123"),
            Item("2.0.1", tag: "windows-v2.0.1-preview.1/evil"), Item(signed: false) });
        var candidate = ClientRelease.Latest(json, "preview", "x64")!;
        Assert.Equal(Target, candidate.Version);
        Assert.False(candidate.SignedManifest);
        Assert.Equal("github.com", candidate.Page.Host);
        Assert.Equal(new Version(0, 1, 15, 0), ClientRelease.Normalize(ClientRelease.Latest(json, "preview", "arm64")!.Version));
        Assert.Equal(new Version(2, 0, 0), ClientRelease.Latest(json, "release", "x64")!.Version);
        Assert.Null(ClientRelease.Latest(json, "preview", "x86"));
    }

    [Fact]
    public void TimersThrottleAcrossRestartsAndMuteOnlyOneVersion()
    {
        var now = DateTimeOffset.UtcNow;
        var schedule = new UpdateSchedule { LastAttempt = now, DeferredTag = "a", DeferredUntil = now.AddDays(1) };
        var copy = JsonSerializer.Deserialize<UpdateSchedule>(JsonSerializer.Serialize(schedule))!;
        Assert.False(copy.Due(now.AddSeconds(59), true));
        Assert.True(copy.Due(now.AddSeconds(60), true));
        Assert.False(copy.Due(now.AddMinutes(29), false));
        Assert.True(copy.Due(now.AddMinutes(30), false));
        Assert.True(copy.Muted("a", now));
        Assert.False(copy.Muted("b", now));
        Assert.False(copy.Muted("a", now.AddDays(1)));
        copy.RetryAfter = now.AddHours(1);
        Assert.False(copy.Due(now.AddMinutes(40), true));
    }

    private sealed class Handler(Func<HttpRequestMessage, HttpResponseMessage> handle) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            Assert.Null(request.Headers.Authorization);
            return Task.FromResult(handle(request));
        }
    }

    private static HttpResponseMessage Reply(byte[] bytes) => new(HttpStatusCode.OK) { Content = new ByteArrayContent(bytes) };

    [Fact]
    public async Task CacheOnlyOnNotModifiedAndRespectRateLimits()
    {
        int requests = 0;
        using var service = new ClientUpdateService("preview", "x64", new Handler(request =>
        {
            Assert.Equal("api.github.com", request.RequestUri!.Host);
            if (++requests == 1)
            {
                var result = Reply(JsonSerializer.SerializeToUtf8Bytes(new[] { Item() }));
                result.Headers.ETag = new EntityTagHeaderValue("\"v1\"");
                return result;
            }
            Assert.Equal("\"v1\"", request.Headers.IfNoneMatch.Single().Tag);
            if (requests == 2) return new(HttpStatusCode.NotModified);
            if (requests == 3) throw new HttpRequestException();
            var limited = new HttpResponseMessage(HttpStatusCode.TooManyRequests);
            limited.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromHours(1));
            return limited;
        }), "");
        var candidate = await service.FetchAsync(default);
        Assert.NotNull(candidate);
        Assert.Equal(candidate, await service.FetchAsync(default));
        await Assert.ThrowsAsync<HttpRequestException>(() => service.FetchAsync(default));
        await Assert.ThrowsAsync<HttpRequestException>(() => service.FetchAsync(default));
        Assert.True(service.RetryAfter > DateTimeOffset.UtcNow.AddMinutes(59));
    }

    [Fact]
    public void SignatureBindsExactManifestVersionArchitectureAndKey()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var publicKey = Convert.ToBase64String(key.ExportSubjectPublicKeyInfo());
        var manifest = Manifest();
        var signature = key.SignData(manifest, HashAlgorithmName.SHA256);
        byte[] Verify(string arch, Version? version = null) =>
            UpdateSignature.ExpectedHash(manifest, signature, publicKey, "preview", version ?? Target, arch);
        Assert.Equal(SHA256.HashData(Setup), Verify("x64"));
        Assert.Equal(SHA256.HashData(new byte[] { 1 }), Verify("arm64"));
        Assert.Throws<InvalidDataException>(() => Verify("x86"));
        Assert.Throws<InvalidDataException>(() => Verify("x64", new(0, 1, 14, 101)));
        manifest[4] ^= 1;
        Assert.Throws<InvalidDataException>(() => Verify("x64"));
    }

    [Theory]
    [InlineData("ok")]
    [InlineData("unsigned")]
    [InlineData("tampered")]
    [InlineData("bad-signature")]
    [InlineData("redirect")]
    [InlineData("cancel")]
    public async Task DownloadsOnlyAuthenticatedPackages(string scenario)
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var signature = key.SignData(Manifest(), HashAlgorithmName.SHA256);
        if (scenario == "bad-signature") signature[0] ^= 1;
        bool installerRequested = false;
        using var service = new ClientUpdateService("preview", "x64", new Handler(request =>
        {
            var url = request.RequestUri!;
            if (url.Host == "api.github.com") return Reply(JsonSerializer.SerializeToUtf8Bytes(new[] { Item(signed: scenario != "unsigned") }));
            if (url.Host == "release-assets.githubusercontent.com")
            {
                var bytes = Setup.ToArray();
                if (scenario == "tampered") bytes[0] ^= 1;
                return Reply(bytes);
            }
            Assert.Equal("github.com", url.Host);
            if (url.Segments.Last() == "SHA256SUMS.sig") return Reply(signature);
            if (url.Segments.Last() == "SHA256SUMS") return Reply(Manifest());
            installerRequested = true;
            var response = new HttpResponseMessage(HttpStatusCode.Found);
            var host = scenario == "redirect" ? "example.invalid" : "release-assets.githubusercontent.com";
            response.Headers.Location = new($"https://{host}/github-production-release-asset/123?token=synthetic");
            return response;
        }), Convert.ToBase64String(key.ExportSubjectPublicKeyInfo()));
        var release = (await service.FetchAsync(default))!;
        var directory = Directory.CreateTempSubdirectory();
        try
        {
            Task Download() => service.DownloadAsync(release, directory.FullName, null, new(scenario == "cancel"));
            if (scenario == "ok")
            {
                await Download();
                Assert.Equal(Setup, await File.ReadAllBytesAsync(Path.Combine(directory.FullName, release.Installer)));
            }
            else if (scenario == "cancel") await Assert.ThrowsAnyAsync<OperationCanceledException>(Download);
            else await Assert.ThrowsAsync<InvalidDataException>(Download);
            Assert.Equal(scenario is "ok" or "tampered" or "redirect", installerRequested);
        }
        finally { directory.Delete(true); }
    }
}
