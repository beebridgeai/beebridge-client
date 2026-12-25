using System.ComponentModel;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;

namespace BeeBridge.Core;

internal sealed class WorkKeyAuthorization(WorkspaceApi api, Func<Uri, bool>? openBrowser, TimeProvider clock, TimeSpan timeout, bool preview)
{
    internal async Task<AuthorizedWorkKey> RunAsync(string pat, long owner, WorkspaceMembership membership, WorkspaceKey? key,
        WorkKeyTool tool, WorkKeyDelivery delivery, Action<CancellationToken> check, DateTimeOffset patExpiresAt,
        CancellationToken displaySession, CancellationToken token)
    {
        WorkspaceWire.Validate(membership);
        if (key is not null) WorkspaceWire.Validate(key);
        if (!Enum.IsDefined(delivery) || !Enum.IsDefined(tool) ||
            (delivery == WorkKeyDelivery.ManualDisplay && tool != WorkKeyTool.Claude)) throw WorkspaceWire.Invalid();
        bool createDefault = key is null;
        if (createDefault && !(await ReadKeysAsync().ConfigureAwait(false)).CanCreateDefault)
            throw WorkspaceWire.Changed();
        var toolName = tool == WorkKeyTool.Codex ? "codex" : "claude";
        var mode = delivery == WorkKeyDelivery.Configure ? "configure" : "manual_display";
        var state = AccountOAuth.Base64Url(RandomNumberGenerator.GetBytes(32));
        var verifier = AccountOAuth.Base64Url(RandomNumberGenerator.GetBytes(32));
        var challenge = AccountOAuth.Base64Url(SHA256.HashData(Encoding.ASCII.GetBytes(verifier)));
        check(token);
        using var listener = new OAuthLoopback(state, preview);
        var redirect = listener.Redirect.AbsoluteUri;
        var body = new WorkRequestBody(membership.TenantId, key?.Uuid, key?.Version, toolName, mode, redirect, state, challenge,
            createDefault ? "create_default" : null);
        string? requestId = null;
        bool settled = false;
        try
        {
            var request = await api.CreateRequestAsync(pat, body, token).ConfigureAwait(false);
            if (!AccountCredentialFormat.IsOAuthValue(request.RequestId)) throw WorkspaceWire.Invalid();
            requestId = request.RequestId;
            check(token);
            var expected = $"{DesktopHttp.Issuer}/desktop/work-key/confirm?request_id={requestId}";
            var lifetime = request.ExpiresAt - clock.GetUtcNow();
            if (request.AuthorizationUrl != expected || lifetime <= TimeSpan.Zero || lifetime > TimeSpan.FromMinutes(5).Add(TimeSpan.FromSeconds(5)))
                throw WorkspaceWire.Invalid();

            using var budget = CancellationTokenSource.CreateLinkedTokenSource(token);
            budget.CancelAfter(lifetime < timeout ? lifetime : timeout);
            var read = listener.ReceiveAsync(budget.Token);
            OAuthCallback callback;
            try
            {
                bool opened;
                try { opened = (openBrowser ?? AccountOAuth.OpenSystemBrowser)(new Uri(expected)); }
                catch (Exception error) when (error is Win32Exception or InvalidOperationException or PlatformNotSupportedException)
                {
                    opened = false;
                }
                if (!opened) throw new AccountException(AccountErrorCode.BrowserUnavailable);
                callback = await read.ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (!token.IsCancellationRequested && budget.IsCancellationRequested)
            {
                throw new WorkspaceException(createDefault ? WorkspaceErrorCode.ExchangeUncertain : WorkspaceErrorCode.RequestExpired);
            }
            finally
            {
                await budget.CancelAsync().ConfigureAwait(false);
                if (!read.IsCompletedSuccessfully)
                {
                    try { await read.ConfigureAwait(false); }
                    catch (Exception error) when (error is OperationCanceledException or AccountException) { }
                }
            }
            check(token);
            if (callback.Error is not null)
                throw new WorkspaceException(callback.Error == "access_denied" ? WorkspaceErrorCode.Denied : WorkspaceErrorCode.RequestExpired);
            if (request.ExpiresAt <= clock.GetUtcNow())
                throw new WorkspaceException(createDefault ? WorkspaceErrorCode.ExchangeUncertain : WorkspaceErrorCode.RequestExpired);

            var exchangeStartedAt = clock.GetUtcNow();
            WorkExchange exchanged;
            try
            {
                exchanged = await api.ExchangeAsync(pat, requestId, new(callback.Code!, verifier, redirect), token).ConfigureAwait(false);
            }
            catch (Exception error) when (error is WorkspaceException { Code: WorkspaceErrorCode.Unavailable or WorkspaceErrorCode.InvalidResponse }
                || error is AccountException { Code: AccountErrorCode.Unavailable or AccountErrorCode.InvalidResponse })
            {
                if (createDefault) settled = true;
                throw new WorkspaceException(WorkspaceErrorCode.ExchangeUncertain);
            }
            check(token);
            if (exchanged.AccountId != owner.ToString(CultureInfo.InvariantCulture))
                throw new AccountException(AccountErrorCode.AccountMismatch);
            WorkspaceApi.VerifyTarget(membership, exchanged.TenantId, exchanged.MemberId, exchanged.WorkUserId, exchanged.Version);
            if (exchanged.Tool != toolName || exchanged.Delivery != mode || exchanged.Key is not { Length: 51 } value ||
                !value.StartsWith("sk-", StringComparison.Ordinal) || !value[3..].All(char.IsAsciiLetterOrDigit))
                throw WorkspaceWire.Invalid();

            // Manual display counts time spent exchanging and re-reading the Key against its budget.
            var expires = (delivery == WorkKeyDelivery.ManualDisplay ? exchangeStartedAt : clock.GetUtcNow()).AddSeconds(60);
            if (request.ExpiresAt < expires) expires = request.ExpiresAt;
            if (patExpiresAt < expires) expires = patExpiresAt;
            if (createDefault)
            {
                if (exchanged.KeySource != "create_default" || !WorkspaceWire.Uuid(exchanged.KeyUuid) ||
                    !WorkspaceWire.KeyVersion(exchanged.KeyVersion)) throw WorkspaceWire.Invalid();
                settled = true;
                var refreshed = await ReadKeysAsync().ConfigureAwait(false);
                key = refreshed.Items.FirstOrDefault(item => item.Uuid == exchanged.KeyUuid && item.Version == exchanged.KeyVersion &&
                    item.Group == WorkspaceKeyList.DefaultGroup && item.Name == WorkspaceKeyList.DefaultKeyName) ?? throw WorkspaceWire.Changed();
                check(token);
            }
            else if (exchanged.KeySource is not (null or "existing") || exchanged.KeyUuid != key!.Uuid || exchanged.KeyVersion != key.Version)
                throw WorkspaceWire.Invalid();

            settled = true;
            var remaining = expires - clock.GetUtcNow();
            if (remaining <= TimeSpan.Zero) throw new WorkspaceException(WorkspaceErrorCode.RequestExpired);
            return new AuthorizedWorkKey(value, owner, membership, key!, tool, delivery, createDefault, expires, remaining,
                clock, displaySession, token, ct =>
                {
                    token.ThrowIfCancellationRequested();
                    check(ct);
                    if (clock.GetUtcNow() >= expires) throw new WorkspaceException(WorkspaceErrorCode.RequestExpired);
                });
        }
        catch (WorkspaceException error) when (error.Code == WorkspaceErrorCode.CachePending)
        {
            // Leave an uncertain acknowledgement to expire. The next action is a read.
            settled = true;
            throw;
        }
        finally
        {
            if (requestId is not null && !settled)
            {
                using var cancellation = new CancellationTokenSource(TimeSpan.FromSeconds(2));
                try { await api.CancelAsync(pat, requestId, cancellation.Token).ConfigureAwait(false); }
                catch (Exception error) when (error is OperationCanceledException or AccountException or WorkspaceException or ObjectDisposedException) { }
            }
        }

        Task<WorkspaceKeyList> ReadKeysAsync() => api.ReadKeysAsync(pat, owner, membership, () => check(token), token);
    }
}
