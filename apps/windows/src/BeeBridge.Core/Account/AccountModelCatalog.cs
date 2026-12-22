using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace BeeBridge.Core;

internal sealed class AccountModelCatalog(Dictionary<string, HashSet<string>?> rows, Dictionary<string, AccountModelCatalog.Route>? routes)
{
    private static readonly HashSet<string> KnownTypes = new(StringComparer.Ordinal)
    {
        "openai", "openai-response", "openai-response-compact", "openai-alpha-search", "anthropic", "gemini",
        "jina-rerank", "image-generation", "embeddings", "openai-video"
    };

    internal Dictionary<string, HashSet<string>?> Rows { get; } = rows;
    private Dictionary<string, Route>? Routes { get; } = routes;

    internal static AccountModelCatalog Read(byte[] bytes, string? key)
    {
        try
        {
            var data = DesktopHttp.Wire<Wire>(bytes);
            if (data.Data is null || data.Success == false || (key is null && data.Success != true) ||
                data.Error.ValueKind is not (JsonValueKind.Null or JsonValueKind.Undefined)) throw new JsonException();
            if (data.SupportedEndpoint?.Values.Any(route => route is null || route.Method is null || route.Path is null) == true)
                throw new JsonException();
            var models = new Dictionary<string, HashSet<string>?>(StringComparer.Ordinal);
            var ambiguous = new HashSet<string>(StringComparer.Ordinal);
            foreach (var row in data.Data)
            {
                var name = key is null ? row?.ModelName : row?.Id;
                if (name is not { Length: > 0 } || Encoding.UTF8.GetByteCount(name) > 256 || name.Any(char.IsControl))
                    throw new JsonException();
                if (key is not null)
                {
                    var body = key[3..];
                    if (name.Contains(key, StringComparison.Ordinal) || name == body ||
                        (body.Length >= 8 && name.Contains(body, StringComparison.Ordinal))) throw new JsonException();
                }
                HashSet<string>? types = null;
                if (row!.SupportedEndpointTypes is { } declared)
                {
                    if (declared.Any(type => type is null)) throw new JsonException();
                    types = declared.ToHashSet(StringComparer.Ordinal);
                }
                if (models.TryAdd(name, types)) continue;
                if (key is null) ambiguous.Add(name);
                else if (types is not null)
                {
                    if (models[name] is { } previous) previous.IntersectWith(types);
                    else models[name] = types;
                }
            }
            foreach (var name in ambiguous) models.Remove(name);
            return new AccountModelCatalog(models, data.SupportedEndpoint);
        }
        catch (JsonException) { throw new AccountException(AccountErrorCode.InvalidResponse); }
    }

    internal IReadOnlyList<string> VerifiedModels(ModelProtocol protocol, AccountModelCatalog? pricing)
    {
        var (kind, path) = protocol switch
        {
            ModelProtocol.Responses => ("openai-response", "/v1/responses"),
            ModelProtocol.Messages => ("anthropic", "/v1/messages"),
            ModelProtocol.ChatCompletions => ("openai", "/v1/chat/completions"),
            _ => throw new ArgumentOutOfRangeException(nameof(protocol))
        };
        var expected = new Route("POST", path);
        var keyRoute = Routes?.GetValueOrDefault(kind);
        if (protocol == ModelProtocol.Responses && keyRoute is not null && keyRoute != expected)
            throw new AccountException(AccountErrorCode.NoResponsesModels);
        var verified = new List<string>();
        var pending = false;
        foreach (var (name, native) in Rows)
        {
            var types = native ?? pricing?.Rows.GetValueOrDefault(name);
            var declaredRoutes = native is null ? pricing?.Routes : Routes;
            if (types is not { Count: > 0 }) { pending = true; continue; }
            if (!types.Contains(kind))
            {
                pending |= types.Any(type => !KnownTypes.Contains(type) && declaredRoutes?.ContainsKey(type) != true);
                continue;
            }
            if (Routes is not null && keyRoute != expected || declaredRoutes is not null && declaredRoutes.GetValueOrDefault(kind) != expected)
            {
                if (protocol != ModelProtocol.Responses || declaredRoutes?.ContainsKey(kind) != true) pending = true;
                continue;
            }
            if (protocol == ModelProtocol.ChatCompletions &&
                types.Overlaps(["image-generation", "embeddings", "openai-video", "jina-rerank"])) continue;
            if (Encoding.UTF8.GetByteCount(name) <= 200 && !name.Any(char.IsWhiteSpace)) verified.Add(name);
        }
        if (verified.Count > 0) return verified.AsReadOnly();
        if (protocol == ModelProtocol.ChatCompletions)
            throw new AccountException(pending ? AccountErrorCode.ModelCompatibilityPending : AccountErrorCode.NoChatModels);
        // Valid older catalogs may omit endpoint declarations. Leave automatic selection to the tool.
        if (pending && (protocol == ModelProtocol.Responses || Rows.Values.Any(type => type is null))) return Array.Empty<string>();
        throw new AccountException(pending ? AccountErrorCode.ModelCompatibilityPending :
            protocol == ModelProtocol.Responses ? AccountErrorCode.NoResponsesModels : AccountErrorCode.NoMessagesModels);
    }

    private sealed record Wire(bool? Success, [property: JsonRequired] Model[]? Data,
        Dictionary<string, Route>? SupportedEndpoint, JsonElement Error);
    private sealed record Model(string? Id, string? ModelName, string[]? SupportedEndpointTypes);
    internal sealed record Route(string? Method, string? Path);
}
