using System.Security.Cryptography;
using System.Text;
using System.Globalization;
using System.Text.Json;

namespace BeeBridge.Core;

/// <summary>One instance serves the window and tray. Restore reads only local state.</summary>
public sealed partial class DesktopAccountService : IDisposable
{
    private readonly object gate = new();
    private readonly ISecretStore secretStore;
    private readonly string snapshotPath;
    private readonly DesktopHttp http;
    private readonly AccountApi api;
    private readonly AccountOAuth oauth;
    private readonly UsageApi usage;
    private readonly WorkspaceApi workspaces;
    private readonly WorkKeyAuthorization workKeyAuthorization;
    private readonly string workspacePreferences;
    private readonly UsageCache cache;
    private readonly TimeProvider clock;
    private AccountState? saved;
    private Session? session;
    private CancellationTokenSource? login;
    private long generation;
    private long refreshOrder;
    private long usageOrder;
    private bool disposed;

    public DesktopAccountService(ISecretStore secretStore, string dataDirectory, HttpMessageHandler? transport = null,
        Func<Uri, bool>? openBrowser = null, TimeProvider? timeProvider = null, TimeSpan? callbackTimeout = null,
        bool preview = false)
    {
        ArgumentNullException.ThrowIfNull(secretStore);
        ArgumentException.ThrowIfNullOrWhiteSpace(dataDirectory);
        var duration = callbackTimeout ?? TimeSpan.FromMinutes(5);
        if (duration <= TimeSpan.Zero || duration > TimeSpan.FromMilliseconds(uint.MaxValue - 1))
            throw new ArgumentOutOfRangeException(nameof(callbackTimeout));
        this.secretStore = secretStore;
        var directory = Path.GetFullPath(dataDirectory);
        snapshotPath = Path.Combine(directory, "account.json");
        workspacePreferences = Path.Combine(directory, "WorkspacePreferences");
        cache = new UsageCache(Path.Combine(directory, "Usage-v1"));
        clock = timeProvider ?? TimeProvider.System;
        http = new DesktopHttp(transport);
        api = new AccountApi(http);
        oauth = new AccountOAuth(http, openBrowser, clock, duration, preview);
        usage = new UsageApi(http, api);
        workspaces = new WorkspaceApi(http);
        workKeyAuthorization = new WorkKeyAuthorization(workspaces, openBrowser, clock, duration, preview);
    }

    public AccountSnapshot? Current { get { lock (gate) return session is { Invalid: false } connected ? connected.Snapshot : null; } }

    public AccountSnapshot? Restore()
    {
        CancellationTokenSource? pending = null;
        try
        {
            lock (gate)
            {
                ObjectDisposedException.ThrowIf(disposed, this);
                pending = DetachLogin();
                generation++;
                session?.StopWorkKeyDisplay();
                session = null;
                saved = ReadState();
                if (saved is null) return null;
                var pat = saved.Rejected ? null : Storage(() => secretStore.Read(SecretName(saved)));
                if (!AccountCredentialFormat.IsPat(pat))
                {
                    DeleteModelKeys(saved);
                    throw new AccountException(AccountErrorCode.InvalidPat);
                }
                if (saved.Snapshot.ExpiresAt <= clock.GetUtcNow()) DeleteModelKeys(saved);
                session = new Session(saved.Snapshot, saved.CredentialId, pat!);
                return session.Snapshot;
            }
        }
        finally { Cancel(pending); }
    }

