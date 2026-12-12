using System.Text.Json;
using BeeBridge.Core;

namespace BeeBridge.App;

internal sealed class CodexPreferences(ISecretStore settings)
{
    private const string Entry = "preferences/codex-context";
    private static CodexContext Default => new(Environment.GetEnvironmentVariable("CODEX_HOME") ??
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex"), "", "");

    public CodexContext Read()
    {
        var raw = settings.Read(Entry);
        if (raw == null) return Default;
        return JsonSerializer.Deserialize<CodexContext>(raw) ?? throw new InvalidOperationException("已保存的 Codex 配置位置损坏，请重新选择。");
    }

    public void Save(CodexContext context)
    {
        static string LocalDirectory(string input)
        {
            var value = Environment.ExpandEnvironmentVariables(input.Trim());
            if (!Path.IsPathFullyQualified(value) || value.StartsWith(@"\\", StringComparison.Ordinal) || !Directory.Exists(value))
                throw new InvalidOperationException("请选择存在的本机绝对路径。");
            return Path.GetFullPath(value);
        }
        string directory = string.IsNullOrWhiteSpace(context.ConfigDirectory) ? Default.ConfigDirectory : LocalDirectory(context.ConfigDirectory);
        string project = string.IsNullOrWhiteSpace(context.ProjectDirectory) ? "" : LocalDirectory(context.ProjectDirectory);
        string profile = context.Profile.Trim();
        if (profile.Length > 128 || profile.Any(char.IsControl)) throw new InvalidOperationException("Profile 名称无效。");
        settings.Write(Entry, JsonSerializer.Serialize(new CodexContext(directory, project, profile)));
    }
}
