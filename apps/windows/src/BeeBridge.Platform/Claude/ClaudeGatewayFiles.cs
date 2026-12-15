using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace BeeBridge.Platform;

internal enum ClaudeLibraryLocation { Local, Roaming, PackagedLocal, PackagedRoaming }

internal sealed record ClaudeGatewaySupport(ClaudeDesktopInstallation Installation, ClaudeLibraryLocation LibraryLocation,
    bool AllowFirstRun = false);

internal sealed class ClaudeGatewayFiles(string localAppData, string roamingAppData)
{
    internal const string MetadataName = "_meta.json";
    private const int MaxMetadataBytes = 1024 * 1024;
    internal const string ClaudePackage = "Claude_pzs8sxrjxfjjc";
    private static readonly byte[] Bom = [0xef, 0xbb, 0xbf];
    private static readonly JsonSerializerOptions JsonOptions = new() { WriteIndented = true };
    private static readonly Regex SecretLike = new(@"(?:sk-|nap_)[A-Za-z0-9_-]{8,}", RegexOptions.CultureInvariant);

    public string Library(ClaudeLibraryLocation location) => Path.Combine(location switch
    {
        ClaudeLibraryLocation.Local => localAppData,
        ClaudeLibraryLocation.Roaming => roamingAppData,
        ClaudeLibraryLocation.PackagedLocal => Path.Combine(localAppData, "Packages", ClaudePackage, "LocalCache", "Local"),
        ClaudeLibraryLocation.PackagedRoaming => Path.Combine(localAppData, "Packages", ClaudePackage, "LocalCache", "Roaming"),
        _ => throw new ArgumentOutOfRangeException(nameof(location))
    }, "Claude-3p", "configLibrary");

    // https://claude.com/docs/third-party/claude-desktop/data-storage
    // Windows 10 can retain the virtualized MSIX directory across Desktop upgrades.
    internal ClaudeLibraryLocation? ResolveMsixLibrary(int build)
    {
        bool HasData(ClaudeLibraryLocation location) => Exists(Path.GetDirectoryName(Library(location))!);
        if (HasData(ClaudeLibraryLocation.Roaming) || HasData(ClaudeLibraryLocation.PackagedRoaming)) return null;
        bool local = HasData(ClaudeLibraryLocation.Local);
        if (HasData(ClaudeLibraryLocation.PackagedLocal))
            return local || build >= 22000 ? null : ClaudeLibraryLocation.PackagedLocal;
        if (local || build >= 19044) return ClaudeLibraryLocation.Local;
        return ClaudeLibraryLocation.PackagedLocal;
    }

    internal ClaudeProfileIndex IndexForApply(ClaudeGatewaySupport support)
    {
        var library = Library(support.LibraryLocation);
        string path = Path.Combine(library, MetadataName);
        if (!support.AllowFirstRun || Exists(path)) return ReadIndex(path);
        if (Exists(library) && Directory.EnumerateFileSystemEntries(library).Any()) throw InvalidIndex();
        return ParseIndex("""{"appliedId":"","entries":[]}"""u8.ToArray()) with { Bytes = null };
    }

