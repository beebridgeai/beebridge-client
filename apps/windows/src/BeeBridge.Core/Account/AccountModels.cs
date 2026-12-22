namespace BeeBridge.Core;

public sealed record AccountSnapshot(long Id, string Name, long Quota, decimal? QuotaPerUsd, DateTimeOffset ExpiresAt)
{
    public decimal? BalanceUsd => AccountAmounts.ToUsd(Quota, QuotaPerUsd);
}

public sealed record AccountKey(long Id, string Name, string Masked, bool Usable);

public enum ModelProtocol { Responses, Messages, ChatCompletions }

public enum AccountErrorCode
{
    NotConnected, InvalidPat, AccountMismatch, ScopeDenied, InvalidKeySelection, ModelKeyRejected,
    NoResponsesModels, NoMessagesModels, NoChatModels, ModelCompatibilityPending, Unavailable, RequestRejected, InvalidResponse,
    AlreadyConnecting, CallbackUnavailable, BrowserUnavailable, AuthorizationDenied, AuthorizationTimedOut,
    AuthorizationRejected, ExchangeUncertain, LocalStorage, AuthorizationScopeRejected, WorkspaceFixedModelUnavailable,
    WorkspaceAuthorizationUnavailable
}

public sealed class AccountException(AccountErrorCode code) : Exception(MessageFor(code))
{
    public AccountErrorCode Code { get; } = code;

    public bool RequiresReconnect => Code is AccountErrorCode.NotConnected or AccountErrorCode.InvalidPat or AccountErrorCode.AccountMismatch;

    private static string MessageFor(AccountErrorCode code) => code switch
    {
        AccountErrorCode.NotConnected => "请先连接蜂桥账户。",
        AccountErrorCode.InvalidPat => "账户授权已失效，请重新连接蜂桥。",
        AccountErrorCode.AccountMismatch => "账户与授权不一致，请重新连接。",
        AccountErrorCode.ScopeDenied => "当前授权缺少此操作所需的权限。",
        AccountErrorCode.InvalidKeySelection => "请选择有效的 API Key。",
        AccountErrorCode.ModelKeyRejected => "蜂桥拒绝了此 API Key，请核对启用状态、额度和访问限制。",
        AccountErrorCode.NoResponsesModels => "该 Key 没有支持 Responses 的模型，请选择其他 Key。",
        AccountErrorCode.NoChatModels => "该 Key 没有可确认支持 Chat Completions 的对话模型，请更换 Key。",
        AccountErrorCode.NoMessagesModels => "该 Key 没有支持 Messages 的模型，请选择其他 Key。",
        AccountErrorCode.ModelCompatibilityPending => "暂时无法验证所选 Key 的模型协议，请刷新目录或选择其他 Key。",
        AccountErrorCode.WorkspaceFixedModelUnavailable => "此工作 Key 的目录未确认支持当前配置中的固定模型。请选择其他工作 Key。",
        AccountErrorCode.Unavailable => "暂时无法连接蜂桥，请稍后重试。",
        AccountErrorCode.RequestRejected => "蜂桥拒绝了本次请求。",
        AccountErrorCode.InvalidResponse => "蜂桥返回了无法确认的响应。",
        AccountErrorCode.AlreadyConnecting => "蜂桥授权正在进行。",
        AccountErrorCode.CallbackUnavailable => "无法建立本机授权回调，请重新连接。",
        AccountErrorCode.BrowserUnavailable => "无法打开系统浏览器。",
        AccountErrorCode.AuthorizationDenied => "本次授权已拒绝。",
        AccountErrorCode.AuthorizationTimedOut => "等待蜂桥授权超时，请重新连接。",
        AccountErrorCode.WorkspaceAuthorizationUnavailable => "工作空间授权暂不可用。你可以先使用个人空间，稍后再重新授权。",
        AccountErrorCode.AuthorizationRejected => "蜂桥无法完成本次授权。",
        AccountErrorCode.AuthorizationScopeRejected => "蜂桥的授权配置与 Windows 客户端所需权限不匹配，请联系蜂桥支持。",
        AccountErrorCode.ExchangeUncertain => "无法确认授权结果，请在蜂桥「安全与访问」核对访问令牌。",
        AccountErrorCode.LocalStorage => "无法读取或保存本机账户信息。",
        _ => "无法操作蜂桥账户。"
    };
}

internal static class AccountAmounts
{
    internal static decimal? ToUsd(long quota, decimal? quotaPerUsd)
    {
        if (quotaPerUsd is not > 0) return null;
        try { return quota / quotaPerUsd.Value; }
        catch (OverflowException) { return null; }
    }
}

internal static class AccountCredentialFormat
{
    internal static bool IsPat(string? value) => value is { Length: 47 } &&
        value.StartsWith("nap_", StringComparison.Ordinal) && value[4..].All(char.IsAsciiLetterOrDigit);

    internal static bool IsOAuthValue(string? value) => value is { Length: 43 } &&
        value.All(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_');

    internal static string? ModelKey(string? value)
    {
        if (value is null) return null;
        var body = value.StartsWith("sk-", StringComparison.Ordinal) ? value[3..] : value;
        return body.Length is >= 1 and <= 256 && body.All(char.IsAsciiLetterOrDigit) ? "sk-" + body : null;
    }
}
