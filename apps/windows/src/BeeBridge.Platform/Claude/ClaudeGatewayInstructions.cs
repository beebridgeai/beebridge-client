namespace BeeBridge.Platform;

public sealed partial class ClaudeGatewayService
{
    public const string TransactionScope = "claude-desktop-gateway";
    public const string ImportFileName = "BeeBridge-Claude-Desktop.json";
    public const string InstructionsUrl = "https://claude.com/docs/third-party/claude-desktop/in-app-configuration#setup-a-device-without-mdm";

    public const string ImportInstructions = """
        先保存蜂桥生成的 JSON 文件，并记下 Claude 当前使用的配置名称或 Claude.ai 登录方式。
        在 Claude 登录界面左上角菜单中选择 Help → Troubleshooting → Enable Developer Mode，再选 Developer → Configure Third-Party Inference…。
        在右上角配置选择器中选择 Import configuration…，导入刚保存的 JSON。如果当前版本没有导入选项，在 Connection 中选择 Gateway，并将 Gateway base URL 填为 https://api.beeaicloud.com。
        在 Connection 中选择 Static API key，把在蜂桥选中的 Key 填到 Gateway API key。保留 x-api-key 认证方式。如果 Claude 提示会以明文保存 Key，请先更新 Claude 或恢复 Windows 安全存储。
        可在 Claude 中选择 Test connection。完成后点击 Apply Changes，再点击 Relaunch now（部分版本显示 Save & Restart）。
        如果重启后进入登录选择页，选择使用刚配置的第三方服务。进入 Claude 后发一条消息，确认实际连接成功。
        """;

    public const string RestoreInstructions = """
        在 Claude 中打开 Developer → Configure Third-Party Inference…。如果 Developer 菜单已隐藏，先从 Help → Troubleshooting 重新启用 Developer Mode。
        在右上角配置选择器中选回接入前使用的配置，点击 Apply Changes 和 Relaunch now。
        如果原来使用的是 Claude.ai，回到 Claude 的登录界面，选择 Claude.ai 登录方式。
        """;
}