    public void CheckExportPath(string path)
    {
        foreach (var location in Enum.GetValues<ClaudeLibraryLocation>())
        {
            var vendorDirectory = Path.GetDirectoryName(Library(location))!;
            if (path.StartsWith(vendorDirectory + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("请选择 Claude 配置目录以外的保存位置。");
        }
    }

    public static void SaveExport(string path, byte[] json)
    {
        if (!Path.IsPathFullyQualified(path) || !string.Equals(Path.GetExtension(path), ".json", StringComparison.OrdinalIgnoreCase) ||
            path.AsSpan(Path.GetPathRoot(path)!.Length).Contains(':'))
            throw new InvalidOperationException("请选择一个 JSON 文件的完整保存路径。");
        CheckParents(path);
        bool existing = TryAttributes(path, out var attributes);
        if (existing) CheckRegularFile(attributes);
        // A Windows file picker can return a newly created empty file. Preserve existing nonempty files.
        using var file = new FileStream(path, existing ? FileMode.Open : FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None);
        if (file.Length != 0)
        {
            if (Matches(file, json)) return;
            throw new IOException("该文件已有内容。请选择新的 JSON 文件名。");
        }
        file.Write(json);
        file.Flush(flushToDisk: true);
        file.Position = 0;
        if (!Matches(file, json)) throw new IOException("导入文件保存失败，请重新选择位置。");
    }

    public static byte[] CreateProfile(string? model, string? helperPath = null, Guid? binding = null)
    {
        ValidateModel(model);
        var json = new JsonObject
        {
            ["inferenceProvider"] = "gateway",
            ["inferenceCredentialKind"] = helperPath is null ? "static" : "helper-script",
            ["inferenceGatewayBaseUrl"] = ClaudeGatewayService.GatewayBaseUrl,
            ["inferenceGatewayAuthScheme"] = "x-api-key"
        };
        if (model is not null) json["inferenceModels"] = new JsonArray(new JsonObject { ["name"] = model });
        if (helperPath is not null)
        {
            json["inferenceCredentialHelper"] = helperPath;
            json["inferenceCredentialHelperArgs"] = new JsonArray("credential", "--id", binding!.Value.ToString("D"));
        }
        return JsonSerializer.SerializeToUtf8Bytes(json, JsonOptions);
    }

    public static void ValidateModel(string? model, string? selectedKey = null)
    {
        if (model is null) return;
        if (Encoding.UTF8.GetByteCount(model) is < 1 or > 256 || model != model.Trim() || model.Any(char.IsControl) ||
            SecretLike.IsMatch(model) || (!string.IsNullOrWhiteSpace(selectedKey) && ContainsKey(model, selectedKey)))
            throw new InvalidOperationException("请选择有效的 Claude 模型 ID。");
    }

    private static bool ContainsKey(string value, string selectedKey)
    {
        var key = selectedKey.Trim();
        return value.Contains(key, StringComparison.Ordinal) ||
            (key.StartsWith("sk-", StringComparison.Ordinal) && key.Length >= 11 && value.Contains(key[3..], StringComparison.Ordinal));
    }

    public static FileStream OpenExisting(string path)
    {
        CheckParents(path);
        CheckRegularFile(File.GetAttributes(path));
        return new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
    }

    public static bool Exists(string path) => TryAttributes(path, out _);

    public static bool Matches(FileStream file, byte[] expected)
    {
        if (file.Length != expected.Length) return false;
        byte[] current = new byte[expected.Length];
        file.ReadExactly(current);
        return current.AsSpan().SequenceEqual(expected);
    }

    public static ClaudeProfileIndex ReadIndex(string path)
    {
        using var file = OpenExisting(path);
        if (file.Length is < 2 or > MaxMetadataBytes) throw InvalidIndex();
        byte[] bytes = new byte[(int)file.Length];
        file.ReadExactly(bytes);
        return ParseIndex(bytes);
    }

    public static ClaudeProfileIndex ParseIndex(byte[] bytes)
    {
        try
        {
            bool hasBom = bytes.AsSpan().StartsWith(Bom);
            var memory = bytes.AsMemory(hasBom ? Bom.Length : 0);
            using var document = JsonDocument.Parse(memory);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object || HasDuplicateProperties(root) ||
                !root.TryGetProperty("entries", out var entries) || entries.ValueKind != JsonValueKind.Array ||
                !root.TryGetProperty("appliedId", out var applied) || applied.ValueKind != JsonValueKind.String)
                throw InvalidIndex();
            if (new[] { "hybridPointer", "enterpriseConfig" }.Any(name =>
                root.TryGetProperty(name, out var pointer) && pointer.ValueKind != JsonValueKind.Null))
                throw new InvalidOperationException("Claude 当前配置由企业控制台管理，请在 Claude 中查看。");
            var ids = new HashSet<string>(StringComparer.Ordinal);
            foreach (var entry in entries.EnumerateArray())
            {
                if (entry.ValueKind != JsonValueKind.Object || HasDuplicateProperties(entry) ||
                    !entry.TryGetProperty("name", out var name) || name.ValueKind != JsonValueKind.String ||
                    !entry.TryGetProperty("id", out var id) || id.ValueKind != JsonValueKind.String ||
                    !Guid.TryParseExact(id.GetString(), "D", out var guid) || id.GetString() != guid.ToString("D") ||
                    !ids.Add(guid.ToString("D")))
                    throw InvalidIndex();
            }
            string? appliedId = applied.GetString();
            if (appliedId == "") appliedId = null;
            if (appliedId is not null && !ids.Contains(appliedId)) throw InvalidIndex();
            return new ClaudeProfileIndex(bytes, JsonNode.Parse(memory.Span)!.AsObject(), appliedId, ids);
        }
        catch (JsonException) { throw InvalidIndex(); }
    }

    private static bool HasDuplicateProperties(JsonElement value)
    {
        var keys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        return value.EnumerateObject().Any(property => !keys.Add(property.Name));
    }

    internal sealed record ClaudeProfileIndex(byte[]? Bytes, JsonObject Document, string? AppliedId, HashSet<string> Ids)
    {
        public byte[] Adding(Guid id)
        {
            string name = id.ToString("D");
            if (Ids.Contains(name)) throw InvalidIndex();
            var updated = Document.DeepClone().AsObject();
            updated["entries"]!.AsArray().Add(new JsonObject { ["id"] = name, ["name"] = "BeeBridge" });
            updated["appliedId"] = name;
            var raw = JsonSerializer.SerializeToUtf8Bytes(updated, JsonOptions);
            return Bytes.AsSpan().StartsWith(Bom) ? [.. Bom, .. raw] : raw;
        }
    }

    private static void CheckParents(string path)
    {
        for (var parent = Directory.GetParent(path); parent is not null; parent = parent.Parent)
        {
            var attributes = File.GetAttributes(parent.FullName);
            if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != FileAttributes.Directory)
                throw new IOException("无法安全访问 Claude 配置路径。");
        }
    }

    private static void CheckRegularFile(FileAttributes attributes)
    {
        if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
            throw new IOException("无法安全访问 Claude 配置文件。");
    }

    private static bool TryAttributes(string path, out FileAttributes attributes)
    {
        try { attributes = File.GetAttributes(path); return true; }
        catch (FileNotFoundException) { attributes = default; return false; }
        catch (DirectoryNotFoundException) { attributes = default; return false; }
    }

    private static InvalidOperationException InvalidIndex() => new("无法识别 Claude 本机配置索引。请使用 Claude 的导入向导。");
}
