using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BeeBridge.Platform;

/// <summary>A byte-for-byte edit. Null represents an absent file.</summary>
public sealed record RouteFileEdit(string Path, byte[]? Expected, byte[]? Desired)
{
    internal RouteTransaction.Snapshot? ExpectedSnapshot { get; init; }
}

/// <summary>The files or preview differ from the authenticated transaction state.</summary>
public sealed class RouteConflictException : IOException
{
    internal RouteConflictException(string message = "配置已发生变化，请刷新并重新预览。") : base(message) { }
}

/// <summary>A recoverable multi-file transaction backed by a per-user encrypted journal.</summary>
[SupportedOSPlatform("windows")]
public sealed class RouteTransaction
{
    // Schema 1 publications could acquire an extra SE_DACL_AUTO_INHERITED bit on Windows.
    private const int LegacySchema = 1;
    private const int Schema = 2;
    private const int MaximumEdits = 32;
    private const int MaximumRecoveryEdits = 2 * MaximumEdits;
    private const int MaximumFile = 8 * 1024 * 1024;
    private const int MaximumJournal = 96 * 1024 * 1024;
    private const long MaximumJournalPayload = 64L * 1024 * 1024;
    private const string JournalExtension = ".journal";
    private const string JournalStage = ".beebridge-journal.stage";
    private const string PendingConflict = "上次配置操作尚未完成，请先预览恢复。";
    private static readonly StringComparer Paths = StringComparer.OrdinalIgnoreCase;
    private static readonly UTF8Encoding ScopeEncoding = new(false, true);
    private readonly string root;
    private readonly Action<RouteCheckpoint, int>? checkpoint;

    internal delegate bool MergeRestore(string path, byte[]? baseline, byte[]? applied, byte[]? current, out byte[]? restored);

    public RouteTransaction(string root) : this(root, null) { }

    internal RouteTransaction(string root, Action<RouteCheckpoint, int>? checkpoint)
    {
        this.root = WindowsRouteFiles.Normalize(root);
        this.checkpoint = checkpoint;
    }

    internal Snapshot ReadConfigSnapshot(string path)
    {
        using var files = new WindowsRouteFiles(root, createRoot: false);
        return ReadTarget(files, WindowsRouteFiles.Normalize(path));
    }

    internal void CreateConfigDirectory(string directory)
    {
        using var files = new WindowsRouteFiles(root, createRoot: true);
        files.CreateConfigDirectory(WindowsRouteFiles.Normalize(directory));
    }

    internal Snapshot InspectTarget(string path)
    {
        using var files = new WindowsRouteFiles(root, createRoot: false);
        return ReadTarget(files, TargetPath(path));
    }

    public void Apply(string scope, IReadOnlyList<RouteFileEdit> edits) => Apply(scope, edits, merge: null);

