using System.Text;

namespace BeeBridge.Platform;

internal sealed class CodexRouteTomlEditor(CodexToml document)
{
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

        var owned = InlineEntries(provider).ToHashSet();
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
            if (providerName == CodexRouteManager.IndependentProvider && first == 0 && i == 0 && end < document.Text.Length &&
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
                "\", wire_api = \"responses\", auth = { command = " + command + ", args = " + args +
                ", timeout_ms = 5000, refresh_interval_ms = 0 } }" + separator;
            edits.Add(new(inline.Start + 1, inline.Start + 1, member));
            return;
        }
        string separatorLine = providerName == CodexRouteManager.IndependentProvider ? "" : document.NewLine;
        newProviderTables = string.Join(document.NewLine,
            $"[model_providers.{providerName}]", $"name = \"{name}\"", $"base_url = \"{CodexRouteManager.Gateway}\"", "wire_api = \"responses\"",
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
