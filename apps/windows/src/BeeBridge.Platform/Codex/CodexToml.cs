using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace BeeBridge.Platform;

/// <summary>Validates TOML and keeps the character spans needed to edit selected values in place.</summary>
internal sealed class CodexToml
{
    internal const int MaxBytes = 8 * 1024 * 1024;
    private static readonly UTF8Encoding Utf8 = new(false, true);
    private static readonly byte[] Bom = [0xef, 0xbb, 0xbf];
    private static readonly Regex Number = new(@"\A[+-]?(?:0|[1-9](?:_?[0-9])*)(?:\.[0-9](?:_?[0-9])*)?(?:[eE][+-]?[0-9](?:_?[0-9])*)?\z", RegexOptions.NonBacktracking);
    private static readonly Regex BasedInteger = new(@"\A(?:0x[0-9a-fA-F](?:_?[0-9a-fA-F])*|0o[0-7](?:_?[0-7])*|0b[01](?:_?[01])*)\z", RegexOptions.NonBacktracking);
    private static readonly Regex DateTimeValue = new(@"\A(?:(?<date>[0-9]{4}-[0-9]{2}-[0-9]{2})(?:[Tt ](?<time>[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.[0-9]+)?(?<zone>[Zz]|[+-][0-9]{2}:[0-9]{2})?)?|(?<time>[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.[0-9]+)?)\z", RegexOptions.NonBacktracking);

    internal enum Kind { Implicit, Dotted, Header, Inline, TableArray, Scalar }
    internal sealed class Node(Kind kind)
    {
        internal Kind Type { get; set; } = kind;
        internal Dictionary<string, Node> Children { get; } = new(StringComparer.Ordinal);
        internal object? Value { get; set; }
        internal Statement? Statement { get; set; }
        internal int KeyStart { get; set; }
        internal int Start { get; set; }
        internal int End { get; set; }
        internal bool IsTable => Type is Kind.Implicit or Kind.Dotted or Kind.Header or Kind.Inline;
    }

    internal sealed record Statement(int Start, int End, int ValueEnd, int CommentStart);
    internal sealed record Edit(int Start, int End, string Value);
    private readonly bool hasBom;
    private int position;
    private Node table;
    internal Node Root { get; } = new(Kind.Header);
    internal string Text { get; }
    internal string NewLine { get; }
    internal int RootEnd { get; private set; }

    internal CodexToml(byte[]? bytes)
    {
        bytes ??= [];
        if (bytes.Length > MaxBytes) throw Invalid();
        hasBom = bytes.AsSpan().StartsWith(Bom);
        try { Text = Utf8.GetString(bytes, hasBom ? Bom.Length : 0, bytes.Length - (hasBom ? Bom.Length : 0)); }
        catch (DecoderFallbackException) { throw Invalid(); }
        int newline = Text.IndexOf('\n');
        NewLine = newline > 0 && Text[newline - 1] == '\r' ? "\r\n" : "\n";
        RootEnd = Text.Length;
        table = Root;
        while (!AtEnd)
        {
            int start = position;
            Spaces();
            if (AtEnd || Peek is '#' or '\r' or '\n')
            {
                Tail();
                continue;
            }
            bool header = Take('[');
            Node node;
            if (header)
            {
                if (ReferenceEquals(table, Root)) RootEnd = start;
                bool array = Take('[');
                var path = KeyPath();
                Require(']');
                if (array) Require(']');
                table = node = DeclareHeader(path, array);
            }
            else
            {
                var path = KeyPath();
                Require('=');
                Spaces();
                node = ReadValue(0);
                Assign(table, path, node);
            }
            int valueEnd = position;
            int comment = Tail();
            node.Statement = new Statement(start, position, valueEnd, comment);
        }
    }

    internal Node? Get(params string[] path)
    {
        Node? node = Root;
        foreach (string name in path) node = node?.Children.GetValueOrDefault(name);
        return node;
    }

    internal string Raw(Node node) => Text[node.Start..node.End];

    internal static bool SameValue(Node? left, Node? right)
    {
        if (left is null || right is null) return left is null && right is null;
        if (left.IsTable || right.IsTable)
            return left.IsTable && right.IsTable && left.Children.Count == right.Children.Count &&
                left.Children.All(child => SameValue(child.Value, right.Children.GetValueOrDefault(child.Key)));
        if (left.Value is IReadOnlyList<Node> items)
            return right.Value is IReadOnlyList<Node> other && items.Count == other.Count &&
                items.Zip(other).All(pair => SameValue(pair.First, pair.Second));
        return Equals(left.Value, right.Value);
    }

    internal byte[] Patch(IEnumerable<Edit> edits)
    {
        var result = new StringBuilder(Text.Length);
        int last = 0;
        foreach (Edit edit in edits.OrderBy(e => e.Start).ThenBy(e => e.End))
        {
            if (edit.Start < last) throw Invalid();
            result.Append(Text, last, edit.Start - last).Append(edit.Value);
            last = edit.End;
        }
        result.Append(Text, last, Text.Length - last);
        try
        {
            byte[] content = Utf8.GetBytes(result.ToString());
            return hasBom ? [.. Bom, .. content] : content;
        }
        catch (EncoderFallbackException) { throw Invalid(); }
    }

