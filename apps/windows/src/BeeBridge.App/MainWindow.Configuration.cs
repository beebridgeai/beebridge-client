using System.Text;
using BeeBridge.Platform;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.Storage.Pickers;

namespace BeeBridge.App;

public sealed partial class MainWindow
{
    private async void WorkBuddySetupClicked(object sender, RoutedEventArgs args) => await SetupAsync(DesktopTool.WorkBuddy);
    private async void WorkBuddyRestoreClicked(object sender, RoutedEventArgs args) => await RestoreAsync(DesktopTool.WorkBuddy);
    private async void WorkBuddyGuideClicked(object sender, RoutedEventArgs args) =>
        await RunOperationAsync(token => WorkBuddyGuideAsync(token));

    private async Task WorkBuddyGuideAsync(CancellationToken token, KeyChoice? key = null, string? model = null)
    {
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(DialogText("登录 WorkBuddy，在「设置 → 模型 → 添加模型」选择「自定义」。每个模型添加一次，填写以下地址、模型 ID 和蜂桥 API Key。"));
        panel.Children.Add(new TextBlock { Text = WorkBuddyService.Endpoint, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap });
        if (model != null) panel.Children.Add(new TextBlock { Text = model, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(DialogText("Key 会保存在本机，模型请求按蜂桥用量计费。保存并测试连接后，在对话中选用该模型。手动配置的模型请在 WorkBuddy 中删除。组织限制时请联系管理员。"));
        var link = new HyperlinkButton { Content = "前往 WorkBuddy 官网下载" };
        link.Click += (_, _) => DesktopApplications.OpenWeb(new Uri("https://www.workbuddy.cn/"));
        panel.Children.Add(link);
        var dialog = CreateDialog("WorkBuddy 配置步骤", panel, key is null ? "知道了" : "查看所选 Key");
        if (await ShowDialogAsync(dialog, token) == ContentDialogResult.Primary && key != null)
            await ShowSecretAsync(key, token, workBuddy: true);
    }

    private async void CodexSetupClicked(object sender, RoutedEventArgs args) => await SetupAsync(DesktopTool.Codex);
    private async void ClaudeSetupClicked(object sender, RoutedEventArgs args) => await SetupAsync(DesktopTool.Claude);
    private async void CodexRestoreClicked(object sender, RoutedEventArgs args) => await RestoreAsync(DesktopTool.Codex);
    private async void ClaudeRestoreClicked(object sender, RoutedEventArgs args) => await RestoreAsync(DesktopTool.Claude);
    private async void ClaudeGuideClicked(object sender, RoutedEventArgs args) => await RunOperationAsync(async token =>
    {
        if (await ContinueWorkImportAsync(token)) return;
        await ShowClaudeGuideAsync(restore: false, token, claudeImportKey);
    });

    private Task SetupAsync(DesktopTool tool) => tool != DesktopTool.WorkBuddy && visibleWorkspace is { } workspace
        ? SetupWorkAsync(tool, workspace) : SetupPersonalAsync(tool);

    private Task SetupPersonalAsync(DesktopTool tool) => RunOperationAsync(async token =>
    {
        await EnsureHomeAsync(token);
        if (!SignedIn)
        {
            Notify("请先连接蜂桥账户。", InfoBarSeverity.Informational);
            ConnectButton.Focus(FocusState.Programmatic);
            return;
        }
        if (tool == DesktopTool.WorkBuddy && ToolCardFor(tool)?.Installed != true)
        {
            Notify("请先安装 WorkBuddy，然后刷新检测。", InfoBarSeverity.Informational);
            return;
        }
        if (tool == DesktopTool.Claude && ToolCardFor(tool)?.Installed != true)
        {
            Notify("请先安装 Claude Desktop，然后刷新检测。", InfoBarSeverity.Informational);
            return;
        }

        if (ToolCardFor(tool)?.Binding is not null && ToolCardFor(tool)?.NeedsRestart == true)
        {
            Notify("请先重新打开工具，让上一次配置生效。", InfoBarSeverity.Warning);
            return;
        }
        CancelRefresh();
        Feedback.IsOpen = false;
        bool export = tool == DesktopTool.Claude && desktop.ClaudeNeedsGuide(restore: false);
        string? hint = export ? ToolCardFor(tool)?.Notice : null;
        if (tool == DesktopTool.WorkBuddy) hint = "请先登录 WorkBuddy。选择蜂桥模型的对话使用个人 API Key，按个人钱包计费。WorkBuddy 账号保持不变。";
        var selection = await ChooseConfigurationAsync(tool, export, hint, token);
        if (selection is not { } choice) return;
        var (key, model, selectedModels, personal) = choice;
        if (tool == DesktopTool.WorkBuddy && !personal)
        {
            await WorkBuddyGuideAsync(token, key, string.Join("\n", selectedModels!.Select(item => item.Id)));
            return;
        }
        if (export)
        {
            await ExportClaudeAsync(key, model, token);
            return;
        }

        SetProgress("正在读取配置预览…");
        var context = tool == DesktopTool.Codex ? desktop.ReadCodexContext() : new CodexContext("", "", "");
        bool keepModel = model is null && ToolCardFor(tool)?.Binding?.Current.TenantId is not null;
        var preview = await desktop.PreviewAsync(new ChangeRequest(tool, key.Id, model, context,
            KeyLabel: key.Label, PreserveModel: keepModel, WorkBuddyModels: selectedModels), token);
        token.ThrowIfCancellationRequested();
        SetProgress(null);
        var description = tool == DesktopTool.WorkBuddy ? $"API Key  {key.Label}\n{preview.Description}" : preview.Description;
        if (await ConfirmAsync($"接入 {ToolName(tool)}", description, "确认接入", token))
        {
            var success = tool == DesktopTool.Codex ? "蜂桥配置已写入。请点「打开 Codex」加载新配置。" : "蜂桥配置已写入。";
            if (tool == DesktopTool.WorkBuddy) success = $"已配置 {selectedModels!.Count} 个蜂桥模型。请在 WorkBuddy「新建任务」中选择一个蜂桥模型，后续新任务可沿用该选择。";
            await CommitAsync(preview, "正在写入配置…", success, token);
            if (tool == DesktopTool.Claude)
            {
                claudeImportKey = null;
                await ShowClaudeGuideAsync(restore: false, token);
            }
        }
    });

    private Task RestoreAsync(DesktopTool tool) => RunOperationAsync(async token =>
    {
        if (tool == DesktopTool.Claude) await EnsureHomeAsync(token);
        CancelRefresh();
        Feedback.IsOpen = false;
        if (tool == DesktopTool.Claude && desktop.ClaudeNeedsGuide(restore: true))
        {
            await ShowClaudeGuideAsync(restore: true, token);
            return;
        }

        SetProgress("正在读取恢复预览…");
        var preview = await desktop.PreviewRestoreAsync(tool, token);
        token.ThrowIfCancellationRequested();
        SetProgress(null);
        if (await ConfirmAsync($"恢复 {ToolName(tool)} 配置", preview.Description, "确认恢复", token))
        {
            await CommitAsync(preview, "正在恢复配置…", tool == DesktopTool.WorkBuddy ? "已移除蜂桥添加的模型。" : "已写回接入前的配置。", token);
            if (tool == DesktopTool.Claude) await ShowClaudeGuideAsync(restore: true, token);
        }
    });

    private async Task EnsureHomeAsync(CancellationToken token)
    {
        if (home is not null) return;
        SetProgress("正在检测工具和账户状态…");
        CancelRefresh();
        var result = await desktop.ReadHomeAsync(token);
        token.ThrowIfCancellationRequested();
        home = result;
        if (workspaceOwner != result.AccountId) ResetWorkspaceState();
        RenderHome();
        SetProgress(null);
    }

    private async Task CommitAsync(ChangePreview preview, string status, string success, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        committing = true;
        SetProgress(status);
        refreshAfterOperation = true;
        try
        {
            await preview.ConfirmAsync(token);
            if (!stopping) Notify(success, InfoBarSeverity.Success);
        }
        finally
        {
            committing = false;
            SetProgress(null);
            if (stopping) throw new OperationCanceledException();
        }
    }

    private async Task<(KeyChoice Key, string? Model, IReadOnlyList<WorkBuddyModel>? Models, bool Personal)?> ChooseConfigurationAsync(
        DesktopTool tool, bool export, string? hint, CancellationToken token)
    {
        var keyPicker = new ComboBox
        {
            Header = "API Key", HorizontalAlignment = HorizontalAlignment.Stretch, PlaceholderText = "选择可用的 API Key",
            DisplayMemberPath = nameof(KeyChoice.Label), IsEnabled = false
        };
        var modelPicker = new ComboBox
        {
            Header = "模型", HorizontalAlignment = HorizontalAlignment.Stretch, PlaceholderText = "请先选择 API Key",
            DisplayMemberPath = nameof(ModelOption.Label), IsEnabled = false
        };
        var manualModel = new TextBox
        {
            Header = "模型 ID", PlaceholderText = "填写模型 ID 或别名", Visibility = Visibility.Collapsed,
            IsSpellCheckEnabled = false, IsTextPredictionEnabled = false
        };
        var modelError = DialogText("");
        modelError.Visibility = Visibility.Collapsed;
        AutomationProperties.SetLiveSetting(modelError, AutomationLiveSetting.Polite);
        var refreshKeys = new Button { Content = "重新读取 API Key", Visibility = Visibility.Collapsed };
        var refreshModels = new Button { Content = "重新读取模型", Visibility = Visibility.Collapsed };
        var message = DialogText("");
        AutomationProperties.SetLiveSetting(message, AutomationLiveSetting.Polite);
        var panel = new StackPanel { Spacing = 10 };
        if (!string.IsNullOrWhiteSpace(hint)) panel.Children.Add(DialogText(hint));
        if (export) panel.Children.Add(DialogText("保存官方导入格式的 JSON 后，在 Claude 中填写此处所选的 API Key。"));
        panel.Children.Add(keyPicker);
        panel.Children.Add(refreshKeys);
        var personal = new CheckBox { Content = @"个人版，允许写入 %USERPROFILE%\.workbuddy\models.json" };
        WorkBuddyPicker? workBuddyPicker = null;
        if (tool == DesktopTool.WorkBuddy)
        {
            var card = ToolCardFor(tool);
            workBuddyPicker = new WorkBuddyPicker(card?.WorkBuddy);
            panel.Children.Add(workBuddyPicker.Panel);
            if (card?.SupportsModelEdit == true)
            {
                personal.IsChecked = true;
                panel.Children.Add(personal);
                panel.Children.Add(DialogText("文件会明文保存所选 Key。默认开启工具调用，不支持的模型请展开列表取消勾选。取消勾选个人版可查看手动配置步骤。"));
            }
        }
        else panel.Children.Add(modelPicker);
        if (tool == DesktopTool.Claude)
        {
            panel.Children.Add(manualModel);
            panel.Children.Add(modelError);
        }
        panel.Children.Add(refreshModels);
        panel.Children.Add(message);
        var dialog = CreateDialog(export ? "准备 Claude 导入文件" : $"配置 {ToolName(tool)}", panel,
            export ? "选择保存位置" : "查看配置预览");
        dialog.IsPrimaryButtonEnabled = false;
        if (workBuddyPicker != null) workBuddyPicker.OnChange = enabled => dialog.IsPrimaryButtonEnabled = enabled;
        using var dialogCancellation = CancellationTokenSource.CreateLinkedTokenSource(token);
        CancellationTokenSource? modelRequest = null;
        Task keyRead = Task.CompletedTask;
        Task modelRead = Task.CompletedTask;
        bool changingKeys = false;

        keyPicker.SelectionChanged += (_, _) => StartModelRead();
        modelPicker.SelectionChanged += (_, _) =>
        {
            var choice = modelPicker.SelectedItem as ModelOption;
            manualModel.Visibility = VisibilityFor(choice?.IsManual == true);
            dialog.IsPrimaryButtonEnabled = choice is not null;
            SetText(modelError, null);
        };
        dialog.PrimaryButtonClick += (_, args) =>
        {
            if (modelPicker.SelectedItem is not ModelOption { IsManual: true }) return;
            var model = manualModel.Text.Trim();
            if (Encoding.UTF8.GetByteCount(model) is >= 1 and <= 256 && !model.Any(char.IsControl)) return;
            args.Cancel = true;
            SetText(modelError, "请输入有效的模型 ID，长度须为 1 到 256 字节。");
            manualModel.Focus(FocusState.Programmatic);
        };
        manualModel.TextChanged += (_, _) => SetText(modelError, null);
        refreshKeys.Click += (_, _) => StartKeyRead();
        refreshModels.Click += (_, _) =>
        {
            if (modelRead.IsCompleted) StartModelRead();
        };
        dialog.Opened += (_, _) => StartKeyRead();
        dialog.Closing += (_, _) => dialogCancellation.Cancel();

        ContentDialogResult result;
        try { result = await ShowDialogAsync(dialog, token); }
        finally
        {
            dialogCancellation.Cancel();
            // Drain reads after the dialog closes so old results cannot affect a new account or dialog.
            await Task.WhenAll(keyRead, modelRead);
        }
        token.ThrowIfCancellationRequested();
        if (result == ContentDialogResult.Primary && keyPicker.SelectedItem is KeyChoice selected)
        {
            if (workBuddyPicker != null && workBuddyPicker.Selected is { Count: > 0 } selections)
                return (selected, null, selections, personal.IsChecked == true);
            if (modelPicker.SelectedItem is ModelOption model)
                return (selected, model.IsManual ? manualModel.Text.Trim() : model.Id, null, false);
        }
        return null;

        void StartKeyRead()
        {
            if (!dialogCancellation.IsCancellationRequested && keyRead.IsCompleted && modelRead.IsCompleted)
                keyRead = ReadKeysAsync();
        }

        void StartModelRead()
        {
            if (changingKeys || dialogCancellation.IsCancellationRequested || keyPicker.SelectedItem is not KeyChoice key) return;
            modelRequest?.Cancel();
            modelRead = ReadModelsAsync(key, modelRead);
        }

        async Task ReadKeysAsync()
        {
            var ct = dialogCancellation.Token;
            changingKeys = true;
            keyPicker.IsEnabled = false;
            keyPicker.ItemsSource = null;
            ResetModels();
            refreshKeys.Visibility = Visibility.Collapsed;
            message.Text = "正在读取可用的 API Key…";
            try
            {
                var keys = await desktop.ListKeysAsync(ct);
                ct.ThrowIfCancellationRequested();
                keyPicker.ItemsSource = keys;
                keyPicker.IsEnabled = keys.Count > 0;
                refreshKeys.Visibility = VisibilityFor(keys.Count == 0);
                message.Text = keys.Count == 0 ? "没有可用的 API Key。请在蜂桥控制台启用或创建后重试。" : "";
            }
            catch (Exception error) when (!ct.IsCancellationRequested)
            {
                if (RequiresReconnect(error)) InvalidateAccount(UserMessage(error));
                message.Text = UserMessage(error);
                refreshKeys.Visibility = Visibility.Visible;
            }
            catch (Exception) when (ct.IsCancellationRequested) { }
            finally { changingKeys = false; }
            if (!ct.IsCancellationRequested && keyPicker.IsEnabled)
            {
                keyPicker.SelectedIndex = 0;
                keyPicker.Focus(FocusState.Programmatic);
            }
        }

        async Task ReadModelsAsync(KeyChoice key, Task previousRead)
        {
            using var source = CancellationTokenSource.CreateLinkedTokenSource(dialogCancellation.Token);
            modelRequest = source;
            ResetModels();
            message.Text = "正在读取模型目录…";
            try
            {
                // Let the superseded read exit before starting the new request.
                await previousRead;
                source.Token.ThrowIfCancellationRequested();
                var choices = await desktop.ListModelsAsync(tool, key.Id, source.Token);
                source.Token.ThrowIfCancellationRequested();
                if (workBuddyPicker != null)
                {
                    workBuddyPicker.Load(choices.Models);
                    refreshModels.Visibility = VisibilityFor(choices.Models.Count == 0);
                    message.Text = choices.Models.Count == 0 ? "此 Key 暂无可选模型。" : "";
                    return;
                }
                var items = new List<ModelOption>();
                if (choices.CanKeepDefault)
                    items.Add(new(tool == DesktopTool.Codex ? "沿用 Codex 设置" : "自动发现", null));
                items.AddRange(choices.Models.Select(id => new ModelOption(id, id)));
                if (tool == DesktopTool.Claude) items.Add(new("手动填写模型", null, IsManual: true));
                modelPicker.ItemsSource = items;
                modelPicker.IsEnabled = items.Count > 0;
                if (items.Count > 0)
                {
                    modelPicker.PlaceholderText = "从模型目录选择";
                    if (choices.CanKeepDefault) modelPicker.SelectedIndex = 0;
                }
                refreshModels.Visibility = VisibilityFor(items.Count == 0);
                message.Text = items.Count == 0 ? "此 API Key 的模型目录没有可选模型。" : "";
            }
            catch (Exception error) when (!source.IsCancellationRequested)
            {
                if (RequiresReconnect(error)) InvalidateAccount(UserMessage(error));
                message.Text = UserMessage(error);
                refreshModels.Visibility = Visibility.Visible;
            }
            catch (Exception) when (source.IsCancellationRequested) { }
            finally
            {
                if (ReferenceEquals(modelRequest, source)) modelRequest = null;
            }
        }

        void ResetModels()
        {
            manualModel.Text = "";
            manualModel.Visibility = Visibility.Collapsed;
            workBuddyPicker?.Load([]);
            modelPicker.ItemsSource = null;
            modelPicker.IsEnabled = false;
            modelPicker.PlaceholderText = "请先选择 API Key";
            dialog.IsPrimaryButtonEnabled = false;
            refreshModels.Visibility = Visibility.Collapsed;
        }
    }

    private async Task ExportClaudeAsync(KeyChoice key, string? model, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        var picker = new FileSavePicker(AppWindow.Id)
        {
            SuggestedFileName = "BeeBridge-Claude-Desktop.json",
            DefaultFileExtension = ".json",
            SuggestedStartLocation = PickerLocationId.Downloads,
            SettingsIdentifier = "ClaudeProfileExport"
        };
        picker.FileTypeChoices.Add("JSON 配置文件", new List<string> { ".json" });
        var file = await picker.PickSaveFileAsync().AsTask(token);
        token.ThrowIfCancellationRequested();
        if (file is null) return;
        SetProgress("正在导出 Claude 配置…");
        refreshAfterOperation = true;
        await desktop.ExportClaudeProfileAsync(file.Path, key.Id, model, token);
        token.ThrowIfCancellationRequested();
        claudeImportKey = key;
        SetProgress(null);
        Notify("Claude 导入文件已保存，请在 Claude 中导入并应用。", InfoBarSeverity.Informational);
        await ShowClaudeGuideAsync(restore: false, token, key);
    }

    private async Task ShowClaudeGuideAsync(bool restore, CancellationToken token, KeyChoice? key = null)
    {
        while (await ShowClaudeGuidePageAsync(restore, token, canReveal: key is not null && SignedIn) && key is not null)
            await ShowSecretAsync(key, token);
    }

    private async Task<bool> ShowClaudeGuidePageAsync(bool restore, CancellationToken token, bool canReveal)
    {
        var instructions = DialogText("");
        instructions.IsTextSelectionEnabled = true;
        var link = new HyperlinkButton { Content = "查看 Claude 官方操作说明" };
        var status = DialogText("");
        status.Visibility = Visibility.Collapsed;
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(status);

        string openLabel = ToolActionLabel(DesktopTool.Claude);
        var dialog = CreateDialog(restore ? "切回 Claude 原配置" : "Claude 配置步骤", panel, openLabel);
        dialog.CloseButtonText = "关闭";
        var wrappingLabel = Navigation.Resources["WrappingButtonLabel"];
        dialog.PrimaryButtonStyle = new Style(typeof(Button))
        {
            BasedOn = dialog.PrimaryButtonStyle,
            Setters = { new Setter(ContentControl.ContentTemplateProperty, wrappingLabel) }
        };
        dialog.SecondaryButtonStyle = new Style(typeof(Button))
        {
            Setters = { new Setter(ContentControl.ContentTemplateProperty, wrappingLabel) }
        };

        var guide = desktop.GetClaudeGuide(restore);
        Task openTask = Task.CompletedTask;
        bool hasAdvance = false;
        RenderGuide();
        dialog.PrimaryButtonClick += (_, args) =>
        {
            if (!hasAdvance)
            {
                OpenClicked(args);
                return;
            }

            args.Cancel = true;
            if (token.IsCancellationRequested) return;
            try
            {
                guide.Advance?.Invoke();
                refreshAfterOperation = true;
                guide = desktop.GetClaudeGuide(restore);
                RenderGuide();
                SetText(status, null);
            }
            catch (Exception error) { ShowGuideError(error); }
        };
        dialog.SecondaryButtonClick += (_, args) => OpenClicked(args);

        bool revealRequested = false;
        if (canReveal)
        {
            var reveal = new Button { Content = "短时显示所选 API Key" };
            reveal.Click += (_, _) =>
            {
                revealRequested = true;
                dialog.Hide();
            };
            panel.Children.Add(reveal);
        }
        panel.Children.Add(instructions);
        panel.Children.Add(link);

        ContentDialogResult result;
        try { result = await ShowDialogAsync(dialog, token); }
        finally { await openTask; }
        token.ThrowIfCancellationRequested();
        // The install action closes the guide before the installer can show its confirmation.
        if (result is ContentDialogResult.Primary or ContentDialogResult.Secondary)
            await InstallToolAsync(DesktopTool.Claude, token);
        return revealRequested;

        void RenderGuide()
        {
            instructions.Text = guide.Instructions;
            link.NavigateUri = guide.OfficialInstructions;
            hasAdvance = guide.Advance is not null && !string.IsNullOrWhiteSpace(guide.ActionLabel);
            dialog.PrimaryButtonText = hasAdvance ? guide.ActionLabel! : openLabel;
            dialog.SecondaryButtonText = hasAdvance ? openLabel : "";
            SetOpenEnabled(openTask.IsCompleted);
        }

        void OpenClicked(ContentDialogButtonClickEventArgs args)
        {
            args.Cancel = token.IsCancellationRequested || !openTask.IsCompleted;
            if (args.Cancel || ToolCardFor(DesktopTool.Claude)?.Installed == false) return;
            args.Cancel = true;
            openTask = OpenClaudeAsync();
        }

        async Task OpenClaudeAsync()
        {
            SetText(status, null);
            SetOpenEnabled(false);
            try { await desktop.OpenAsync(DesktopTool.Claude, token: token); }
            catch (Exception error)
            {
                if (!stopping && !token.IsCancellationRequested && ReferenceEquals(activeDialog, dialog)) ShowGuideError(error);
            }
            finally { SetOpenEnabled(true); }
        }

        void SetOpenEnabled(bool enabled)
        {
            dialog.IsPrimaryButtonEnabled = hasAdvance || enabled;
            dialog.IsSecondaryButtonEnabled = enabled;
        }

        void ShowGuideError(Exception error)
        {
            SetText(status, UserMessage(error));
            status.StartBringIntoView();
        }
    }

    private async Task ShowSecretAsync(KeyChoice key, CancellationToken token, bool workBuddy = false)
    {
        SetProgress("正在读取所选 API Key…");
        var text = DialogText(await desktop.RevealSelectedKeyAsync(key.Id, token));
        SetProgress(null);
        // This view has no selection or copy command. Drop the UI's value as soon as the dialog closes.
        AutomationProperties.SetAccessibilityView(text, AccessibilityView.Raw);
        var panel = new StackPanel { Spacing = 10 };
        panel.Children.Add(DialogText(workBuddy ? "请在 WorkBuddy 中填写此 Key。此窗口在 90 秒后关闭。" : "请在 Claude 的 Gateway API key 字段手动输入。此窗口在 90 秒后关闭。"));
        panel.Children.Add(text);
        var dialog = CreateDialog("所选 API Key", panel);
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromSeconds(90);
        timer.IsRepeating = false;
        timer.Tick += (_, _) => dialog.Hide();
        dialog.Opened += (_, _) => timer.Start();
        try { await ShowDialogAsync(dialog, token); }
        finally
        {
            timer.Stop();
            text.Text = "";
            dialog.Content = null;
        }
        token.ThrowIfCancellationRequested();
    }

    private async void ContextClicked(object sender, RoutedEventArgs args) => await RunOperationAsync(async token =>
    {
        CodexContext context;
        string? readError = null;
        try { context = desktop.ReadCodexContext(); }
        catch (Exception error) when (error is IOException or InvalidOperationException or System.Text.Json.JsonException)
        {
            context = new("", "", "");
            readError = UserMessage(error);
        }
        var save = new TextBlock { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
        AutomationProperties.SetLiveSetting(save, AutomationLiveSetting.Polite);
        SetText(save, readError);
        var config = ContextField("配置目录（CODEX_HOME）", context.ConfigDirectory, "留空时使用默认目录");
        var project = ContextField("项目目录", context.ProjectDirectory, "可选");
        var profile = new TextBox { Header = "Profile", Text = context.Profile, PlaceholderText = "可选", MaxLength = 128 };
        var panel = new StackPanel { Spacing = 12 };
        panel.Children.Add(config.Panel);
        panel.Children.Add(project.Panel);
        panel.Children.Add(profile);
        panel.Children.Add(save);
        var dialog = CreateDialog("Codex 配置位置", panel, "保存");

        Task picking = Task.CompletedTask;
        config.Browse.Click += (_, _) => picking = PickAsync(config.Field);
        project.Browse.Click += (_, _) => picking = PickAsync(project.Field);
        dialog.PrimaryButtonClick += (_, args) =>
        {
            if (!picking.IsCompleted || token.IsCancellationRequested)
            {
                args.Cancel = true;
                return;
            }
            try
            {
                CancelRefresh();
                desktop.SaveCodexContext(new(config.Field.Text, project.Field.Text, profile.Text));
                refreshAfterOperation = true;
                Notify("Codex 配置位置已保存。", InfoBarSeverity.Success);
            }
            catch (Exception error)
            {
                SetText(save, UserMessage(error));
                args.Cancel = true;
            }
        };
        try { await ShowDialogAsync(dialog, token); }
        finally { await picking; }

        async Task PickAsync(TextBox field)
        {
            config.Browse.IsEnabled = project.Browse.IsEnabled = false;
            dialog.IsPrimaryButtonEnabled = false;
            try
            {
                var picker = new FolderPicker(AppWindow.Id);
                var folder = await picker.PickSingleFolderAsync().AsTask(token);
                if (!token.IsCancellationRequested && Equals(activeDialog, dialog) && folder?.Path is string path) field.Text = path;
            }
            catch (Exception error) when (!token.IsCancellationRequested) { SetText(save, UserMessage(error)); }
            catch (Exception) when (token.IsCancellationRequested) { }
            finally
            {
                config.Browse.IsEnabled = project.Browse.IsEnabled = true;
                dialog.IsPrimaryButtonEnabled = true;
            }
        }
    });

    private static (Grid Panel, TextBox Field, Button Browse) ContextField(string header, string path, string placeholder)
    {
        var panel = new Grid { ColumnSpacing = 8 };
        panel.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        panel.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var field = new TextBox { Header = header, Text = path, PlaceholderText = placeholder };
        var browse = new Button { Content = "浏览…", VerticalAlignment = VerticalAlignment.Bottom };
        AutomationProperties.SetName(browse, "浏览" + header);
        Grid.SetColumn(browse, 1);
        panel.Children.Add(field);
        panel.Children.Add(browse);
        return (panel, field, browse);
    }

    private async Task<bool> ConfirmAsync(string title, string description, string action, CancellationToken token) =>
        await ShowDialogAsync(CreateDialog(title, DialogText(description), action), token) == ContentDialogResult.Primary;

    private static TextBlock DialogText(string content) => new() { Text = content, TextWrapping = TextWrapping.Wrap };

    private static ContentDialog CreateDialog(string title, UIElement content, string? primary = null)
    {
        var scroll = new ScrollViewer
        {
            Content = content, MaxHeight = 390, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        var dialog = new ContentDialog
        {
            Title = title,
            Content = scroll,
            PrimaryButtonText = primary ?? "",
            CloseButtonText = primary is null ? "关闭" : "取消",
            // WinUI applies AccentButtonStyle to the default button through a visual state.
            DefaultButton = primary is null ? ContentDialogButton.Close : ContentDialogButton.None
        };
        if (primary is not null)
        {
            dialog.PrimaryButtonStyle = (Style)Application.Current.Resources["AccentButtonStyle"];
            if (content is TextBlock)
            {
                // Give text-only confirmations a focus target before their buttons.
                scroll.IsTabStop = true;
                dialog.Opened += (_, _) => scroll.Focus(FocusState.Programmatic);
            }
        }
        return dialog;
    }

    private async Task<ContentDialogResult> ShowDialogAsync(ContentDialog dialog, CancellationToken token)
    {
        await loaded.Task.WaitAsync(token);
        token.ThrowIfCancellationRequested();
        dialog.XamlRoot = Root.XamlRoot;
        dialog.Language = "zh-CN";
        activeDialog = dialog;
        try
        {
            var result = await dialog.ShowAsync();
            token.ThrowIfCancellationRequested();
            return result;
        }
        finally { activeDialog = null; }
    }

    private sealed record ModelOption(string Label, string? Id, bool IsManual = false);
}
