namespace BeeBridge.Core;

/// <summary>Stores per-user secrets under opaque, application-relative names.</summary>
public interface ISecretStore
{
    string? Read(string name);
    void Write(string name, string value);
    void Delete(string name);
}
