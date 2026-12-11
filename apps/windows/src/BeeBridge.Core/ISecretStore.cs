namespace BeeBridge.Core;

/// <summary>Stores per-user secrets under opaque, application-relative names.</summary>
public interface ISecretStore
{
    string? Read(string name);
    void Write(string name, string value);
    void Delete(string name);

    /// <summary>Delete only model keys under account/model/{positive account ID}/{lowercase D grant UUID}/.
    /// Implementations must reject broader prefixes and report deletion failures. A missing prefix is already clean.</summary>
    void DeletePrefix(string prefix) => throw new NotSupportedException("此凭据库不支持按授权清理模型 Key。");
}