    internal void Apply(string scope, IReadOnlyList<RouteFileEdit> edits, MergeRestore? merge)
    {
        string name = JournalName(scope);
        var requested = NormalizeEdits(edits, MaximumEdits);
        using var files = new WindowsRouteFiles(root, createRoot: true);
        var state = Load(files, name, scope);
        if (state.Journal.Pending is not null)
            throw new RouteConflictException(PendingConflict);
        RejectOverlappingScopes(files, name, requested);

        var next = new List<Change>(state.Journal.Active);
        var observed = Observe(files, state.Journal.Active).ToDictionary(pair => pair.Change.Path, pair => pair.File, Paths);
        bool legacy = state.Journal.Schema == LegacySchema;
        for (int i = 0; i < next.Count; i++)
        {
            var change = next[i];
            var current = observed[change.Path];
            if (current.Parent == change.Parent && SameVersion(current.Version, change.After, legacy)) continue;
            if (merge is null || !requested.Any(edit => Paths.Equals(edit.Path, change.Path))) throw new RouteConflictException();
            bool createdCodexConfig = change.WasCreated && CodexRouteManager.IsRoutePath(scope, change.Path);
            if (!TryMergeVersion(files, current, change, change.Before, legacy, createdCodexConfig, merge, out var baseline))
                throw new RouteConflictException();
            // A replacement must keep the current unmanaged settings in its recovery baseline.
            next[i] = change with { Before = baseline, After = current.Version, CreatedByBeeBridge = createdCodexConfig };
        }
        var plan = new List<Change>(requested.Count);
        foreach (var edit in requested)
        {
            if (!observed.TryGetValue(edit.Path, out var current))
                observed.Add(edit.Path, current = ReadTarget(files, edit.Path));
            if (edit.ExpectedSnapshot is { } reviewed) WindowsRouteFiles.Match(current, reviewed);
            if (!Equal(current.Version.Bytes, edit.Expected)) throw new RouteConflictException();
            var desired = new FileVersion(edit.Desired, edit.Desired is null ? null : current.Version.Security ?? files.PrivateSecurity);
            if (SameVersion(current.Version, desired)) continue;
            var entry = new Change(edit.Path, current.Parent, current.Version, desired);
            plan.Add(entry);
            int index = next.FindIndex(change => Paths.Equals(change.Path, edit.Path));
            if (index < 0) next.Add(entry);
            else next[index] = entry with { Before = next[index].Before, CreatedByBeeBridge = next[index].CreatedByBeeBridge };
        }
        next.RemoveAll(change => SameVersion(change.Before, change.After));
        Commit(files, name, state, [.. plan], [.. next], observed);
    }

    public IReadOnlyList<RouteFileEdit> PreviewRestore(string scope) => PreviewRestore(scope, merge: null);

    internal IReadOnlyList<RouteFileEdit> PreviewRestore(string scope, MergeRestore? merge, bool requireSettled = false)
    {
        string name = JournalName(scope);
        using var files = new WindowsRouteFiles(root, createRoot: false);
        var journal = Load(files, name, scope).Journal;
        if (requireSettled && journal.Pending is not null) throw new RouteConflictException(PendingConflict);
        var (plan, observed) = PlanRestore(files, journal, merge);
        return Array.AsReadOnly(plan.Select(change => new RouteFileEdit(
            change.Path, change.Before.Bytes?.ToArray(), change.After.Bytes?.ToArray())
        {
            ExpectedSnapshot = merge is null ? null : observed[change.Path]
        }).ToArray());
    }

    public void Restore(string scope, IReadOnlyList<RouteFileEdit> edits) => Restore(scope, edits, merge: null);

    internal void Restore(string scope, IReadOnlyList<RouteFileEdit> edits, MergeRestore? merge)
    {
        string name = JournalName(scope);
        var requested = NormalizeEdits(edits, MaximumRecoveryEdits).ToDictionary(edit => edit.Path, Paths);
        using var files = new WindowsRouteFiles(root, createRoot: false);
        var state = Load(files, name, scope);
        var (plan, observed) = PlanRestore(files, state.Journal, merge);
        if (plan.Length != requested.Count || plan.Any(change => !requested.TryGetValue(change.Path, out var edit) ||
            !Equal(change.Before.Bytes, edit.Expected) || !Equal(change.After.Bytes, edit.Desired)))
            throw new RouteConflictException("恢复预览已失效，请重新预览。");
        foreach (var edit in requested.Values)
            if (edit.ExpectedSnapshot is { } reviewed) WindowsRouteFiles.Match(observed[edit.Path], reviewed);
        Commit(files, name, state, plan, [], observed, restoring: true);
    }

    /// <summary>Includes interrupted routes that still require recovery or could still reference a helper.</summary>
    public IReadOnlyList<string> ActiveScopes()
    {
        using var files = new WindowsRouteFiles(root, createRoot: false);
        var result = new List<string>();
        foreach (string name in files.JournalNames())
        {
            var state = Load(files, name);
            if (state.Journal.Active.Length != 0 || state.Journal.Pending is not null) result.Add(state.Journal.Scope);
        }
        result.Sort(StringComparer.Ordinal);
        return result.AsReadOnly();
    }

