using System.Text;

namespace BeeBridge.Platform;

internal sealed class CodexRouteTomlEditor(CodexToml document)
{
    internal const string ActorHeader = "x-openai-actor-authorization";
    internal const string ActorValue = "local-image-extension";
    private static readonly string[] ProviderOptions = [
        "requires_openai_auth = false",
        $"http_headers = {{ \"{ActorHeader}\" = \"{ActorValue}\" }}"
    ];
    internal static readonly (string[] Path, object Value)[] Preferences = [
        (["review_model"], "gpt-6.2-sol"), (["web_search"], "live"),
        (["sandbox_workspace_write", "network_access"], true),
        (["features", "api_key_model_discovery"], true), (["features", "image_generation"], true),
        (["features", "goals"], true)
    ];
    private readonly List<CodexToml.Edit> edits = [];
    private readonly StringBuilder newRootFields = new();
    private string? newProviderTables;

    internal void RootString(string key, string value) => RootValue(key, value, CodexToml.Quote(value));

    internal void RestoreRootString(string key, CodexToml baseline)
    {
        var original = baseline.Get(key);
        if (original is null)
        {
            if (document.Get(key) is { } current) Remove(current);
        }
        else if (original.Value is string value) RootValue(key, value, baseline.Raw(original));
        else throw CodexToml.Invalid();
    }

    private void RootValue(string key, string value, string raw)
    {
        var current = document.Get(key);
        if (current is null) newRootFields.Append(key).Append(" = ").Append(raw).Append(document.NewLine);
        else if (!string.Equals(current.Value as string, value, StringComparison.Ordinal)) Replace(current, raw);
    }

    internal void Replace(CodexToml.Node node, string value)
    {
        if (document.Raw(node) != value) edits.Add(new(node.Start, node.End, value));
    }

    internal void FillPreferences()
    {
        foreach (var group in Preferences.Where(p => document.Get(p.Path) is null)
            .GroupBy(p => p.Path.Length == 1 ? "" : p.Path[0]))
        {
            var entries = group.Select(p => p.Path[^1] + " = " +
                (p.Value is string value ? CodexToml.Quote(value) : "true")).ToArray();
            AddFields(group.Key == "" ? [] : [group.Key], entries);
        }
    }

    internal void UpgradeProvider(string name)
    {
        // ManagedBinding has already checked the exact provider and the legacy catalog URL.
        if (document.Get("model_providers", name, "model_catalog_url") is { } catalog)
        {
            if (catalog.Statement is not null) Remove(catalog);
            else if (document.Get("model_providers", name) is { Type: CodexToml.Kind.Inline } inline)
                RemoveInline(inline, [catalog], false);
            else throw CodexToml.Invalid();
        }
        if (document.Get("model_providers", name, "requires_openai_auth") is null)
            AddFields(["model_providers", name], ProviderOptions);
    }

    private void AddFields(string[] path, string[] entries)
    {
        // Find the nearest explicit table. Dotted keys belong in its parent scope.
        for (int depth = path.Length; depth > 0; depth--)
        {
            var table = document.Get(path[..depth]);
            if (table is null) continue;
            if (!table.IsTable) throw CodexToml.Invalid();
            string prefix = depth == path.Length ? "" : string.Join(".", path[depth..]) + ".";
            var fields = entries.Select(e => prefix + e);
            if (table.Type == CodexToml.Kind.Inline)
            {
                string text = string.Join(", ", fields) + (table.Children.Count == 0 ? "" : ",");
                edits.Add(new(table.Start + 1, table.Start + 1, text));
                return;
            }
            if (table.Type == CodexToml.Kind.Header && table.Statement is { } header)
            {
                InsertLines(header.End, string.Join(document.NewLine, fields) + document.NewLine);
                return;
            }
        }
        string key = path.Length == 0 ? "" : string.Join(".", path) + ".";
        // Keep the user's preamble intact and group additions with the provider selection.
        string lines = string.Concat(entries.Select(e => key + e + document.NewLine));
        if (document.Get("model_provider")?.Statement is { } selection) InsertLines(selection.Start, lines);
        else newRootFields.Append(lines);
    }

    internal void RestorePreferences(CodexToml baseline, CodexToml recorded)
    {
        var inline = new Dictionary<CodexToml.Node, HashSet<CodexToml.Node>>();
        foreach (var (path, value) in Preferences)
        {
            if (baseline.Get(path) is not null || !Equals(recorded.Get(path)?.Value, value) ||
                document.Get(path) is not { } current || !Equals(current.Value, value)) continue;
            if (path.Length == 2 && document.Get(path[0]) is { Type: CodexToml.Kind.Inline } parent)
            {
                if (!inline.TryGetValue(parent, out var members)) inline[parent] = members = [];
                members.Add(current);
            }
            else Remove(current);
        }
        foreach (var (table, members) in inline) RemoveInline(table, members, false);
    }