    public async Task<AccountSnapshot> ConnectAsync(CancellationToken ct = default, bool requestWorkspaces = false)
    {
        long attempt;
        AccountState? previous;
        CancellationTokenSource source;
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            ct.ThrowIfCancellationRequested();
            if (login is not null) throw new AccountException(AccountErrorCode.AlreadyConnecting);
            previous = saved ?? ReadState();
            login = source = CancellationTokenSource.CreateLinkedTokenSource(ct);
            attempt = ++generation;
            session?.StopWorkKeyDisplay();
        }
        using (source)
        {
            try
            {
                var token = await oauth.AuthorizeAsync(requestWorkspaces, source.Token).ConfigureAwait(false);
                CheckAttempt(attempt, source.Token);
                var profile = await api.ReadProfileAsync(token.Pat, source.Token).ConfigureAwait(false);
                CheckAttempt(attempt, source.Token);
                decimal? rate;
                try { rate = await api.ReadQuotaPerUsdAsync(source.Token).ConfigureAwait(false); }
                catch (AccountException) { rate = previous?.Snapshot.Id == profile.Id ? previous.Snapshot.QuotaPerUsd : null; }
                lock (gate)
                {
                    CheckAttempt(attempt, source.Token);
                    if (token.ExpiresAt <= clock.GetUtcNow()) throw new AccountException(AccountErrorCode.InvalidPat);
                    var snapshot = new AccountSnapshot(profile.Id, profile.Label(token.Pat), profile.Quota, rate, token.ExpiresAt);
                    var next = new AccountState(snapshot, Guid.NewGuid());
                    try
                    {
                        Storage(() => secretStore.Write(SecretName(next), token.Pat));
                        var readBack = Storage(() => secretStore.Read(SecretName(next)));
                        if (!string.Equals(readBack, token.Pat, StringComparison.Ordinal))
                            throw new AccountException(AccountErrorCode.LocalStorage);
                        // Clear the old grant while its state is still available for a retry if deletion fails.
                        if (previous is not null) DeleteModelKeys(previous);
                        Storage(() => AccountFiles.Write(snapshotPath, next));
                    }
                    catch (AccountException)
                    {
                        TryDeleteSecret(next);
                        throw;
                    }
                    saved = next;
                    session = new Session(snapshot, next.CredentialId, token.Pat);
                    if (previous is not null)
                    {
                        cache.Purge(previous.Snapshot.Id, previous.CredentialId);
                        TryDeleteSecret(previous);
                    }
                    return snapshot;
                }
            }
            catch (AccountException)
            {
                CheckAttempt(attempt, source.Token);
                throw;
            }
            finally
            {
                lock (gate) if (ReferenceEquals(login, source)) login = null;
            }
        }
    }

    public void CancelConnect()
    {
        CancellationTokenSource? pending;
        lock (gate)
        {
            pending = DetachLogin();
        }
        Cancel(pending);
    }

    public void Disconnect()
    {
        CancellationTokenSource? pending = null;
        try
        {
            lock (gate)
            {
                ObjectDisposedException.ThrowIf(disposed, this);
                pending = DetachLogin();
                generation++;
                session?.StopWorkKeyDisplay();
                session = null;
                var state = saved ?? ReadState();
                if (state is null) return;
                cache.Purge(state.Snapshot.Id, state.CredentialId);
                DeleteModelKeys(state);
                Storage(() => secretStore.Delete(SecretName(state)));
                Storage(() => File.Delete(snapshotPath));
                saved = null;
            }
        }
        finally { Cancel(pending); }
    }

    public async Task<AccountSnapshot> RefreshAsync(CancellationToken ct = default)
    {
        Context context;
        long order;
        lock (gate) { context = Begin(ct); order = ++refreshOrder; }
        var profile = await ReadAccountAsync(context, token => api.ReadProfileAsync(context.Session.Pat, token), ct).ConfigureAwait(false);
        if (profile.Id != context.Session.Snapshot.Id)
        {
            Invalidate(context, ct);
            throw new AccountException(AccountErrorCode.AccountMismatch);
        }
        var rate = await ReadAccountAsync(context, api.ReadQuotaPerUsdAsync, ct).ConfigureAwait(false);
        lock (gate)
        {
            Check(context, ct);
            if (order != refreshOrder) throw new OperationCanceledException();
            var snapshot = context.Session.Snapshot with
            {
                Name = profile.Label(context.Session.Pat), Quota = profile.Quota, QuotaPerUsd = rate
            };
            var next = new AccountState(snapshot, context.Session.CredentialId);
            Storage(() => AccountFiles.Write(snapshotPath, next));
            saved = next;
            context.Session.Snapshot = snapshot;
            return snapshot;
        }
    }

    public Task<IReadOnlyList<AccountKey>> GetKeysAsync(CancellationToken ct = default)
    {
        var context = Begin(ct);
        return ReadAccountAsync(context, token => api.ReadKeysAsync(context.Session.Pat, clock.GetUtcNow(), () => Check(context, token), token), ct);
    }

    public Task<string> RevealKeyAsync(long keyId, CancellationToken ct = default) =>
        VerifySelectedKeyAsync(keyId, ct, async (_, key, _) =>
        {
            // Standalone foreground reveal checks /v1/models as well as the PAT's reveal permission.
            // Protocol choice belongs to the tool; an authenticated empty catalog is valid here.
            await api.ValidateModelKeyAsync(key, ct).ConfigureAwait(false);
            return key;
        });

    public async Task<IReadOnlyList<string>> GetModelsAsync(long keyId, ModelProtocol protocol, CancellationToken ct = default) =>
        (await SelectModelKeyAsync(keyId, protocol, ct).ConfigureAwait(false)).Models;

    public Task<SelectedModelKey> SelectModelKeyAsync(long keyId, ModelProtocol protocol, CancellationToken ct = default)
    {
        if (!Enum.IsDefined(protocol)) throw new AccountException(AccountErrorCode.InvalidKeySelection);
        return VerifySelectedKeyAsync(keyId, ct, async (context, key, order) =>
        {
            var models = await api.ReadModelsAsync(key, protocol, () => Check(context, ct), ct).ConfigureAwait(false);
            // Keep only a digest in the selection; read the checked credential from CredMan on confirmation.
            var digest = SHA256.HashData(Encoding.ASCII.GetBytes(key));
            return new SelectedModelKey(models, token =>
            {
                lock (gate)
                {
                    ct.ThrowIfCancellationRequested();
                    CheckModelSelection(context, order, token);
                    var cached = Storage(() => secretStore.Read(ModelKeyName(context.Session, keyId)));
                    if (cached is null || !CryptographicOperations.FixedTimeEquals(digest, SHA256.HashData(Encoding.ASCII.GetBytes(cached))))
                        throw new AccountException(AccountErrorCode.InvalidKeySelection);
                    return cached;
                }
            });
        });
    }

    private async Task<T> VerifySelectedKeyAsync<T>(long keyId, CancellationToken ct, Func<Context, string, long, Task<T>> verify)
    {
        if (keyId <= 0) throw new AccountException(AccountErrorCode.InvalidKeySelection);
        Context context;
        long order;
        lock (gate)
        {
            context = Begin(ct);
            order = ++context.Session.ModelOrder;
        }
        var name = ModelKeyName(context.Session, keyId);
        try
        {
            var key = await ReadAccountAsync(context, token => api.RevealKeyAsync(context.Session.Pat, keyId, token), ct).ConfigureAwait(false);
            CheckModelSelection(context, order, ct);
            var value = await verify(context, key, order).ConfigureAwait(false);
            lock (gate)
            {
                CheckModelSelection(context, order, ct);
                Storage(() => secretStore.Write(name, key));
                if (!string.Equals(Storage(() => secretStore.Read(name)), key, StringComparison.Ordinal))
                    throw new AccountException(AccountErrorCode.LocalStorage);
                return value;
            }
        }
        catch (AccountException error) when (!error.RequiresReconnect && error.Code != AccountErrorCode.ScopeDenied)
        {
            lock (gate)
            {
                // A refusal invalidates even an earlier verified selection of this key. Never use disk as a fallback.
                Check(context, ct);
                if (error.Code == AccountErrorCode.ModelKeyRejected || context.Session.ModelOrder == order)
                {
                    context.Session.ModelOrder++;
                    Storage(() => secretStore.Delete(name));
                }
                throw;
            }
        }
    }

    private void CheckModelSelection(Context context, long order, CancellationToken ct)
    {
        lock (gate)
        {
            Check(context, ct);
            if (context.Session.ModelOrder != order) throw new OperationCanceledException();
        }
    }

    public Task<UsageReport> GetOverviewAsync(CancellationToken ct = default) => ReadUsageAsync(UsageRange.Last7Days, null, ct);

    public Task<UsageReport> GetUsageAsync(UsageRange range, CancellationToken ct = default) =>
        GetUsageAsync(range, UsageCalendarSpan.Month, ct);

    public Task<UsageReport> GetUsageAsync(UsageRange range, UsageCalendarSpan span, CancellationToken ct = default) =>
        ReadUsageAsync(range, span, ct);

    private async Task<UsageReport> ReadUsageAsync(UsageRange range, UsageCalendarSpan? span, CancellationToken ct)
    {
        Context context;
        UsageCache.Key key;
        long order;
        int usageEpoch;
        decimal? rate;
        var now = clock.GetUtcNow().ToUnixTimeSeconds();
        var requested = UsageTime.ForRange(range, now);
        lock (gate)
        {
            try { context = Begin(ct); }
            catch (AccountException e) when (e.RequiresReconnect) { throw new UsageException(UsageErrorCode.Unauthorized); }
            key = new UsageCache.Key(context.Session.Snapshot.Id, context.Session.CredentialId, range, span);
            order = ++usageOrder;
            usageEpoch = context.Session.UsageEpoch;
            rate = context.Session.Snapshot.QuotaPerUsd;
        }
        UsageFetch result;
        try
        {
            result = await usage.FetchAsync(key.AccountId, context.Session.Pat, range, span, now,
                rate, CheckUsage, ct).ConfigureAwait(false);
            now = result.Report.UpdatedAt.ToUnixTimeSeconds();
            requested = new UsageWindow(result.Report.StartTimestamp, result.Report.EndTimestamp);
        }
        catch (UsageException e)
        {
            lock (gate)
            {
                CheckUsage();
                if (e.RequiresReconnect) Invalidate(context, ct);
                else if (e.Code == UsageErrorCode.Forbidden)
                {
                    context.Session.UsageEpoch++;
                    cache.Purge(key.AccountId, key.CredentialId);
                }
                else if (e.Code is UsageErrorCode.Unavailable or UsageErrorCode.LimitExceeded &&
                    cache.Read(key, requested, now, rate) is UsageReport stale)
                    return stale;
                throw;
            }
        }
        lock (gate)
        {
            CheckUsage();
            if (result.StatDenied)
            {
                context.Session.UsageEpoch++;
                cache.Purge(key.AccountId, key.CredentialId);
            }
            else if (cache.Read(key, requested, now, rate) is { } cached)
            {
                if (!result.ExplicitCoverage && !HasUsage(result.Report) && HasUsage(cached)) return cached;
                if (span is null && !CompleteCost(result.Report) && CompleteCost(cached) && cached.Cost is decimal cachedCost &&
                    (result.Report.Cost ?? 0) <= cachedCost) return cached;
            }
            cache.Write(key, result.Report, rate, order);
            return result.Report;
        }

        void CheckUsage()
        {
            lock (gate)
            {
                try { Check(context, ct); }
                catch (AccountException error) when (error.RequiresReconnect)
                {
                    throw new UsageException(UsageErrorCode.Unauthorized);
                }
                if (context.Session.UsageEpoch != usageEpoch) throw new OperationCanceledException();
            }
        }
    }

    private static bool CompleteCost(UsageReport report) => report.CostScope is UsageMeasurementScope.Window or UsageMeasurementScope.ConsumptionLogs;

    private static bool HasUsage(UsageReport report) => report.Calls is not null || report.Tokens is not null || report.Cost is not null ||
        report.CacheRate is not null || report.Models.Count > 0 || report.Daily.Any(day => day.Calls is not null) ||
        report.Calendar.Any(day => day.Calls is not null);

    private Context Begin(CancellationToken ct)
    {
        lock (gate)
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            ct.ThrowIfCancellationRequested();
            if (login is not null) throw new OperationCanceledException();
            if (session is null) throw new AccountException(AccountErrorCode.NotConnected);
            var context = new Context(session, generation);
            Check(context, ct);
            return context;
        }
    }

    private async Task<T> ReadAccountAsync<T>(Context context, Func<CancellationToken, Task<T>> operation, CancellationToken ct)
    {
        Check(context, ct);
        T result;
        try { result = await operation(ct).ConfigureAwait(false); }
        catch (AccountException e)
        {
            Check(context, ct);
            if (e.RequiresReconnect) Invalidate(context, ct);
            else if (e.Code == AccountErrorCode.ScopeDenied)
            {
                lock (gate)
                {
                    Check(context, ct);
                    context.Session.ModelOrder++;
                    DeleteModelKeys(saved!);
                }
            }
            throw;
        }
        Check(context, ct);
        return result;
    }

    private void CheckAttempt(long attempt, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        lock (gate) if (generation != attempt) throw new OperationCanceledException();
    }

    private void Check(Context context, CancellationToken ct)
    {
        lock (gate)
        {
            CheckAttempt(context.Generation, ct);
            if (!ReferenceEquals(session, context.Session)) throw new OperationCanceledException();
            if (context.Session.Invalid) throw new AccountException(AccountErrorCode.InvalidPat);
            if (context.Session.Snapshot.ExpiresAt <= clock.GetUtcNow())
            {
                context.Session.StopWorkKeyDisplay();
                DeleteModelKeys(saved!);
                throw new AccountException(AccountErrorCode.InvalidPat);
            }
        }
    }

    private void Invalidate(Context context, CancellationToken ct)
    {
        lock (gate)
        {
            Check(context, ct);
            context.Session.Invalid = true;
            context.Session.StopWorkKeyDisplay();
            cache.Purge(context.Session.Snapshot.Id, context.Session.CredentialId);
            if (saved is AccountState previous)
            {
                var rejected = previous with { Rejected = true };
                saved = rejected;
                try { Storage(() => AccountFiles.Write(snapshotPath, rejected)); }
                catch (AccountException) { }
                TryDeleteSecret(previous);
                DeleteModelKeys(rejected);
            }
        }
    }

    private AccountState? ReadState() => Storage(() =>
    {
        var state = AccountFiles.Read<AccountState>(snapshotPath, 65_536);
        if (state is not null && (state.Snapshot is not { Id: > 0 } || state.CredentialId == Guid.Empty ||
            string.IsNullOrWhiteSpace(state.Snapshot.Name) || state.Snapshot.ExpiresAt == default || state.Snapshot.QuotaPerUsd is <= 0))
            throw new JsonException();
        return state;
    });

    private static string SecretName(AccountState state) => $"account/pat/{state.Snapshot.Id.ToString(CultureInfo.InvariantCulture)}/{state.CredentialId:D}";

    private static string ModelKeyPrefix(long accountId, Guid credentialId) =>
        FormattableString.Invariant($"account/model/{accountId}/{credentialId:D}/");

    private static string ModelKeyName(Session session, long keyId) =>
        ModelKeyPrefix(session.Snapshot.Id, session.CredentialId) + keyId.ToString(CultureInfo.InvariantCulture);

    private void DeleteModelKeys(AccountState state) =>
        Storage(() => secretStore.DeletePrefix(ModelKeyPrefix(state.Snapshot.Id, state.CredentialId)));

    private void TryDeleteSecret(AccountState state)
    {
        try { Storage(() => secretStore.Delete(SecretName(state))); }
        catch (AccountException) { }
    }

    private static T Storage<T>(Func<T> operation)
    {
        try { return operation(); }
        catch (Exception e) when (e is not (OutOfMemoryException or OperationCanceledException))
        {
            throw new AccountException(AccountErrorCode.LocalStorage);
        }
    }

    private static void Storage(Action operation) => Storage(() => { operation(); return true; });

    private CancellationTokenSource? DetachLogin()
    {
        var pending = login;
        login = null;
        if (pending is not null) generation++;
        return pending;
    }

    private static void Cancel(CancellationTokenSource? source)
    {
        try { source?.Cancel(); }
        catch (ObjectDisposedException) { }
    }

    public void Dispose()
    {
        CancellationTokenSource? pending;
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            pending = DetachLogin();
            generation++;
            session?.StopWorkKeyDisplay();
            session = null;
        }
        Cancel(pending);
        http.Dispose();
    }

    private sealed class Session(AccountSnapshot snapshot, Guid credentialId, string pat)
    {
        internal AccountSnapshot Snapshot { get; set; } = snapshot;
        internal Guid CredentialId { get; } = credentialId;
        internal string Pat { get; } = pat;
        internal bool Invalid { get; set; }
        internal int UsageEpoch { get; set; }
        internal long ModelOrder { get; set; }
        internal long WorkKeyOrder { get; set; }
        private CancellationTokenSource? workKeyDisplay;

        internal CancellationToken StartWorkKeyDisplay()
        {
            workKeyDisplay = new();
            return workKeyDisplay.Token;
        }

        internal void StopWorkKeyDisplay()
        {
            if (workKeyDisplay is not { } source) return;
            workKeyDisplay = null;
            // Signal cancellation immediately. Dispatch callbacks outside the session lock.
            _ = StopAsync(source);

            static async Task StopAsync(CancellationTokenSource canceled)
            {
                using (canceled) await canceled.CancelAsync().ConfigureAwait(false);
            }
        }
    }

    private readonly record struct Context(Session Session, long Generation);
    private sealed record AccountState(AccountSnapshot Snapshot, Guid CredentialId, bool Rejected = false);
}
