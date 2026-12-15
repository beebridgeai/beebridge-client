using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using System.Xml.Linq;
using BeeBridge.Platform;
using Xunit;

namespace BeeBridge.Tests;

public sealed class DesktopInstallerTests : IDisposable
{
    private readonly DirectoryInfo downloads = Directory.CreateTempSubdirectory("BeeBridge-installer-tests-");

    public void Dispose() => downloads.Delete(recursive: true);
    [Fact]
    public async Task CodexPublishesCompleteRangeWithoutOverwritingAndReportsEachPercentOnce()
    {
        byte[] msix = Package(DesktopTool.Codex, "x64");
        string existing = Path.Combine(downloads.FullName, "ChatGPT-x64.msix");
        File.WriteAllText(existing, "existing file");
        using var client = new HttpClient(new StubHandler(request =>
        {
            Assert.Equal("https://persistent.oaistatic.com/codex-app-prod/ChatGPT-x64.msix", request.RequestUri!.AbsoluteUri);
            var content = new StreamContent(new SmallReads(msix));
            content.Headers.ContentRange = new ContentRangeHeaderValue(0, msix.Length - 1, msix.Length);
            return new HttpResponseMessage(HttpStatusCode.PartialContent) { Content = content };
        }));
        var progress = new ProgressLog();
        string path = await DesktopApplications.DownloadInstallerAsync(DesktopTool.Codex, progress, CancellationToken.None,
            Architecture.X64, client, file =>
            {
                Assert.Equal(99, progress.Values[^1]);
                Assert.Equal(msix, File.ReadAllBytes(file));
                Assert.Equal(downloads.FullName, Path.GetDirectoryName(file));
                Assert.EndsWith(".partial.msix", file);
                return true;
            }, () => downloads.FullName);
        Assert.True(Path.IsPathFullyQualified(path));
        Assert.Equal(downloads.FullName, Path.GetDirectoryName(path));
        Assert.NotEqual(existing, path);
        Assert.Equal(".msix", Path.GetExtension(path));
        Assert.Equal("existing file", File.ReadAllText(existing));
        Assert.Equal(msix, File.ReadAllBytes(path));
        Assert.Empty(downloads.EnumerateFiles("*.partial.msix"));
        Assert.Equal(Enumerable.Range(0, 101), progress.Values);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ClaudeHandlesRedirectOrDirectCdnFallback(bool primaryFails)
    {
        const string cdn = "https://downloads.claude.ai/releases/win32/arm64/19.9903.1/Claude-f254c3e77c997354f53c20415f7be138de1bcb8e.msix";
        var requests = new List<string>();
        using var client = new HttpClient(new StubHandler(request =>
        {
            requests.Add(request.RequestUri!.AbsoluteUri);
            if (requests.Count == 2)
                return new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(Package(DesktopTool.Claude, "arm64")) };
            if (primaryFails) throw new HttpRequestException("Simulated connection failure");
            return new HttpResponseMessage(HttpStatusCode.TemporaryRedirect) { Headers = { Location = new Uri(cdn) } };
        }));
        var progress = new ProgressLog();
        string path = await DesktopApplications.DownloadInstallerAsync(DesktopTool.Claude, progress, CancellationToken.None,
            Architecture.Arm64, client, _ => true, () => downloads.FullName);
        Assert.Equal(["https://claude.ai/api/desktop/win32/arm64/msix/latest/redirect", cdn], requests);
        Assert.Equal(Path.Combine(downloads.FullName, "Claude-arm64.msix"), path);
        Assert.Equal([0, 99, 100], progress.Values);
    }

