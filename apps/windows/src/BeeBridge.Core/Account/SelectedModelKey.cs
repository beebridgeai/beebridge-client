namespace BeeBridge.Core;

/// <summary>A single foreground selection verified by the account and model APIs.</summary>
public sealed class SelectedModelKey
{
    private Func<CancellationToken, string>? read;

    internal SelectedModelKey(IReadOnlyList<string> models, Func<CancellationToken, string> read)
    {
        Models = models;
        this.read = read;
    }

    public IReadOnlyList<string> Models { get; }

    /// <summary>Consume the selection once. A superseded, revoked, expired or changed selection cannot be used.</summary>
    public string TakeKey(CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        var consume = Interlocked.Exchange(ref read, null) ?? throw new AccountException(AccountErrorCode.InvalidKeySelection);
        return consume(ct);
    }
}