    internal static string Quote(string text)
    {
        var result = new StringBuilder().Append('"');
        foreach (char c in text)
        {
            result.Append(c switch
            {
                '"' => "\\\"", '\\' => "\\\\", < ' ' or '\u007f' => $"\\u{(int)c:x4}", _ => c.ToString()
            });
        }
        return result.Append('"').ToString();
    }

    private bool AtEnd => position == Text.Length;
    private char Peek => AtEnd ? '\0' : Text[position];
    private bool Ahead(string value) => Text.AsSpan(position).StartsWith(value, StringComparison.Ordinal);
    private bool Take(char value)
    {
        if (AtEnd || Peek != value) return false;
        position++;
        return true;
    }
    private void Require(char value)
    {
        if (!Take(value)) throw Invalid();
    }
    private void Spaces()
    {
        while (Peek is ' ' or '\t') position++;
    }
    private void Newline()
    {
        Take('\r');
        Require('\n');
    }
    private void Comment()
    {
        while (!AtEnd && Peek is not ('\n' or '\r'))
        {
            if (Peek is < ' ' and not '\t' or '\u007f') throw Invalid();
            position++;
        }
    }
    private int Tail()
    {
        Spaces();
        int comment = -1;
        if (Take('#'))
        {
            comment = position - 1;
            Comment();
        }
        if (!AtEnd) Newline();
        return comment;
    }

    private List<string> KeyPath()
    {
        var parts = new List<string>();
        do
        {
            if (parts.Count == 64) throw Invalid();
            Spaces();
            if (Peek is '\'' or '"') parts.Add(ReadString(allowMultiline: false));
            else
            {
                int start = position;
                while (char.IsAsciiLetterOrDigit(Peek) || Peek is '-' or '_') position++;
                if (start == position) throw Invalid();
                parts.Add(Text[start..position]);
            }
            Spaces();
        } while (Take('.'));
        return parts;
    }

    private Node DeclareHeader(IReadOnlyList<string> path, bool array)
    {
        Node parent = Root;
        foreach (string name in path.Take(path.Count - 1))
        {
            if (!parent.Children.TryGetValue(name, out Node? child))
                parent.Children.Add(name, child = new Node(Kind.Implicit));
            parent = child.Type == Kind.TableArray ? ((List<Node>)child.Value!)[^1] : child;
            if (!parent.IsTable || parent.Type == Kind.Inline) throw Invalid();
        }
        string last = path[^1];
        parent.Children.TryGetValue(last, out Node? existing);
        if (array)
        {
            if (existing is null) parent.Children.Add(last, existing = new Node(Kind.TableArray) { Value = new List<Node>() });
            if (existing.Type != Kind.TableArray) throw Invalid();
            var item = new Node(Kind.Header);
            ((List<Node>)existing.Value!).Add(item);
            return item;
        }
        if (existing is null) parent.Children.Add(last, existing = new Node(Kind.Implicit));
        if (existing.Type != Kind.Implicit) throw Invalid();
        existing.Type = Kind.Header;
        return existing;
    }

    private static void Assign(Node parent, IReadOnlyList<string> path, Node value)
    {
        foreach (string name in path.Take(path.Count - 1))
        {
            if (!parent.Children.TryGetValue(name, out Node? child))
                parent.Children.Add(name, child = new Node(Kind.Dotted));
            if (child.Type != Kind.Dotted) throw Invalid();
            parent = child;
        }
        if (!parent.Children.TryAdd(path[^1], value)) throw Invalid();
    }

    private Node ReadValue(int depth)
    {
        if (depth == 64) throw Invalid();
        int start = position;
        var node = new Node(Kind.Scalar);
        if (Peek is '"' or '\'') node.Value = ReadString(allowMultiline: true);
        else if (Take('[')) node.Value = ReadArray(depth + 1);
        else if (Take('{'))
        {
            node.Type = Kind.Inline;
            Spaces();
            if (!Take('}'))
            {
                do
                {
                    Spaces();
                    int keyStart = position;
                    var path = KeyPath();
                    Require('=');
                    Spaces();
                    var member = ReadValue(depth + 1);
                    member.KeyStart = keyStart;
                    Assign(node, path, member);
                    Spaces();
                } while (Take(','));
                Require('}');
            }
            if (Text.AsSpan(start, position - start).IndexOfAny('\r', '\n') >= 0) throw Invalid();
        }
        else node.Value = ReadBare();
        node.Start = start;
        node.End = position;
        return node;
    }

    private IReadOnlyList<Node> ReadArray(int depth)
    {
        var items = new List<Node>();
        while (true)
        {
            ArrayWhitespace();
            if (Take(']')) return items;
            items.Add(ReadValue(depth));
            ArrayWhitespace();
            if (Take(']')) return items;
            Require(',');
        }
    }

