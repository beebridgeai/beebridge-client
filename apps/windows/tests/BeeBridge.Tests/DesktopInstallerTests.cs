using System.ComponentModel;
using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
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

    private const int ServiceRequiresAdmin = unchecked((int)0x80073D28);

    [Theory]
    [InlineData(DesktopTool.Codex, true, "OpenAI.Codex_1.2.3.4_x64__2p2nqsd0c76g0")]
    [InlineData(DesktopTool.Claude, true, "Claude_1.2.3.4_x64__pzs8sxrjxfjjc")]
    [InlineData(DesktopTool.Codex, false, "OpenAI.Codex_1.2.3.4_x64__2p2nqsd0c76g0")]
    [InlineData(DesktopTool.Claude, false, "Claude_1.2.3.4_x64__pzs8sxrjxfjjc")]
    public async Task ServiceApprovalInstallsForTheOriginalUser(DesktopTool tool, bool sameUser, string fullName)
    {
        var bytes = Package(tool, "x64");
        var path = Path.Combine(downloads.FullName, "蜂桥 下载 (1).msix");
        File.WriteAllBytes(path, bytes);
        var calls = new List<string>();
        bool Trust(string name) { Assert.Equal(path, name); calls.Add("validate"); return true; }
        Task Record(string action, Uri uri)
        {
            Assert.Equal(path, uri.LocalPath);
            calls.Add(action);
            return Task.CompletedTask;
        }
        await DesktopApplications.InstallAsync(tool, path, Architecture.X64, Trust,
            _ => throw new COMException(null, ServiceRequiresAdmin),
            (selected, file) =>
            {
                Assert.Equal(tool, selected);
                Assert.Equal(path, file.Name);
                calls.Add("approve");
                return DesktopApplications.InstallApprovedAsync(selected, file.Name, Convert.ToHexString(SHA256.HashData(bytes)),
                    sameUser, Architecture.X64, Trust, uri => Record("install", uri), uri => Record("stage", uri));
            }, name =>
            {
                Assert.Equal(fullName, name);
                calls.Add("register");
                return Task.CompletedTask;
            });
        if (sameUser) Assert.Equal(["validate", "approve", "validate", "install"], calls);
        else Assert.Equal(["validate", "approve", "validate", "stage", "register"], calls);
    }

    [Theory]
    [InlineData(DesktopTool.Codex)]
    [InlineData(DesktopTool.Claude)]
    public async Task CancelledApprovalKeepsTheFileForANormalRetry(DesktopTool tool)
    {
        var path = Path.Combine(downloads.FullName, "installer.msix");
        var bytes = Package(tool, "arm64");
        File.WriteAllBytes(path, bytes);
        int prompts = 0;
        Task Install(Func<Uri, Task> add) => DesktopApplications.InstallAsync(tool, path, Architecture.Arm64, _ => true, add,
            (_, _) => { prompts++; throw new Win32Exception(1223); }, _ => throw new InvalidOperationException());
        var error = await Assert.ThrowsAsync<OperationCanceledException>(() => Install(_ => throw new COMException(null, ServiceRequiresAdmin)));
        Assert.Contains("取消", error.Message);
        Assert.Contains("选择本地安装包", error.Message);
        Assert.Equal(bytes, File.ReadAllBytes(path));
        await Install(_ => Task.CompletedTask);
        Assert.Equal(1, prompts);
    }

    [Theory]
    [InlineData(unchecked((int)0x80073D02), "退出正在运行")]
    [InlineData(unchecked((int)0x80073D06), "更新版本")]
    [InlineData(unchecked((int)0x80070005), "权限")]
    public async Task OtherDeploymentErrorsDoNotPrompt(int code, string hint)
    {
        var path = Path.Combine(downloads.FullName, "offline.msix");
        File.WriteAllBytes(path, Package(DesktopTool.Codex, "x64"));
        var error = await Assert.ThrowsAsync<InvalidOperationException>(() => DesktopApplications.InstallAsync(
            DesktopTool.Codex, path, Architecture.X64, _ => true, _ => throw new COMException(null, code),
            (_, _) => throw new InvalidOperationException(), _ => throw new InvalidOperationException()));
        Assert.Contains($"0x{code:X8}", error.Message);
        Assert.Contains(hint, error.Message);
    }

    [Fact]
    public async Task FailedElevatedDeploymentIsReportedWithoutAnotherPrompt()
    {
        var path = Path.Combine(downloads.FullName, "Claude.msix");
        File.WriteAllBytes(path, Package(DesktopTool.Claude, "x64"));
        int prompts = 0;
        var error = await Assert.ThrowsAsync<InvalidOperationException>(() => DesktopApplications.InstallAsync(
            DesktopTool.Claude, path, Architecture.X64, _ => true, _ => throw new COMException(null, ServiceRequiresAdmin),
            (_, _) => { prompts++; return Task.FromResult(ServiceRequiresAdmin); }, _ => throw new InvalidOperationException()));
        Assert.Equal(1, prompts);
        Assert.Contains("0x80073D28", error.Message);
        Assert.Contains("管理员权限", error.Message);
    }

    [Fact]
    public async Task ApprovedRequestChecksHashAndPublisherAgainBeforeDeployment()
    {
        var path = Path.Combine(downloads.FullName, "Claude.msix");
        Task Run(string hash) => DesktopApplications.InstallApprovedAsync(DesktopTool.Claude, path, hash, true,
            Architecture.X64, _ => true, _ => throw new InvalidOperationException(), _ => throw new InvalidOperationException());
        File.WriteAllBytes(path, Package(DesktopTool.Claude, "x64"));
        await Assert.ThrowsAsync<InvalidDataException>(() => Run(new string('0', 64)));
        var wrongPublisher = Package(DesktopTool.Claude, "x64", "CN=Other");
        File.WriteAllBytes(path, wrongPublisher);
        await Assert.ThrowsAsync<InvalidDataException>(() => Run(Convert.ToHexString(SHA256.HashData(wrongPublisher))));
    }

    [Fact]
    public void RejectsInvalidInstallerCommandsBeforeTouchingWindows()
    {
        var command = DesktopApplications.InstallCommand;
        var hash = new string('A', 64);
        Assert.Equal(64, DesktopApplications.RunInstaller([command]));
        Assert.Equal(64, DesktopApplications.RunInstaller([command, "Other", "S-1-5-18", hash, downloads.FullName]));
        Assert.Equal(64, DesktopApplications.RunInstaller([command, "Claude", "S-1-5-18", hash, "relative.msix"]));
        Assert.Equal(64, DesktopApplications.RunInstaller([command, "Codex", "S-1-5-18", "", downloads.FullName]));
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
            new XAttribute("ProcessorArchitecture", arch), new XAttribute("Version", "1.2.3.4")));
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