    private (Change[] Edits, Dictionary<string, Snapshot> Observed) PlanRestore(
        WindowsRouteFiles files, Journal journal, MergeRestore? merge)
    {
        var active = journal.Active.ToDictionary(change => change.Path, Paths);
        var pending = journal.Pending?.Edits.ToDictionary(change => change.Path, Paths);
        var paths = journal.Pending is { Restoring: true } restore
            ? restore.Edits.Select(change => change.Path)
            : journal.Active.Select(change => change.Path)
                .Concat(journal.Pending?.Edits.Select(change => change.Path) ?? []).Distinct(Paths).Reverse();
        var edits = new List<Change>();
        var observed = new Dictionary<string, Snapshot>(Paths);
        bool legacy = journal.Schema == LegacySchema;
        foreach (string path in paths)
        {
            var current = ReadTarget(files, path);
            observed.Add(path, current);
            active.TryGetValue(path, out var original);
            Change? incomplete = pending?.GetValueOrDefault(path);
            var recorded = incomplete ?? original!;
            // An interrupted restore's Before describes the live file, not its creation.
            bool wasCreated = original?.WasCreated ?? (journal.Pending?.Restoring == true ? recorded.CreatedByBeeBridge : recorded.WasCreated);
            bool createdCodexConfig = merge is not null && wasCreated && CodexRouteManager.IsRoutePath(journal.Scope, path);
            // A pending restore already records its destination, including the baseline of a partial first apply.
            var baseline = journal.Pending?.Restoring == true ? recorded.After : original?.Before ?? recorded.Before;
            bool exact = SameVersion(current.Version, recorded.After, legacy) ||
                incomplete is not null && SameVersion(current.Version, incomplete.Before, legacy);
            if (current.Parent != recorded.Parent)
                throw new RouteConflictException("配置目录已被替换，请核对配置位置。恢复记录仍保留。");
            if (!exact &&
                (merge is null || !TryMergeRecovery(files, current, journal.Pending, original, recorded, legacy, createdCodexConfig, merge, out baseline)))
            {
                if (merge is not null && current.Version.Bytes is not null &&
                    !MatchesMergeSecurity(files, current.Version, recorded.After, legacy, createdCodexConfig))
                    throw new RouteConflictException("配置文件的所有者或访问权限已变更。请核对文件权限后重试，恢复记录仍保留。");
                throw new RouteConflictException("配置与恢复记录冲突，恢复记录仍保留。");
            }
            edits.Add(new(path, recorded.Parent, current.Version, baseline, createdCodexConfig));
        }
        return ([.. edits], observed);
    }

    private static bool TryMergeRecovery(WindowsRouteFiles files, Snapshot current, Pending? pending, Change? active,
        Change recorded, bool legacy, bool createdCodexConfig, MergeRestore merge, out FileVersion baseline)
    {
        if (pending?.Restoring == true)
            return TryMergeVersion(files, current, recorded with { After = recorded.Before }, recorded.After,
                legacy, createdCodexConfig, merge, out baseline);

        var next = pending?.Next.FirstOrDefault(change => Paths.Equals(change.Path, recorded.Path));
        var destination = next?.Before ?? active?.Before ?? recorded.Before;
        // Before publication, the previous binding uses the file and ACL observed while preparing the rotation.
        return TryMergeVersion(files, current, recorded, destination, legacy, createdCodexConfig, merge, out baseline) ||
            active is not null && pending is not null && TryMergeVersion(files, current, recorded with { After = recorded.Before },
                destination, legacy, createdCodexConfig, merge, out baseline);
    }

    private static bool MatchesMergeSecurity(WindowsRouteFiles files, FileVersion current, FileVersion recorded,
        bool legacy, bool createdCodexConfig) =>
        WindowsRouteFiles.SameSecurity(current.Security, recorded.Security, legacy) ||
        createdCodexConfig && files.CanAdoptCreatedCodexSecurity(current.Security, recorded.Security, legacy);

