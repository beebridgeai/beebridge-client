using System.ComponentModel;
using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BeeBridge.Core;

internal sealed class AccountOAuth(DesktopHttp http, Func<Uri, bool>? openBrowser, TimeProvider clock, TimeSpan callbackTimeout, bool preview)
{
    private const string ClientId = "beebridge-windows";
    private static readonly string[] Scopes = ["api_key:read", "api_key:reveal", "profile:read", "usage:read"];

    internal async Task<Token> AuthorizeAsync(bool requestWorkspaces, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (requestWorkspaces) await CheckWorkspaceAuthorizationAsync(ct).ConfigureAwait(false);
        var state = Base64Url(RandomNumberGenerator.GetBytes(32));
        var verifier = Base64Url(RandomNumberGenerator.GetBytes(32));
        var challenge = Base64Url(SHA256.HashData(Encoding.ASCII.GetBytes(verifier)));
        var callback = await WaitAsync(state, challenge, requestWorkspaces, ct).ConfigureAwait(false);
        if (callback.Result.Error is string error)
            throw new AccountException(error switch
            {
                "access_denied" => AccountErrorCode.AuthorizationDenied,
                "invalid_scope" => AccountErrorCode.AuthorizationScopeRejected,
                _ => AccountErrorCode.AuthorizationRejected
            });

        var sentAt = clock.GetUtcNow();
        using var form = new FormUrlEncodedContent(new Dictionary<string, string>
        {
            ["grant_type"] = "authorization_code", ["code"] = callback.Result.Code!, ["client_id"] = ClientId,
            ["redirect_uri"] = callback.Redirect, ["code_verifier"] = verifier, ["resource"] = DesktopHttp.Resource
        });
        try
        {
            var response = await http.SendAsync(DesktopHttp.Issuer, "/oauth/token", ct, method: HttpMethod.Post, content: form)
                .ConfigureAwait(false);
            if (response is not { Status: 200, IsJson: true, Oversized: false }) throw new JsonException();
            var result = DesktopHttp.Wire<TokenWire>(response.Body);
            var givenScopes = result.Scope?.Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (result.TokenType != "Bearer" || !AccountCredentialFormat.IsPat(result.AccessToken) ||
                result.ExpiresIn is < 1 or > 2_592_000 || givenScopes is null ||
                !Scopes.ToHashSet(StringComparer.Ordinal).SetEquals(givenScopes)) throw new JsonException();
            var expiry = sentAt.AddSeconds(result.ExpiresIn);
            if (expiry <= clock.GetUtcNow()) throw new JsonException();
            return new Token(result.AccessToken!, expiry);
        }
        catch (Exception e) when (e is AccountException or JsonException)
        {
            throw new AccountException(AccountErrorCode.ExchangeUncertain);
        }
    }

    private sealed record Metadata(string? Issuer, string? AuthorizationEndpoint, string[]? DesktopWorkspaceClientsSupported);

    private async Task CheckWorkspaceAuthorizationAsync(CancellationToken ct)
    {
        var reply = await http.SendAsync(DesktopHttp.Issuer, "/.well-known/oauth-authorization-server", ct).ConfigureAwait(false);
        if (reply is { Status: 200, IsJson: true, Oversized: false })
        {
            try
            {
                var metadata = DesktopHttp.Wire<Metadata>(reply.Body);
                if (metadata.Issuer == DesktopHttp.Issuer && metadata.AuthorizationEndpoint == DesktopHttp.Issuer + "/oauth/authorize" &&
                    metadata.DesktopWorkspaceClientsSupported?.Contains(ClientId, StringComparer.Ordinal) == true) return;
            }
            catch (JsonException) { throw new AccountException(AccountErrorCode.InvalidResponse); }
        }
        throw new AccountException(AccountErrorCode.WorkspaceAuthorizationUnavailable);
    }

    private async Task<(OAuthCallback Result, string Redirect)> WaitAsync(string state, string challenge, bool requestWorkspaces, CancellationToken ct)
    {
        using var listener = new OAuthLoopback(state, preview);
        var redirect = listener.Redirect.AbsoluteUri;
        var parameters = new Dictionary<string, string>
        {
            ["client_id"] = ClientId, ["redirect_uri"] = redirect, ["response_type"] = "code",
            ["scope"] = string.Join(' ', Scopes), ["state"] = state, ["code_challenge"] = challenge,
            ["code_challenge_method"] = "S256", ["resource"] = DesktopHttp.Resource
        };
        if (requestWorkspaces) parameters.Add("workspace_access", "member");
        if (openBrowser is null)
        {
            var safeName = string.Concat(Environment.MachineName.EnumerateRunes().Where(r =>
                Rune.GetUnicodeCategory(r) is not (System.Globalization.UnicodeCategory.Control or System.Globalization.UnicodeCategory.Format))
                .Take(48)).Trim();
            if (safeName.Length > 0) parameters.Add("device_name", safeName);
        }
        var query = string.Join('&', parameters.Select(pair => $"{pair.Key}={Uri.EscapeDataString(pair.Value)}"));
        var target = new Uri($"{DesktopHttp.Issuer}/oauth/authorize?{query}");
        using var timeout = new CancellationTokenSource(callbackTimeout);
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct, timeout.Token);
        try
        {
            ct.ThrowIfCancellationRequested();
            // Start accepting before handing the URL to the shell or an injected browser.
            var read = listener.ReceiveAsync(budget.Token);
            try
            {
                bool opened;
                try { opened = (openBrowser ?? OpenSystemBrowser)(target); }
                catch (Exception e) when (e is Win32Exception or InvalidOperationException or PlatformNotSupportedException)
                {
                    opened = false;
                }
                if (!opened) throw new AccountException(AccountErrorCode.BrowserUnavailable);
                return (await read.ConfigureAwait(false), redirect);
            }
            finally
            {
                await budget.CancelAsync().ConfigureAwait(false);
                if (!read.IsCompletedSuccessfully)
                {
                    try { await read.ConfigureAwait(false); }
                    catch (Exception e) when (e is OperationCanceledException or AccountException) { }
                }
            }
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested && timeout.IsCancellationRequested)
        {
            throw new AccountException(AccountErrorCode.AuthorizationTimedOut);
        }
    }

    internal static bool OpenSystemBrowser(Uri target)
    {
        using var process = Process.Start(new ProcessStartInfo(target.AbsoluteUri) { UseShellExecute = true });
        return true; // A successful shell association need not return a process handle.
    }

    internal static string Base64Url(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    internal sealed class Token(string pat, DateTimeOffset expiresAt)
    {
        internal string Pat { get; } = pat;
        internal DateTimeOffset ExpiresAt { get; } = expiresAt;
    }

    private sealed record TokenWire([property: JsonRequired] string? AccessToken, [property: JsonRequired] string? TokenType,
        [property: JsonRequired] int ExpiresIn, [property: JsonRequired] string? Scope);
}