    private void ArrayWhitespace()
    {
        Spaces();
        while (Peek is '#' or '\n' or '\r')
        {
            if (Take('#')) Comment();
            Newline();
            Spaces();
        }
    }

    private string ReadString(bool allowMultiline)
    {
        char delimiter = Text[position++];
        bool multiline = allowMultiline && position + 1 < Text.Length && Peek == delimiter && Text[position + 1] == delimiter;
        if (multiline)
        {
            position += 2;
            if (Peek is '\n' or '\r') Newline();
        }
        var value = new StringBuilder();
        while (!AtEnd)
        {
            if (Peek == delimiter)
            {
                if (!multiline)
                {
                    position++;
                    return value.ToString();
                }
                int start = position;
                while (Take(delimiter)) { }
                int count = position - start;
                if (count > 5) throw Invalid();
                if (count >= 3) return value.Append(delimiter, count - 3).ToString();
                value.Append(delimiter, count);
                continue;
            }
            if (Peek is '\n' or '\r')
            {
                if (!multiline) throw Invalid();
                Newline();
                value.Append('\n');
                continue;
            }
            if (Peek is < ' ' and not '\t' or '\u007f') throw Invalid();
            if (delimiter == '"' && Take('\\'))
            {
                if (multiline && Peek is ' ' or '\t' or '\r' or '\n')
                {
                    Spaces();
                    Newline();
                    Spaces();
                    while (Peek is '\n' or '\r') { Newline(); Spaces(); }
                    continue;
                }
                if (AtEnd) throw Invalid();
                char escape = Text[position++];
                if (escape is 'u' or 'U')
                {
                    int length = escape == 'u' ? 4 : 8;
                    if (Text.Length - position < length ||
                        !int.TryParse(Text.AsSpan(position, length), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out int scalar) ||
                        !Rune.IsValid(scalar)) throw Invalid();
                    value.Append(char.ConvertFromUtf32(scalar));
                    position += length;
                    continue;
                }
                value.Append(escape switch
                {
                    'b' => '\b', 't' => '\t', 'n' => '\n', 'f' => '\f', 'r' => '\r', '"' => '"', '\\' => '\\', _ => throw Invalid()
                });
            }
            else value.Append(Text[position++]);
        }
        throw Invalid();
    }

    private object ReadBare()
    {
        int start = position;
        while (!AtEnd && Peek is not (' ' or '\t' or '\r' or '\n' or ',' or ']' or '}' or '#')) position++;
        // An unquoted date-time may use one space in place of the T delimiter.
        if (position - start == 10 && Text[start + 4] == '-' && Peek == ' ' &&
            position + 3 < Text.Length && char.IsAsciiDigit(Text[position + 1]) && Text[position + 3] == ':')
        {
            position++;
            while (!AtEnd && Peek is not (' ' or '\t' or '\r' or '\n' or ',' or ']' or '}' or '#')) position++;
        }
        string value = Text[start..position];
        if (value is "true" or "false") return value == "true";
        if (value is "inf" or "+inf" or "-inf" or "nan" or "+nan" or "-nan") return double.NaN;
        if (Number.IsMatch(value))
        {
            string clean = value.Replace("_", "", StringComparison.Ordinal);
            if (long.TryParse(clean, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out long integer)) return integer;
            if (clean.AsSpan().IndexOfAny('.', 'e', 'E') >= 0 && double.TryParse(clean, NumberStyles.Float, CultureInfo.InvariantCulture, out double number)) return number;
            throw Invalid();
        }
        if (BasedInteger.IsMatch(value))
        {
            int radix = value[1] switch { 'x' => 16, 'o' => 8, _ => 2 };
            try
            {
                ulong parsed = Convert.ToUInt64(value[2..].Replace("_", "", StringComparison.Ordinal), radix);
                if (parsed <= long.MaxValue) return (long)parsed;
            }
            catch (OverflowException) { }
            throw Invalid();
        }
        var dateTime = DateTimeValue.Match(value);
        if (!dateTime.Success) throw Invalid();
        var date = dateTime.Groups["date"];
        var time = dateTime.Groups["time"];
        var zone = dateTime.Groups["zone"];
        if (date.Success && !DateOnly.TryParseExact(date.Value, "yyyy-MM-dd", CultureInfo.InvariantCulture, DateTimeStyles.None, out _) ||
            time.Success && !TimeOnly.TryParseExact(time.Value, "HH:mm:ss", CultureInfo.InvariantCulture, DateTimeStyles.None, out _) ||
            zone.Success && zone.Length > 1 && !TimeOnly.TryParseExact(zone.Value[1..], "HH:mm", CultureInfo.InvariantCulture, DateTimeStyles.None, out _))
            throw Invalid();
        return dateTime; // A date/time is distinct from a quoted string in routing fields.
    }

    internal static InvalidOperationException Invalid() => new("Codex TOML 无效或包含无法安全编辑的设置。请检查配置后重试。");
}