    private static bool TryMergeVersion(WindowsRouteFiles files, Snapshot current, Change applied, FileVersion baseline,
        bool legacy, bool createdCodexConfig, MergeRestore merge, out FileVersion restored)
    {
        restored = baseline;
        if (current.Parent != applied.Parent ||
            !MatchesMergeSecurity(files, current.Version, applied.After, legacy, createdCodexConfig) ||
            !merge(applied.Path, baseline.Bytes, applied.After.Bytes, current.Version.Bytes, out var merged))
            return false;
        var security = WindowsRouteFiles.SameSecurity(current.Version.Security, applied.After.Security, legacy)
            ? baseline.Security ?? current.Version.Security : current.Version.Security;
        restored = new(merged, merged is null ? null : security);
        return true;
    }

    private void Commit(WindowsRouteFiles files, string name, JournalState state, Change[] edits, Change[] next,
        Dictionary<string, Snapshot> observed, bool restoring = false)
    {
        var writes = edits.Where(change => !SameVersion(change.Before, change.After)).ToArray();
        if (writes.Length == 0 && state.Journal.Pending is null && state.Journal.Active.Length == next.Length) return;
        if (next.Length > MaximumEdits || writes.Length > MaximumRecoveryEdits)
            throw new ArgumentException("一次配置操作包含过多文件。");
        foreach (var (path, snapshot) in observed) files.Compare(path, snapshot, MaximumFile);
        if (state.Journal.Pending is { } interrupted) CleanStages(files, interrupted);
        var transition = new Pending(Guid.NewGuid(), restoring, restoring ? edits : writes, next);
        var prepared = Save(files, name, state, state.Journal with { Pending = transition });
        checkpoint?.Invoke(RouteCheckpoint.Prepared, -1);
        var published = new Dictionary<string, Snapshot>(Paths);
        for (int i = 0; i < transition.Edits.Length; i++)
        {
            var change = transition.Edits[i];
            if (SameVersion(change.Before, change.After)) continue;
            published.Add(change.Path, files.Publish(change.Path, observed[change.Path], change.After, StageName(transition.Id, i),
                MaximumFile, () => checkpoint?.Invoke(RouteCheckpoint.Staged, i),
                () => checkpoint?.Invoke(RouteCheckpoint.Published, i)));
            checkpoint?.Invoke(RouteCheckpoint.Verified, i);
        }
        checkpoint?.Invoke(RouteCheckpoint.BeforeFinalize, -1);
        // Recheck the complete set before making the new journal state authoritative.
        foreach (var (path, snapshot) in observed)
            files.Compare(path, published.GetValueOrDefault(path, snapshot), MaximumFile);
        Save(files, name, prepared, state.Journal with { Active = next, Pending = null });
    }

