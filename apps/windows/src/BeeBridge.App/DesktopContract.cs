using BeeBridge.Platform;

namespace BeeBridge.App;

public enum UsagePeriod { Today, Yesterday, Last24Hours, Week, Month, Year }
public sealed record ToolCard(bool Installed, string Current, string? Notice = null);
public sealed record HomeView(string? Account, string Balance, ToolCard Codex, ToolCard Claude, bool StartAtLogin, string? Notice = null);
public sealed record ModelUsageRow(string Name, string Amount, string Requests, string Tokens);
public sealed record UsageDayView(string Date, string Amount, decimal? Usd);
public sealed record UsageView(string Amount, string Requests, string Tokens, string CacheRate, string? Notice,
    IReadOnlyList<ModelUsageRow> Models, IReadOnlyList<UsageDayView> Days);
public sealed record KeyChoice(long Id, string Label);
public sealed record ModelChoices(IReadOnlyList<string> Models, bool CanKeepDefault);
public sealed record CodexContext(string ConfigDirectory, string ProjectDirectory, string Profile);
public sealed record ChangeRequest(DesktopTool Tool, long KeyId, string? Model, CodexContext Context);
public sealed record ChangePreview(string Description, Func<CancellationToken, Task> ConfirmAsync);
public sealed record ClaudeGuide(string Instructions, Uri OfficialInstructions, string? ActionLabel = null, Action? Advance = null);

/// <summary>Both the window and tray use these operations. Each settings write requires a fresh preview.</summary>
public interface IWindowsDesktop
{
    Task<HomeView> ReadHomeAsync(CancellationToken token);
    Task ConnectAsync(CancellationToken token);
    void Disconnect();
    Task<UsageView> ReadUsageAsync(UsagePeriod period, CancellationToken token);
    Task OpenAsync(DesktopTool tool);
    Task<string> DownloadInstallerAsync(DesktopTool tool, IProgress<int> progress, CancellationToken token);
    Task ValidateInstallerAsync(DesktopTool tool, string path, CancellationToken token);
    void OpenInstaller(string path);
    void OpenConsole();
    void SetStartAtLogin(bool enabled);
    CodexContext ReadCodexContext();
    void SaveCodexContext(CodexContext context);
    void OpenCodexTerminal(CodexContext context);
    Task<IReadOnlyList<KeyChoice>> ListKeysAsync(CancellationToken token);
    Task<ModelChoices> ListModelsAsync(DesktopTool tool, long keyId, CancellationToken token);
    bool ClaudeNeedsGuide { get; }
    ClaudeGuide GetClaudeGuide(bool restore);
    Task ExportClaudeProfileAsync(string destination, long keyId, string? model, CancellationToken token);
    Task<string> RevealSelectedKeyAsync(long keyId, CancellationToken token);
    Task<ChangePreview> PreviewAsync(ChangeRequest request, CancellationToken token);
    Task<ChangePreview> PreviewRestoreAsync(DesktopTool tool, CancellationToken token);
}
