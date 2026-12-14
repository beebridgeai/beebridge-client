using System.IO.Compression;
using System.Net;
using System.Runtime.InteropServices;
using System.Xml;
using System.Xml.Linq;
using Windows.Management.Deployment;

namespace BeeBridge.Platform;

public sealed partial class DesktopApplications
{
    private const long InstallerLimit = 2L * 1024 * 1024 * 1024;
    private const int ManifestLimit = 1024 * 1024;
    private const string CodexPublisher = "CN=50BDFD77-8903-4850-9FFE-6E8522F64D5B";
    private const string ClaudePublisher = "CN=\"Anthropic, PBC\", O=\"Anthropic, PBC\", L=San Francisco, S=California, C=US, " +
        "SERIALNUMBER=4860621, OID.2.5.4.15=Private Organization, OID.1.3.6.1.4.1.311.60.2.1.2=Delaware, OID.1.3.6.1.4.1.311.60.2.1.3=US";
    private static readonly HttpClient InstallerClient = new(new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false })
    {
        Timeout = Timeout.InfiniteTimeSpan
    };

    /// <summary>Downloads and verifies an MSIX before publishing it in the user's Downloads folder.</summary>
    public static Task<string> DownloadInstallerAsync(DesktopTool tool, IProgress<int> progress, CancellationToken token) =>
        DownloadInstallerAsync(tool, progress, token, RuntimeInformation.OSArchitecture, InstallerClient, Authenticode.IsTrusted,
            GetInstallerDownloadsDirectory);

    /// <summary>Installs a confirmed MSIX for the current user, even without a shell file association.</summary>
    public static async Task InstallAsync(DesktopTool tool, string path)
    {
        path = Path.GetFullPath(path);
        var uri = new Uri(path);
        if (!uri.IsFile || uri.IsUnc || !string.Equals(path, uri.LocalPath, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("请先将安装包复制到本机，再选择该文件。");

        // Keep the package read-only from validation through the end of deployment.
        using var file = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        ValidateInstaller(tool, file, RuntimeInformation.OSArchitecture, Authenticode.IsTrusted);
        try
        {
            var result = await new PackageManager().AddPackageAsync(uri, Array.Empty<Uri>(), DeploymentOptions.None);
            if (result.ExtendedErrorCode is { HResult: < 0 } failure) throw failure;
        }
        catch (Exception error)
        {
            string hint = error.HResult switch
            {
                unchecked((int)0x80073D02) => "请退出正在运行的应用后重试。",
                unchecked((int)0x80073D06) => "已安装更新版本，请刷新工具状态。",
                _ => "请检查系统版本、磁盘空间和应用安装权限。"
            };
            throw new InvalidOperationException($"Windows 安装失败（0x{error.HResult:X8}）。{hint}", error);
        }
    }

    internal static async Task<string> DownloadInstallerAsync(DesktopTool tool, IProgress<int> progress, CancellationToken token,
        Architecture architecture, HttpClient client, Func<string, bool> isTrusted, Func<string> getDownloadsDirectory)
    {
        ArgumentNullException.ThrowIfNull(progress);
        token.ThrowIfCancellationRequested();
        string arch = InstallerArchitecture(architecture);
        Uri[] sources = tool switch
        {
            DesktopTool.Codex => [new($"https://persistent.oaistatic.com/codex-app-prod/ChatGPT-{arch}.msix")],
            DesktopTool.Claude => [new($"https://claude.ai/api/desktop/win32/{arch}/msix/latest/redirect"),
                new($"https://downloads.claude.ai/releases/win32/{arch}/19.9903.1/Claude-f254c3e77c997354f53c20415f7be138de1bcb8e.msix")],
            _ => throw new ArgumentOutOfRangeException(nameof(tool))
        };
        string directory = await Task.Run(getDownloadsDirectory, token).ConfigureAwait(false);
        string name = $"{(tool == DesktopTool.Codex ? "ChatGPT" : "Claude")}-{arch}";
        int lastPercent = -1;
        Report(0);
        for (int attempt = 0; ; attempt++)
        {
            token.ThrowIfCancellationRequested();
            string staging = Path.Combine(directory, $".BeeBridge-{Guid.NewGuid():N}.partial.msix");
            var output = new FileStream(staging, FileMode.CreateNew, FileAccess.Write, FileShare.None, 64 * 1024, useAsync: true);
            bool published = false;
            try
            {
                await using (output.ConfigureAwait(false))
                    await SaveInstallerAsync(client, sources, sources[attempt], output, Report, token).ConfigureAwait(false);
                await Task.Run(() => ValidateInstaller(tool, staging, architecture, isTrusted), token).ConfigureAwait(false);
                token.ThrowIfCancellationRequested();
                string path = PublishInstaller(staging, directory, name);
                published = true;
                Report(100);
                return path;
            }
            catch (Exception error) when (!published && attempt + 1 < sources.Length &&
                error is HttpRequestException or TimeoutException or InvalidDataException)
            {
                token.ThrowIfCancellationRequested();
            }
            finally
            {
                if (!published)
                {
                    try { File.Delete(staging); }
                    catch (IOException) { }
                    catch (UnauthorizedAccessException) { }
                }
            }
        }

        void Report(int percent)
        {
            if (percent <= lastPercent) return;
            lastPercent = percent;
            progress.Report(percent);
        }
    }

    private static string PublishInstaller(string staging, string directory, string name)
    {
        string path = Path.Combine(directory, name + ".msix");
        try { File.Move(staging, path, overwrite: false); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException && Path.Exists(path))
        {
            path = Path.Combine(directory, $"{name}-{Guid.NewGuid():N}.msix");
            File.Move(staging, path, overwrite: false);
        }
        return path;
    }

    private static string GetInstallerDownloadsDirectory()
    {
        const uint create = 0x00008000; // KF_FLAG_CREATE
        var folderId = new Guid("374DE290-123F-4565-9164-39C4925E467B"); // FOLDERID_Downloads
        int initialized = CoInitializeEx(IntPtr.Zero, 0); // COINIT_MULTITHREADED
        if (initialized < 0) throw new IOException("Windows 无法定位下载文件夹。", Marshal.GetExceptionForHR(initialized));
        try
        {
            int result = SHGetKnownFolderPath(ref folderId, create, IntPtr.Zero, out var path);
            try
            {
                if (result < 0) throw new IOException("Windows 无法定位下载文件夹。", Marshal.GetExceptionForHR(result));
                return Marshal.PtrToStringUni(path) ?? throw new IOException("Windows 未返回下载文件夹路径。");
            }
            finally { Marshal.FreeCoTaskMem(path); }
        }
        finally { CoUninitialize(); }
    }

    [DllImport("shell32.dll", ExactSpelling = true)]
    private static extern int SHGetKnownFolderPath(ref Guid folderId, uint flags, IntPtr token, out IntPtr path);

    [DllImport("ole32.dll", ExactSpelling = true)]
    private static extern int CoInitializeEx(IntPtr reserved, uint apartment);

    [DllImport("ole32.dll", ExactSpelling = true)]
    private static extern void CoUninitialize();

    private static async Task SaveInstallerAsync(HttpClient client, Uri[] sources, Uri source, FileStream output,
        Action<int> report, CancellationToken token)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(20));
        try
        {
            using var response = await GetInstallerResponseAsync(client, sources, source, deadline.Token).ConfigureAwait(false);
            if (response.StatusCode is not (HttpStatusCode.OK or HttpStatusCode.PartialContent))
                throw new HttpRequestException($"下载服务器返回 HTTP {(int)response.StatusCode}。", null, response.StatusCode);

            long? length = response.Content.Headers.ContentLength;
            if (response.StatusCode == HttpStatusCode.PartialContent)
            {
                var range = response.Content.Headers.ContentRange;
                if (range is not { Unit: "bytes", From: 0, To: long end, Length: long total } || end != total - 1 ||
                    (length.HasValue && length.Value != total))
                    throw new InvalidDataException("下载服务器未返回完整安装包。");
                length = total;
            }
            if (length is <= 0 or > InstallerLimit) throw new InvalidDataException("安装包大小超出允许范围。");

            deadline.CancelAfter(TimeSpan.FromMinutes(30));
            using var input = await response.Content.ReadAsStreamAsync(deadline.Token).ConfigureAwait(false);
            byte[] buffer = new byte[64 * 1024];
            long written = 0;
            while (true)
            {
                int count;
                try { count = await input.ReadAsync(buffer.AsMemory(), deadline.Token).ConfigureAwait(false); }
                catch (IOException error)
                {
                    deadline.Token.ThrowIfCancellationRequested();
                    throw new HttpRequestException("下载安装包时连接中断。", error);
                }
                if (count == 0) break;
                written += count;
                if (written > InstallerLimit || written > length) throw new InvalidDataException("安装包大小超出允许范围。");
                await output.WriteAsync(buffer.AsMemory(0, count), deadline.Token).ConfigureAwait(false);
                if (length is long size) report((int)Math.Min(99, written * 100 / size));
            }
            deadline.Token.ThrowIfCancellationRequested();
            if (written == 0 || (length.HasValue && written != length.Value)) throw new InvalidDataException("安装包下载不完整。");
        }
        catch (OperationCanceledException error)
        {
            token.ThrowIfCancellationRequested();
            throw new TimeoutException("下载安装包超时。", error);
        }
    }

    private static async Task<HttpResponseMessage> GetInstallerResponseAsync(HttpClient client, Uri[] sources, Uri uri, CancellationToken token)
    {
        for (int redirects = 0; ; redirects++)
        {
            var response = await client.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
            if (response.StatusCode is not (HttpStatusCode.MovedPermanently or HttpStatusCode.Found or HttpStatusCode.SeeOther or
                HttpStatusCode.TemporaryRedirect or HttpStatusCode.PermanentRedirect)) return response;

            using (response)
            {
                if (redirects >= 4 || response.Headers.Location is not { } location || !Uri.TryCreate(uri, location, out var next) ||
                    next.Scheme != Uri.UriSchemeHttps || !next.IsDefaultPort || next.UserInfo.Length > 0 ||
                    !sources.Any(source => source.IdnHost == next.IdnHost))
                    throw new HttpRequestException("下载服务器返回了无效的重定向地址。", null, response.StatusCode);
                uri = next;
            }
        }
    }

    internal static void ValidateInstaller(DesktopTool tool, string path, Architecture architecture, Func<string, bool> isTrusted)
    {
        using var file = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        ValidateInstaller(tool, file, architecture, isTrusted);
    }

    private static void ValidateInstaller(DesktopTool tool, FileStream file, Architecture architecture, Func<string, bool> isTrusted)
    {
        string arch = InstallerArchitecture(architecture);
        var (name, publisher) = tool switch
        {
            DesktopTool.Codex => ("OpenAI.Codex", CodexPublisher),
            DesktopTool.Claude => ("Claude", ClaudePublisher),
            _ => throw new ArgumentOutOfRangeException(nameof(tool))
        };
        if (!string.Equals(Path.GetExtension(file.Name), ".msix", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("请选择 MSIX 安装包。");
        if (file.Length is <= 0 or > InstallerLimit) throw new InvalidDataException("安装包大小超出允许范围。");
        Span<byte> header = stackalloc byte[4];
        if (file.ReadAtLeast(header, header.Length, false) != header.Length || !header.SequenceEqual("PK\u0003\u0004"u8))
            throw new InvalidDataException("文件不是有效的 MSIX 安装包。");
        file.Position = 0;
        if (!isTrusted(file.Name)) throw new InvalidDataException("Windows 未信任此安装包的签名。");

        XElement? root;
        try
        {
            using var zip = new ZipArchive(file, ZipArchiveMode.Read, leaveOpen: true);
            var manifests = zip.Entries.Where(entry => entry.FullName.Equals("AppxManifest.xml", StringComparison.OrdinalIgnoreCase)).Take(2).ToArray();
            if (manifests is not [var manifest] || manifest.Length is <= 0 or > ManifestLimit)
                throw new InvalidDataException("MSIX 安装包的清单缺失或无效。");
            using var stream = manifest.Open();
            using var reader = XmlReader.Create(stream, new XmlReaderSettings { DtdProcessing = DtdProcessing.Prohibit, MaxCharactersInDocument = ManifestLimit });
            root = XDocument.Load(reader).Root;
        }
        catch (Exception error) when (error is XmlException or InvalidDataException)
        {
            throw new InvalidDataException("无法读取 MSIX 安装包的清单。", error);
        }
        XNamespace ns = "http://schemas.microsoft.com/appx/manifest/foundation/windows10";
        var identities = root?.Elements(ns + "Identity").Take(2).ToArray();
        if (root?.Name != ns + "Package" || identities is not [var identity] ||
            (string?)identity.Attribute("Name") != name || (string?)identity.Attribute("Publisher") != publisher)
            throw new InvalidDataException("安装包的应用或发布者与所选工具不匹配。");
        if ((string?)identity.Attribute("ProcessorArchitecture") != arch)
            throw new InvalidDataException($"请选择适用于本机架构（{arch}）的安装包。");
    }

    private static string InstallerArchitecture(Architecture architecture) => architecture switch
    {
        Architecture.X64 => "x64",
        Architecture.Arm64 => "arm64",
        _ => throw new PlatformNotSupportedException("仅支持 x64 和 ARM64 Windows 安装包。")
    };
}
