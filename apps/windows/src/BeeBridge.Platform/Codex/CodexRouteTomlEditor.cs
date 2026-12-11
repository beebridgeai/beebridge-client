using System.Text;

namespace BeeBridge.Platform;

internal sealed class CodexRouteTomlEditor(CodexToml document)
{
    private readonly List<CodexToml.Edit> edits = [];
    private readonly StringBuilder newRootFields = new();
    private string? newProviderTables;

    internal void RootString(string key, string value)
    {
        var current = document.Get(key);
        if (current is null) newRootFields.Append(key).Append(" = ").Append(CodexToml.Quote(value)).Append(document.NewLine);
        else if (!string.Equals(current.Value as string, value, StringComparison.Ordinal)) Replace(current, CodexToml.Quote(value));
    }

    internal void Replace(CodexToml.Node node, string value)
    {
        if (document.Raw(node) != value) edits.Add(new(node.Start, node.End, value));
    }

    internal void Remove(CodexToml.Node node)
    {
        var statement = node.Statement ?? throw CodexToml.Invalid();
        // Keep a trailing comment as a standalone comment.
        edits.Add(new(statement.Start, statement.CommentStart < 0 ? statement.End : statement.ValueEnd, ""));
    }

    internal void AddProvider(string helper, string args)
    {
        string command = CodexToml.Quote(helper);
        if (document.Get("model_providers") is { Type: CodexToml.Kind.Inline } inline)
        {
            string separator = inline.Children.Count > 0 ? ", " : "";
            // Insert as the first member so the existing members, spacing and order are identical.
            string member = " beebridge = { name = \"BeeBridge\", base_url = \"" + CodexRouteManager.Gateway +
                "\", wire_api = \"responses\", auth = { command = " + command + ", args = " + args +
                ", timeout_ms = 5000, refresh_interval_ms = 0 } }" + separator;
            edits.Add(new(inline.Start + 1, inline.Start + 1, member));
            return;
        }
        newProviderTables = string.Join(document.NewLine,
            "[model_providers.beebridge]", "name = \"BeeBridge\"", $"base_url = \"{CodexRouteManager.Gateway}\"", "wire_api = \"responses\"",
            "", "[model_providers.beebridge.auth]", "command = " + command, "args = " + args,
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