    private JournalState Load(WindowsRouteFiles files, string name, string? scope = null)
    {
        string path = Path.Combine(root, name);
        var snapshot = files.Read(path, MaximumJournal, isJournal: true);
        if (snapshot.Version.Bytes is null)
        {
            if (scope is null) throw new IOException("配置恢复记录已发生变化。");
            return new(new(Schema, scope, [], null), snapshot);
        }
        var journal = Decode(name, snapshot.Version.Bytes);
        if (journal.Pending is null) return new(journal, snapshot);
        Pending pending = journal.Pending;
        bool before = true, after = true;
        bool legacy = journal.Schema == LegacySchema;
        try
        {
            foreach (var (change, current) in Observe(files, pending.Edits))
            {
                before &= current.Parent == change.Parent && SameVersion(current.Version, change.Before, legacy);
                // Finalizing a restore requires the exact destination, even for an earlier journal.
                after &= current.Parent == change.Parent && SameVersion(current.Version, change.After, legacy && !pending.Restoring);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        {
            // An unavailable configuration must remain visible to uninstall and credential cleanup.
            return new(journal, snapshot);
        }
        // A restore may itself be recovering a partially published apply. Keep its intent until all files are restored.
        if (!after && (!before || pending.Restoring)) return new(journal, snapshot);
        CleanStages(files, pending);
        // An empty write set is a metadata-only recovery/restore and may be finalized directly.
        return Save(files, name, new(journal, snapshot), journal with { Active = after ? pending.Next : journal.Active, Pending = null });
    }

    private void RejectOverlappingScopes(WindowsRouteFiles files, string name, IReadOnlyList<RouteFileEdit> edits)
    {
        var paths = edits.Select(edit => edit.Path).ToHashSet(Paths);
        foreach (string other in files.JournalNames())
        {
            if (Paths.Equals(name, other)) continue;
            var journal = Load(files, other).Journal;
            if (journal.Active.Any(change => paths.Contains(change.Path)) ||
                journal.Pending?.Edits.Any(change => paths.Contains(change.Path)) == true)
                throw new RouteConflictException("此配置文件已由另一个蜂桥配置范围管理。");
        }
    }

    private void CleanStages(WindowsRouteFiles files, Pending pending)
    {
        for (int i = 0; i < pending.Edits.Length; i++)
        {
            var change = pending.Edits[i];
            if (change.After.Bytes is not null) files.CleanStage(change.Path, change.Parent, StageName(pending.Id, i));
        }
    }

    private Snapshot ReadTarget(WindowsRouteFiles files, string path) => files.Read(path, MaximumFile);

    private IEnumerable<(Change Change, Snapshot File)> Observe(WindowsRouteFiles files, IEnumerable<Change> changes)
    {
        foreach (var change in changes) yield return (change, ReadTarget(files, change.Path));
    }

    private JournalState Save(WindowsRouteFiles files, string name, JournalState previous, Journal journal)
    {
        string path = Path.Combine(root, name);
        byte[]? protectedBytes = null;
        if (journal.Active.Length != 0 || journal.Pending is not null)
        {
            var entries = journal.Active.Concat(journal.Pending?.Edits ?? []).Concat(journal.Pending?.Next ?? []);
            if (entries.Sum(change => VersionSize(change.Before) + VersionSize(change.After)) > MaximumJournalPayload)
                throw new IOException("配置恢复记录超过大小限制。");
            byte[] serialized = JsonSerializer.SerializeToUtf8Bytes(journal);
            try
            {
                if (serialized.Length >= MaximumJournal) throw new IOException("配置恢复记录超过大小限制。");
                protectedBytes = RouteDpapi.Protect(serialized, JournalContext(name));
                if (protectedBytes.Length > MaximumJournal) throw new IOException("配置恢复记录超过大小限制。");
            }
            finally { CryptographicOperations.ZeroMemory(serialized); }
        }
        var desired = new FileVersion(protectedBytes, protectedBytes is null ? null : files.PrivateSecurity);
        files.CleanJournalStage(JournalStage);
        var readback = files.Publish(path, previous.File, desired, JournalStage, MaximumJournal, isJournal: true);
        return new(journal, readback);
    }

    private Journal Decode(string name, byte[] protectedBytes)
    {
        byte[] serialized = RouteDpapi.Unprotect(protectedBytes, JournalContext(name));
        try
        {
            var journal = JsonSerializer.Deserialize<Journal>(serialized);
            if (journal is null || journal.Schema is not (Schema or LegacySchema) || !Paths.Equals(name, JournalName(journal.Scope)) ||
                !ValidChanges(journal.Active, MaximumEdits) || (journal.Pending is not null &&
                    (journal.Pending.Id == Guid.Empty || !ValidChanges(journal.Pending.Edits, MaximumRecoveryEdits) ||
                        !ValidChanges(journal.Pending.Next, MaximumEdits))))
                throw new IOException("配置恢复记录无效，请保留该记录。");
            return journal;
        }
        catch (Exception error) when (error is JsonException or ArgumentException)
        {
            throw new IOException("配置恢复记录无效，请保留该记录。");
        }
        finally { CryptographicOperations.ZeroMemory(serialized); }
    }

    private bool ValidChanges(Change[]? changes, int maximum)
    {
        if (changes is null || changes.Length > maximum) return false;
        var paths = new HashSet<string>(Paths);
        return changes.All(change => change is not null && ValidVersion(change.Before) && ValidVersion(change.After) &&
            Paths.Equals(change.Path, TargetPath(change.Path)) && paths.Add(change.Path));
    }

    private static long VersionSize(FileVersion version) => (version.Bytes?.LongLength ?? 0) + (version.Security?.LongLength ?? 0);

    private static bool ValidVersion(FileVersion? version) => version is not null && (version.Bytes is null
        ? version.Security is null : version.Bytes.Length <= MaximumFile && version.Security is { Length: > 0 and <= 65536 });

    private IReadOnlyList<RouteFileEdit> NormalizeEdits(IReadOnlyList<RouteFileEdit> edits, int maximum)
    {
        ArgumentNullException.ThrowIfNull(edits);
        if (edits.Count > maximum) throw new ArgumentException("一次配置操作包含过多文件。", nameof(edits));
        var normalized = new List<RouteFileEdit>(edits.Count);
        var paths = new HashSet<string>(Paths);
        foreach (var edit in edits)
        {
            if (edit is null) throw new ArgumentException("配置修改内容无效。", nameof(edits));
            string path = TargetPath(edit.Path);
            if (!paths.Add(path)) throw new ArgumentException("配置路径重复。", nameof(edits));
            if (edit.Expected?.Length > MaximumFile || edit.Desired?.Length > MaximumFile)
                throw new ArgumentException("配置文件超过大小限制。", nameof(edits));
            normalized.Add(edit with { Path = path, Expected = edit.Expected?.ToArray(), Desired = edit.Desired?.ToArray() });
        }
        return normalized;
    }

    private string TargetPath(string path)
    {
        string normalized = WindowsRouteFiles.Normalize(path);
        if (Paths.Equals(normalized, root) || normalized.StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) ||
            root.StartsWith(normalized + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) ||
            Path.GetFileName(normalized).StartsWith(".beebridge-", StringComparison.OrdinalIgnoreCase))
            throw new ArgumentException("配置路径与蜂桥恢复目录冲突。", nameof(path));
        return normalized;
    }

    private static string JournalName(string scope)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(scope);
        if (scope.Length > 512 || scope.Any(char.IsControl)) throw new ArgumentException("配置范围无效。", nameof(scope));
        try { return Convert.ToHexString(SHA256.HashData(ScopeEncoding.GetBytes(scope))) + JournalExtension; }
        catch (EncoderFallbackException) { throw new ArgumentException("配置范围无效。", nameof(scope)); }
    }

