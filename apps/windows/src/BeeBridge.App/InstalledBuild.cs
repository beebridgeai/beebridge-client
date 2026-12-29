using System.Reflection;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using BeeBridge.Platform;

namespace BeeBridge.App;

internal static class InstalledBuild
{
    private static string? Metadata(string key) => typeof(InstalledBuild).Assembly
        .GetCustomAttributes<AssemblyMetadataAttribute>().SingleOrDefault(attribute => attribute.Key == key)?.Value;

    public static string Channel => Metadata("BeeBridge.Channel") switch
    {
        null or "" or "preview" => "preview",
        "release" => "release",
        _ => throw new InvalidOperationException("未知的蜂桥发行渠道。")
    };
    public static string RootFor(string channel) => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "BeeBridge", "Windows", channel);
    public static string Root => RootFor(Channel);
    public static string StartupName => Channel == "preview" ? "BeeBridge Preview" : "BeeBridge";

    public static Version? Version => Metadata("BeeBridge.Channel") == Channel
        ? typeof(InstalledBuild).Assembly.GetName().Version : null;

    public static string VerifiedHelper() =>
        VerifiedHelper(Path.Combine(AppContext.BaseDirectory, "Helpers", "BeeBridgeCredential.exe"));

    public static string VerifiedHelper(string path)
    {
        var expected = Metadata("BeeBridge.HelperSHA256");
        if (expected?.Length != 64 || !File.Exists(path))
            throw new InvalidOperationException("凭据助手缺失或构建未包含校验信息，请安装完整的蜂桥安装包。");
        using var file = File.OpenRead(path);
        string actual = Convert.ToHexString(SHA256.HashData(file));
        if (!string.Equals(actual, expected, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("凭据助手与安装包不一致，请重新安装蜂桥。");
        if (Channel == "release")
        {
            if (!Authenticode.IsTrusted(path)) throw new InvalidOperationException("Windows 未信任凭据助手的发行签名。");
            using var publisher = Authenticode.Signer(path);
            if (!string.Equals(publisher.GetCertHashString(HashAlgorithmName.SHA256), Metadata("BeeBridge.Publisher"), StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("凭据助手的发布者与蜂桥发行证书不一致。");
        }
        return path;
    }
}