    private void Remove(CodexToml.Node node)
    {
        var statement = node.Statement ?? throw CodexToml.Invalid();
        // Keep a trailing comment as a standalone comment.
        edits.Add(new(statement.Start, statement.CommentStart < 0 ? statement.End : statement.ValueEnd, ""));
    }

    internal void RemoveProvider(string providerName, bool hadProviders)
    {
        var providers = document.Get("model_providers")!;
        var provider = providers.Children[providerName];
        if (providers.Type != CodexToml.Kind.Inline)
        {
            RemoveStatements(provider);
            return;
        }
        if (!hadProviders && providers.Children.Count == 1)
        {
            Remove(providers);
            return;
        }

        RemoveInline(providers, InlineEntries(provider).ToHashSet(), providerName == CodexRouteManager.IndependentProvider);
    }

    private void RemoveInline(CodexToml.Node providers, HashSet<CodexToml.Node> owned, bool independent)
    {
        var entries = providers.Children.Values.SelectMany(InlineEntries).OrderBy(entry => entry.KeyStart).ToArray();
        for (int i = 0; i < entries.Length; i++)
        {
            if (!owned.Contains(entries[i])) continue;
            int first = i;
            while (i + 1 < entries.Length && owned.Contains(entries[i + 1])) i++;
            int start = entries[first].KeyStart;
            int end = entries[i].End;
            if (i + 1 < entries.Length) end = document.Text.IndexOf(',', end) + 1;
            else if (first > 0) start = document.Text.IndexOf(',', entries[first - 1].End);
            if (independent && first == 0 && i == 0 && end < document.Text.Length &&
                start == providers.Start + 2 && document.Text[start - 1] == ' ' && document.Text[end - 1] == ',' && document.Text[end] == ' ')
            {
                // Include the spaces inserted by AddProvider around the first inline member.
                start--;
                end++;
            }
            edits.Add(new(start, end, ""));
        }
    }

    private void RemoveStatements(CodexToml.Node node)
    {
        if (node.Statement is not null) Remove(node);
        foreach (var child in node.Children.Values) RemoveStatements(child);
    }

    private static IEnumerable<CodexToml.Node> InlineEntries(CodexToml.Node node) => node.Type == CodexToml.Kind.Dotted
        ? node.Children.Values.SelectMany(InlineEntries) : [node];

    internal void AddProvider(string helper, string args, string providerName = CodexRouteManager.DefaultProvider)
    {
        string name = providerName == CodexRouteManager.IndependentProvider ? "BeeBridge Desktop" : "BeeBridge";
        string command = CodexToml.Quote(helper);
        if (document.Get("model_providers") is { Type: CodexToml.Kind.Inline } inline)
        {
            string separator = inline.Children.Count > 0 ? ", " : "";
            // Insert as the first member so the existing members, spacing and order are identical.
            string member = $" {providerName} = {{ name = \"{name}\", base_url = \"{CodexRouteManager.Gateway}" +
                "\", wire_api = \"responses\", " + string.Join(", ", ProviderOptions) + ", auth = { command = " + command + ", args = " + args +
                ", timeout_ms = 5000, refresh_interval_ms = 0 } }" + separator;
            edits.Add(new(inline.Start + 1, inline.Start + 1, member));
            return;
        }
        string separatorLine = providerName == CodexRouteManager.IndependentProvider ? "" : document.NewLine;
        newProviderTables = string.Join(document.NewLine,
            $"[model_providers.{providerName}]", $"name = \"{name}\"", $"base_url = \"{CodexRouteManager.Gateway}\"", "wire_api = \"responses\"",
            string.Join(document.NewLine, ProviderOptions),
            $"{separatorLine}[model_providers.{providerName}.auth]", "command = " + command, "args = " + args,
            "timeout_ms = 5000", "refresh_interval_ms = 0", "");
    }

    internal byte[] Finish()
    {
        if (newRootFields.Length > 0) InsertLines(document.RootEnd, newRootFields.ToString());
        if (newProviderTables is not null)
        {
            if (document.RootEnd == document.Text.Length && newRootFields.Length > 0)
                edits.Add(new(document.Text.Length, document.Text.Length, document.NewLine + newProviderTables));
            else InsertLines(document.Text.Length, newProviderTables);
        }
        return document.Patch(edits);
    }

    private void InsertLines(int offset, string lines)
    {
        string prefix = offset > 0 && document.Text[offset - 1] != '\n' ? document.NewLine : "";
        edits.Add(new(offset, offset, prefix + lines));
    }
}
