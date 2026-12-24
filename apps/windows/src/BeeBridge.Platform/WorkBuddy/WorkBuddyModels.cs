using System.Text;
using System.Text.Json;

namespace BeeBridge.Platform;

public sealed record WorkBuddyModel(string Id, bool Tools = false);
public sealed record WorkBuddyConfiguration(IReadOnlyList<WorkBuddyModel> Managed, IReadOnlySet<string> Unmanaged);

/// <summary>Replace the reviewed models as a group, preserving unowned JSON objects verbatim.</summary>
internal sealed class WorkBuddyModels
{
    internal const string Endpoint = "https://api.beeaicloud.com/v1/chat/completions";
    private readonly byte[] source;
    private readonly int start;
    private readonly List<(string Id, int From, int To, JsonElement Value)> items = [];

    internal WorkBuddyModels(byte[]? bytes)
    {
        source = bytes ?? "{\"models\":[]}"u8.ToArray();
        using var document = JsonDocument.Parse(source, new JsonDocumentOptions { AllowDuplicateProperties = false });
        var reader = new Utf8JsonReader(source);
        reader.Read();
        if (reader.TokenType == JsonTokenType.StartObject)
        {
            while (reader.Read() && reader.TokenType == JsonTokenType.PropertyName)
            {
                bool found = reader.ValueTextEquals("models");
                reader.Read();
                if (found) break;
                reader.Skip();
            }
        }
        if (reader.TokenType != JsonTokenType.StartArray) throw new JsonException();
        start = (int)reader.BytesConsumed;
        var ids = new HashSet<string>(StringComparer.Ordinal);
        while (reader.Read() && reader.TokenType != JsonTokenType.EndArray)
        {
            int from = (int)reader.TokenStartIndex;
            var value = JsonElement.ParseValue(ref reader);
            if (value.ValueKind != JsonValueKind.Object || !value.TryGetProperty("id", out var id) ||
                id.ValueKind != JsonValueKind.String || id.GetString() is not { Length: > 0 } name || !ids.Add(name))
                throw new JsonException();
            items.Add((name, from, (int)reader.BytesConsumed, value));
        }
    }

    internal IReadOnlyList<WorkBuddyModel> AddedTo(byte[]? original)
    {
        var before = new WorkBuddyModels(original);
        var ids = before.items.Select(item => item.Id).ToHashSet(StringComparer.Ordinal);
        var added = items.Where(item => !ids.Contains(item.Id)).ToArray();
        if (added.Length == 0 || items.Count != before.items.Count + added.Length ||
            added.Any(item => !item.Value.TryGetProperty("url", out var url) || url.ValueKind != JsonValueKind.String ||
                              url.GetString() != Endpoint)) throw new RouteConflictException();
        return added.Select(item => new WorkBuddyModel(item.Id,
            item.Value.TryGetProperty("supportsToolCall", out var tools) && tools.ValueKind == JsonValueKind.True)).ToArray();
    }

    internal HashSet<string> Unmanaged(IReadOnlyList<WorkBuddyModel> owned)
    {
        var ids = items.Select(item => item.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var model in owned)
            if (!ids.Remove(model.Id)) throw new RouteConflictException();
        return ids;
    }

    internal void Check(IReadOnlyList<WorkBuddyModel> owned, IReadOnlyList<WorkBuddyModel> models)
    {
        var unavailable = Unmanaged(owned);
        if (models.Count == 0) throw new RouteConflictException("请至少选择一个模型。");
        foreach (var model in models)
        {
            string id = model.Id;
            if (string.IsNullOrWhiteSpace(id) || id.Any(char.IsControl) || id.Any(char.IsWhiteSpace) ||
                Encoding.UTF8.GetByteCount(id) > 200) throw new RouteConflictException();
            if (!unavailable.Add(id))
                throw new RouteConflictException("WorkBuddy 已有同名模型，请重新选择。");
        }
    }

    internal byte[] Apply(IReadOnlyList<WorkBuddyModel> owned, IReadOnlyList<WorkBuddyModel> models, string key)
    {
        Check(owned, models);
        if (string.IsNullOrWhiteSpace(key) || models.Any(model => model.Id.Contains(key, StringComparison.Ordinal)))
            throw new RouteConflictException();
        return Replace(owned, models.Select(model => JsonSerializer.SerializeToUtf8Bytes(new
        {
            id = model.Id, name = "蜂桥", vendor = "Custom", url = Endpoint, apiKey = key,
            supportsToolCall = model.Tools, supportsImages = false, supportsReasoning = false
        })));
    }

    internal byte[] RemoveMatching(WorkBuddyModels applied, IReadOnlyList<WorkBuddyModel> owned)
    {
        var current = items.ToDictionary(item => item.Id, item => item.Value, StringComparer.Ordinal);
        var expected = applied.items.ToDictionary(item => item.Id, item => item.Value, StringComparer.Ordinal);
        foreach (var model in owned)
            if (!current.TryGetValue(model.Id, out var value) || !expected.TryGetValue(model.Id, out var original) ||
                !JsonElement.DeepEquals(value, original)) throw new RouteConflictException();
        return Replace(owned, []);
    }

    private byte[] Replace(IReadOnlyList<WorkBuddyModel> owned, IEnumerable<byte[]> entries)
    {
        var remove = owned.Select(model => model.Id).ToHashSet(StringComparer.Ordinal);
        using var result = new MemoryStream();
        result.Write(source.AsSpan(0, items.Count == 0 ? start : items[0].From));
        bool comma = false;
        for (int i = 0; i < items.Count; i++)
        {
            var item = items[i];
            if (remove.Contains(item.Id)) continue;
            if (comma) result.Write(source.AsSpan(items[i - 1].To, item.From - items[i - 1].To));
            result.Write(source.AsSpan(item.From, item.To - item.From));
            comma = true;
        }
        foreach (var entry in entries)
        {
            if (comma) result.WriteByte((byte)',');
            result.Write(entry);
            if (result.Length > 8 * 1024 * 1024) throw new RouteConflictException("模型文件过大，请减少所选模型数量。");
            comma = true;
        }
        result.Write(source.AsSpan(items.Count == 0 ? start : items[^1].To));
        return result.ToArray();
    }
}