    private string JournalContext(string name) => Path.Combine(root, name).ToUpperInvariant();

    private static string StageName(Guid id, int index) => FormattableString.Invariant($".beebridge-{id:N}-{index}.stage");

    internal static bool Equal(byte[]? left, byte[]? right) => left is null ? right is null : right is not null && left.AsSpan().SequenceEqual(right);
    internal static bool SameVersion(FileVersion current, FileVersion expected, bool allowExtraAutoInherited = false) =>
        Equal(current.Bytes, expected.Bytes) && WindowsRouteFiles.SameSecurity(current.Security, expected.Security, allowExtraAutoInherited);

    internal sealed record FileVersion(byte[]? Bytes, byte[]? Security);
    internal readonly record struct FileId(uint Volume, ulong Index);
    internal sealed record Snapshot(FileId Parent, FileId? File, ulong WriteTime, uint Attributes, FileVersion Version);
    private sealed record Change(string Path, FileId Parent, FileVersion Before, FileVersion After,
        [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] bool CreatedByBeeBridge = false)
    {
        internal bool WasCreated => CreatedByBeeBridge || Before.Bytes is null;
    }
    private sealed record Pending(Guid Id, bool Restoring, Change[] Edits, Change[] Next);
    private sealed record Journal([property: JsonRequired] int Schema, [property: JsonRequired] string Scope,
        [property: JsonRequired] Change[] Active, [property: JsonRequired] Pending? Pending);
    private sealed record JournalState(Journal Journal, Snapshot File);
}

internal enum RouteCheckpoint { Prepared, Staged, Published, Verified, BeforeFinalize }
