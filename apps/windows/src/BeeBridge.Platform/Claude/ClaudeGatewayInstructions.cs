namespace BeeBridge.Platform;

public sealed partial class ClaudeGatewayService
{
    public const string TransactionScope = "claude-desktop-gateway";
    public const string ImportFileName = "BeeBridge-Claude-Desktop.json";
    public const string InstructionsUrl = "https://claude.com/docs/third-party/claude-desktop/in-app-configuration#setup-a-device-without-mdm";

    public const string ImportInstructions = """
        保存 JSON 后仍需导入。若打开 Claude 时提示地区不可用，请从左上角菜单进入第三方配置。

        1. 在 Help → Troubleshooting 中启用 Developer Mode，选择 Developer → Configure Third-Party Inference…。
        2. 记下原配置，在右上角选择 Import configuration… 并打开蜂桥导出的 JSON。也可手动选择 Gateway，地址填 https://api.beeaicloud.com。
        3. 选择 Static API key，填写选定的 Key，保留 x-api-key 认证。若提示明文保存，请先更新 Claude 或恢复 Windows 安全存储。
        4. 点击 Apply Changes，再点 Relaunch now 或 Save & Restart。重启后选择刚配置的第三方服务。
        """;

    public const string RestoreInstructions = """
        在 Claude 中打开 Developer → Configure Third-Party Inference…。如果 Developer 菜单已隐藏，先从 Help → Troubleshooting 重新启用 Developer Mode。
        在右上角配置选择器中选回接入前使用的配置，点击 Apply Changes 和 Relaunch now。
        如果原来使用的是 Claude.ai，回到 Claude 的登录界面，选择 Claude.ai 登录方式。
        """;
}
