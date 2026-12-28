using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace BeeBridge.Core;

public sealed record ClientRelease(string Tag, Version Version, string Channel, string Architecture,
    string Notes, long Size, string? Digest, bool SignedManifest)
{
    private const string Repository = "https://github.com/beebridgeai/beebridge-client/releases";
    public Uri Page => new($"{Repository}/tag/{Tag}");
    public string Installer => FileName(Channel, Version, Architecture);
    internal Uri Download(string name) => new($"{Repository}/download/{Tag}/{name}");
    public static string FileName(string channel, Version version, string arch) =>
        $"BeeBridge-{channel}-{version}-{arch}-Setup.exe";

    public static string? NativeArchitecture => RuntimeInformation.OSArchitecture switch
    {
        System.Runtime.InteropServices.Architecture.X64 => "x64",
        System.Runtime.InteropServices.Architecture.Arm64 => "arm64",
        _ => null
    };

    // Older previews use three components. The installed assembly always reports four.
    public static Version Normalize(Version version) =>
        new(version.Major, version.Minor, Math.Max(0, version.Build), Math.Max(0, version.Revision));

    public static ClientRelease? Latest(byte[] json, string channel, string architecture)
    {
        if (channel is not ("release" or "preview") || architecture is not ("x64" or "arm64")) return null;
        using var document = JsonDocument.Parse(json);
        ClientRelease? best = null;
        int sequence = 0;
        foreach (var item in document.RootElement.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object ||
                !item.TryGetProperty("draft", out var draft) || draft.ValueKind != JsonValueKind.False ||
                !item.TryGetProperty("prerelease", out var prerelease) ||
                prerelease.ValueKind != (channel == "preview" ? JsonValueKind.True : JsonValueKind.False) ||
                Text(item, "tag_name") is not { } tag ||
                !item.TryGetProperty("assets", out var assets) || assets.ValueKind != JsonValueKind.Array) continue;
            var match = Regex.Match(tag, @"\Awindows-v([0-9]{1,5}(?:\.[0-9]{1,5}){2,3})(?:-preview\.([1-9][0-9]{0,8}))?\z");
            if (!match.Success || match.Groups[2].Success != (channel == "preview") ||
                !Version.TryParse(match.Groups[1].Value, out var version) || version.ToString() != match.Groups[1].Value ||
                version.Major > 65535 || version.Minor > 65535 || version.Build > 65535 || version.Revision > 65535) continue;
            int revision = match.Groups[2].Success ? int.Parse(match.Groups[2].Value) : 0;
            if (best is not null && (Normalize(version) < Normalize(best.Version) ||
                (Normalize(version) == Normalize(best.Version) && revision <= sequence))) continue;

            JsonElement? Asset(string name, long limit)
            {
                var matches = assets.EnumerateArray().Where(a => a.ValueKind == JsonValueKind.Object &&
                    Text(a, "name") == name).Take(2).ToArray();
                return matches.Length == 1 && Text(matches[0], "state") == "uploaded" &&
                    matches[0].TryGetProperty("size", out var size) && size.ValueKind == JsonValueKind.Number &&
                    size.TryGetInt64(out long length) && length > 0 && length <= limit ? matches[0] : null;
            }

            if (Asset(FileName(channel, version, architecture), 512L << 20) is not { } installer) continue;
            string? digest = Text(installer, "digest");
            if (digest is not null && !Regex.IsMatch(digest, @"\Asha256:[0-9a-f]{64}\z")) continue;
            string notes = Text(item, "body") ?? "";
            best = new(tag, version, channel, architecture, notes[..Math.Min(notes.Length, 2000)],
                installer.GetProperty("size").GetInt64(), digest?[7..],
                Asset("SHA256SUMS", 1024) != null && Asset("SHA256SUMS.sig", 64)?.GetProperty("size").GetInt64() == 64);
            sequence = revision;
        }
        return best;

        static string? Text(JsonElement element, string key) =>
            element.TryGetProperty(key, out var field) && field.ValueKind == JsonValueKind.String ? field.GetString() : null;
    }
}

public sealed class UpdateSchedule
{
    public DateTimeOffset? LastAttempt { get; set; }
    public DateTimeOffset? RetryAfter { get; set; }
    public string? DeferredTag { get; set; }
    public DateTimeOffset? DeferredUntil { get; set; }

    public bool Due(DateTimeOffset now, bool manual) => !(RetryAfter > now) &&
        (LastAttempt is null || LastAttempt > now || now - LastAttempt >= TimeSpan.FromMinutes(manual ? 1 : 30));

    public bool Muted(string tag, DateTimeOffset now) => DeferredTag == tag && DeferredUntil > now;
}
