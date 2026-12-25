namespace BeeBridge.Core;

public static class DesktopActivation
{
    internal static string Url(bool preview) => preview ? "beebridge-preview://open" : "beebridge://open";

    public static bool Accepts(string[] args, bool preview) =>
        args is ["--open-url", var url] && url == Url(preview);
}

internal static class OAuthPage
{
    private static readonly string? Template = LoadTemplate();

    private static string? LoadTemplate()
    {
        using var stream = typeof(OAuthPage).Assembly.GetManifestResourceStream("callback.html");
        if (stream is null) return null;
        using var reader = new StreamReader(stream);
        return reader.ReadToEnd();
    }

    internal static string Render(OAuthCallback? answer, bool preview, string nonce)
    {
        var (title, message) = answer switch
        {
            null => ("授权请求无效", "请从蜂桥客户端重新发起授权。"),
            { Code: not null } => ("授权成功", "请返回蜂桥客户端查看连接状态。"),
            { Error: "access_denied" } => ("已取消授权", "请返回蜂桥客户端重新授权。"),
            _ => ("授权未完成", "请返回蜂桥客户端查看详情。")
        };
        return Template?.Replace("{{nonce}}", nonce)
            .Replace("{{title}}", title)
            .Replace("{{message}}", message)
            .Replace("{{state}}", answer?.Code is null ? "notice" : "")
            .Replace("{{url}}", DesktopActivation.Url(preview))
            .Replace("{{mac}}", "false")
            ?? $"<!doctype html><meta charset=utf-8><h1>{title}</h1><p>{message}</p>";
    }
}
