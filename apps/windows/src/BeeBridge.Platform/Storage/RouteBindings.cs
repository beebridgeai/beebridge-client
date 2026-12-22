using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using BeeBridge.Core;

namespace BeeBridge.Platform;

public sealed record ToolWorkspaceBinding(long AccountId, string? KeyId, string Label, string? TenantId = null,
    string? MemberId = null, string? WorkUserId = null, string? TenantName = null, string? KeyVersion = null);

public sealed record ToolBindingStatus(ToolWorkspaceBinding Current, ToolWorkspaceBinding? Previous, DateTimeOffset WrittenAt);

internal static class RouteBindings
{
    private sealed record Receipt(string Scope, ToolWorkspaceBinding? Binding, Guid? PreviousId, string Fingerprint, DateTimeOffset WrittenAt);

    private static string Key(Guid id) => $"route/{id:D}";
    private static string Metadata(Guid id) => $"route-meta/{id:D}";

    internal static void Write(ISecretStore vault, string scope, Guid id, string key, ToolWorkspaceBinding? binding, Guid? previous)
    {
        if (binding is { KeyId: null }) throw new ArgumentException("本机工具绑定缺少已核验的 Key。", nameof(binding));
        vault.Write(Key(id), key);
        if (!string.Equals(vault.Read(Key(id)), key, StringComparison.Ordinal))
            throw new IOException("无法核对已保存的本机工具凭据。");
        if (binding is null && previous is null) return;
        var receipt = JsonSerializer.Serialize(new Receipt(scope, binding, previous, Fingerprint(key), DateTimeOffset.UtcNow));
        vault.Write(Metadata(id), receipt);
        if (!string.Equals(vault.Read(Metadata(id)), receipt, StringComparison.Ordinal))
            throw new IOException("无法核对工具的工作空间记录。");
    }

    internal static ToolBindingStatus? Inspect(ISecretStore vault, string scope, Guid id)
    {
        var current = Read(vault, scope, id);
        if (current?.Binding is not { KeyId: not null } binding) return null;
        var previous = current.PreviousId is Guid previousId ? Read(vault, scope, previousId)?.Binding : null;
        return new(binding, previous, current.WrittenAt);
    }

    internal static bool HasPrevious(ISecretStore vault, string scope, Guid id) => Read(vault, scope, id)?.PreviousId is not null;

    internal static void Delete(ISecretStore vault, Guid id)
    {
        vault.Delete(Key(id));
        vault.Delete(Metadata(id));
    }

    internal static void DeleteChain(ISecretStore vault, string scope, Guid current)
    {
        var visited = new HashSet<Guid>();
        Guid? id = current;
        while (id is Guid candidate && visited.Add(candidate))
        {
            var previous = Read(vault, scope, candidate)?.PreviousId;
            Delete(vault, candidate);
            id = previous;
        }
    }

    private static Receipt? Read(ISecretStore vault, string scope, Guid id)
    {
        try
        {
            var json = vault.Read(Metadata(id));
            if (json is null || JsonSerializer.Deserialize<Receipt>(json) is not { } receipt || receipt.Scope != scope ||
                receipt.WrittenAt == default || vault.Read(Key(id)) is not string key || Fingerprint(key) != receipt.Fingerprint)
                return null;
            return receipt;
        }
        catch (JsonException) { return null; }
    }

    private static string Fingerprint(string key) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(key)));
}