    [Fact]
    public async Task CancellationDuringTransferStopsBeforeValidationAndFallback()
    {
        int requests = 0;
        using var client = new HttpClient(new StubHandler(_ =>
        {
            requests++;
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(Package(DesktopTool.Claude, "x64")) };
        }));
        using var cancellation = new CancellationTokenSource();
        var progress = new ProgressLog(value => { if (value > 0) cancellation.Cancel(); });
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => DesktopApplications.DownloadInstallerAsync(DesktopTool.Claude,
            progress, cancellation.Token, Architecture.X64, client, _ => throw new InvalidOperationException("Unexpected validation"), () => downloads.FullName));
        Assert.Equal(1, requests);
        Assert.Empty(downloads.EnumerateFiles());
        Assert.Equal([0, 99], progress.Values);
    }

    [Theory]
    [InlineData(HttpStatusCode.PartialContent, 4)]
    [InlineData(HttpStatusCode.OK, 4)]
    [InlineData(HttpStatusCode.OK, 2147483649L)]
    public async Task RejectsPartialShortOrOversizedResponse(HttpStatusCode status, long length)
    {
        using var client = new HttpClient(new StubHandler(_ =>
        {
            var content = new ByteArrayContent([0, 1, 2]);
            content.Headers.ContentLength = length;
            if (status == HttpStatusCode.PartialContent) content.Headers.ContentRange = new ContentRangeHeaderValue(0, 2, length);
            return new HttpResponseMessage(status) { Content = content };
        }));
        var progress = new ProgressLog();
        await Assert.ThrowsAsync<InvalidDataException>(() => DesktopApplications.DownloadInstallerAsync(DesktopTool.Codex,
            progress, CancellationToken.None, Architecture.X64, client, _ => throw new InvalidOperationException("Unexpected validation"), () => downloads.FullName));
        Assert.DoesNotContain(100, progress.Values);
        Assert.Empty(downloads.EnumerateFiles());
    }

    [Fact]
    public async Task UntrustedSignatureRemovesDownload()
    {
        using var client = new HttpClient(new StubHandler(_ => new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new ByteArrayContent(Package(DesktopTool.Codex, "x64"))
        }));
        var progress = new ProgressLog();
        await Assert.ThrowsAsync<InvalidDataException>(() => DesktopApplications.DownloadInstallerAsync(DesktopTool.Codex,
            progress, CancellationToken.None, Architecture.X64, client, path =>
            {
                Assert.True(File.Exists(path));
                return false;
            }, () => downloads.FullName));
        Assert.Empty(downloads.EnumerateFiles());
        Assert.Equal([0, 99], progress.Values);
    }

    [Fact]
    public void LocalValidationRejectsWrongNamePublisherAndArchitecture()
    {
        string path = Path.Combine(downloads.FullName, "offline.msix");
        File.WriteAllBytes(path, Package(DesktopTool.Codex, "x64"));
        Assert.Throws<InvalidDataException>(() => DesktopApplications.ValidateInstaller(DesktopTool.Claude, path, Architecture.X64, _ => true));
        Assert.Throws<InvalidDataException>(() => DesktopApplications.ValidateInstaller(DesktopTool.Codex, path, Architecture.Arm64, _ => true));

        File.WriteAllBytes(path, Package(DesktopTool.Codex, "x64", "CN=Unrelated publisher"));
        Assert.Throws<InvalidDataException>(() => DesktopApplications.ValidateInstaller(DesktopTool.Codex, path, Architecture.X64, _ => true));
    }

    [WindowsFact]
    public async Task WindowsRejectsUnsignedMsixWithMatchingIdentityBeforeDeployment()
    {
        string path = Path.Combine(downloads.FullName, "unsigned.msix");
        string arch = RuntimeInformation.OSArchitecture == Architecture.Arm64 ? "arm64" : "x64";
        File.WriteAllBytes(path, Package(DesktopTool.Codex, arch));
        var error = await Assert.ThrowsAsync<InvalidDataException>(() => DesktopApplications.InstallAsync(DesktopTool.Codex, path));
        Assert.Equal("Windows 未信任此安装包的签名。", error.Message);
    }

    [WindowsFact]
    public async Task DeploymentRejectsNetworkPathsBeforeOpeningThePackage()
    {
        var error = await Assert.ThrowsAsync<InvalidDataException>(() =>
            DesktopApplications.InstallAsync(DesktopTool.Claude, @"\\server\share\Claude.msix"));
        Assert.Contains("复制到本机", error.Message);
    }

    [Theory]
    [InlineData(DesktopTool.Codex, "OpenAI.Codex_2p2nqsd0c76g0!App")]
    [InlineData(DesktopTool.Claude, "Claude_pzs8sxrjxfjjc!Claude")]
    public void UsesTheMainApplicationIdForEachFamily(DesktopTool tool, string id)
    {
        Assert.Equal(id, DesktopApplications.MainAppUserModelId(tool));
    }

    [Fact]
    public void OnlyAnOlderInstanceOfTheInstalledCodexDesktopNeedsRestart()
    {
        string app = Path.Combine(downloads.FullName, "OpenAI.Codex", "app");
        var written = DateTime.UtcNow;
        var older = written.AddMinutes(-2);
        Assert.True(DesktopApplications.NeedsRestart(app, Path.Combine(app, "ChatGPT.exe"), older, written));
        Assert.True(DesktopApplications.NeedsRestart(app, Path.Combine(app, "Codex.exe"), older, written));
        Assert.False(DesktopApplications.NeedsRestart(app, Path.Combine(app, "resources", "codex.exe"), older, written));
        Assert.False(DesktopApplications.NeedsRestart(app, Path.Combine(downloads.FullName, "ChatGPT.exe"), older, written));
        Assert.False(DesktopApplications.NeedsRestart(app, Path.Combine(app, "ChatGPT.exe"), written.AddSeconds(1), written));
    }

    [Fact]
    public void CodexLaunchUsesTheDesktopEntryAndOnlySetsHomeForTheChild()
    {
        var app = downloads.CreateSubdirectory("OpenAI.Codex package");
        string home = Path.Combine(downloads.FullName, "蜂桥 config");
        string? parent = Environment.GetEnvironmentVariable("CODEX_HOME");
        var codex = Path.Combine(app.FullName, "Codex.exe");
        var chat = Path.Combine(app.FullName, "ChatGPT.exe");
        File.WriteAllText(Path.Combine(app.CreateSubdirectory("resources").FullName, "codex.exe"), "cli");
        Assert.Throws<InvalidOperationException>(() => DesktopApplications.CodexStartInfo(app.FullName, home));
        File.WriteAllText(codex, "old desktop entry");
        Assert.Equal(codex, DesktopApplications.CodexStartInfo(app.FullName, home).FileName);
        File.WriteAllText(chat, "current desktop entry");
        var launch = DesktopApplications.CodexStartInfo(app.FullName, home);
        Assert.Equal(chat, launch.FileName);
        Assert.Equal(home, launch.Environment["CODEX_HOME"]);
        Assert.Equal(parent, Environment.GetEnvironmentVariable("CODEX_HOME"));
        Assert.Empty(launch.Arguments);
        Assert.False(launch.UseShellExecute);
    }

    private static byte[] Package(DesktopTool tool, string arch, string? publisher = null)
    {
        XNamespace ns = "http://schemas.microsoft.com/appx/manifest/foundation/windows10";
        bool codex = tool == DesktopTool.Codex;
        publisher ??= codex ? "CN=50BDFD77-8903-4850-9FFE-6E8522F64D5B" :
            """CN="Anthropic, PBC", O="Anthropic, PBC", L=San Francisco, S=California, C=US, SERIALNUMBER=4860621, OID.2.5.4.15=Private Organization, OID.1.3.6.1.4.1.311.60.2.1.2=Delaware, OID.1.3.6.1.4.1.311.60.2.1.3=US""";
        var manifest = new XElement(ns + "Package", new XElement(ns + "Identity",
            new XAttribute("Name", codex ? "OpenAI.Codex" : "Claude"), new XAttribute("Publisher", publisher),
            new XAttribute("ProcessorArchitecture", arch)));
        using var data = new MemoryStream();
        using (var zip = new ZipArchive(data, ZipArchiveMode.Create, leaveOpen: true))
        using (var entry = zip.CreateEntry("AppxManifest.xml").Open())
            manifest.Save(entry);
        return data.ToArray();
    }

    private sealed class StubHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            return Task.FromResult(respond(request));
        }
    }

    private sealed class SmallReads(byte[] data) : MemoryStream(data)
    {
        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) =>
            base.ReadAsync(buffer[..Math.Min(1, buffer.Length)], cancellationToken);
    }

    private sealed class ProgressLog(Action<int>? onReport = null) : IProgress<int>
    {
        public List<int> Values { get; } = [];
        public void Report(int value)
        {
            Values.Add(value);
            onReport?.Invoke(value);
        }
    }
}
