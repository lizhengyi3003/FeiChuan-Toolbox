using System.Diagnostics;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using TunHotspot.Core;
using Windows.Storage.Pickers;

namespace TunHotspot;

public sealed partial class ConfigurationPage : UserControl, IDisposable
{
    private readonly Window _owner;
    private readonly bool _qa;
    private readonly DispatcherTimer _poll = new() { Interval = TimeSpan.FromMilliseconds(500) };
    private readonly CancellationTokenSource _lifetimeStop = new();
    private readonly List<Button> _actions = [];
    private readonly Button _apply, _restore, _recover, _confirmDns, _exportLog, _install, _previewAction;
    private KumiryoTemplate _template;
    private string _serializedTemplateJson = "";
    private KumiryoTarget? _target;
    private KumiryoPreview? _preview;
    private readonly KumiryoTemplateCatalog _catalog = KumiryoTemplateCatalog.CreateDefault();
    private readonly DispatcherTimer _freshnessTimer = new() { Interval = TimeSpan.FromMinutes(1) };
    private KumiryoTemplateSelection _selection = new(KumiryoTemplateOrigin.Bundled, KumiryoInstaller.Version);
    private KumiryoOnlineCheck _onlineCheck = new(KumiryoOnlineCheckState.NotChecked);
    private string? _job;
    private Process? _worker;
    private DateTimeOffset _launchTime;
    private bool _busy, _loaded, _disposed, _customTarget, _actionRunning;
    private bool _historyBlocked;
    private string _qaScenario = "current";
    private sealed record Row(string Title, string Detail);
    private sealed record HistoryRow(KumiryoReport Report)
    { public string Label => $"{Report.Started.ToLocalTime():MM-dd HH:mm} · {Report.Phase} · {Report.Id[..8]}"; }

    public ConfigurationPage(Window owner, bool qa = false)
    {
        _owner = owner; _qa = qa; InitializeComponent();
        _template = KumiryoConfigPlan.Embedded();
        var buttons = new FlowPanel();
        _previewAction = Add(buttons, "预览", "Configuration.Preview", Check);
        _previewAction.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        Add(buttons, "检查线上更新", "Configuration.CheckOnline", CheckOnline);
        Add(buttons, "重新检测", "Configuration.Refresh", async () =>
        {
            if (!_customTarget) await DetectClientAndTemplate();
            await Check();
        });
        _install = Add(buttons, $"安装或升级 Kumiryo {KumiryoInstaller.Version}", "Configuration.Install", OfferInstallation);
        _install.Visibility = Visibility.Collapsed;
        var applyButtons = new FlowPanel();
        _apply = Add(applyButtons, "应用设置…", "Configuration.Apply", Apply);
        ApplyActionHost.Content = applyButtons;
        var diagnosticButtons = new FlowPanel();
        Add(diagnosticButtons, "管理员核验", "Configuration.AdminCheck", AdministratorCheck);
        Add(diagnosticButtons, "核验运行状态", "Configuration.Verify", Verify);
        DiagnosticActionHost.Content = diagnosticButtons;
        var templateButtons = new FlowPanel();
        Add(templateButtons, "检查并选择线上模板", "Configuration.OnlineTemplate", UseOfficialTemplate);
        Add(templateButtons, "从本机捕获模板", "Configuration.Capture", CaptureTemplate);
        Add(templateButtons, "导入模板", "Configuration.Import", ImportTemplate);
        Add(templateButtons, "导出模板", "Configuration.Export", ExportTemplate);
        Add(templateButtons, "使用随包备用模板", "Configuration.Reset", async () =>
        {
            SetTemplate(KumiryoConfigPlan.Embedded(_target?.Version));
            _selection = new(KumiryoTemplateOrigin.Bundled, _template.SourceVersion);
            if (!_qa) KumiryoConfiguration.ClearSavedTemplate();
            await Check();
        });
        TemplateActionHost.Content = templateButtons;
        ActionHost.Content = buttons;
        var historyActions = new FlowPanel();
        _confirmDns = Add(historyActions, "确认保留当前 DNS", "Configuration.ConfirmDns", ConfirmCurrentDns);
        _confirmDns.Visibility = Visibility.Collapsed;
        _restore = Add(historyActions, "恢复所选备份", "Configuration.Restore", Restore);
        _recover = Add(historyActions, "恢复中断操作", "Configuration.Recover", Recover);
        _exportLog = Add(historyActions, "导出脱敏日志", "Configuration.ExportLog", ExportLog);
        Add(historyActions, "打开操作目录", "Configuration.OpenLogs", () => { if (!_qa) { Directory.CreateDirectory(KumiryoConfiguration.Root); Process.Start(new ProcessStartInfo(KumiryoConfiguration.Root) { UseShellExecute = true }); } return Task.CompletedTask; });
        HistoryActionHost.Content = historyActions;
        _poll.Tick += async (_, _) => await Poll();
        _freshnessTimer.Tick += (_, _) => ShowTemplateStatus();
        Loaded += async (_, _) => await InitializeAsync();
    }
    private async Task InitializeAsync()
    {
        if (_loaded || _disposed) return;
        _loaded = true;
        _freshnessTimer.Start();
        _actionRunning = true;
        UpdateButtons();
        try
        {
            if (!_qa)
            {
                try { await DetectClientAndTemplate(); }
                catch (OperationCanceledException) when (_disposed) { return; }
                catch (Exception ex) { if (_disposed) return; Tell("本机检测未完成", KumiryoConfiguration.SafeError(ex), InfoBarSeverity.Warning); }
            }
            await Check();
            if (_disposed) return;
            RefreshHistory();
            if (!_qa && KumiryoConfiguration.PendingOperation() is KumiryoReport pending)
            {
                if (pending.NeedsDnsReview)
                {
                    Tell(pending.Phase, KumiryoConfiguration.DnsReviewPrompt, InfoBarSeverity.Warning);
                    return;
                }
                _job = pending.Id;
                if (!pending.Finished && KumiryoConfiguration.WorkerAlive(pending)) { SetBusy(true); _poll.Start(); }
                else Tell("发现中断的操作", "请在下方选择该记录并恢复；新注入会等待这条记录处理完毕。", InfoBarSeverity.Warning);
            }
            else if (!_qa && _target is not null && KumiryoInstaller.ShouldOffer(_target))
            {
                try { await OfferInstallation(); }
                catch (Exception ex) { Tell("Kumiryo 安装未完成", KumiryoConfiguration.SafeError(ex), InfoBarSeverity.Error); }
            }
        }
        catch (OperationCanceledException) when (_disposed) { }
        catch (Exception ex)
        {
            if (!_disposed)
            {
                StatusTitle.Text = "检查未完成";
                StatusDetail.Text = "本次未生成可用预览，请查看错误提示后重新预览。";
                Tell("配置页面首次检查未完成", KumiryoConfiguration.SafeError(ex), InfoBarSeverity.Warning);
            }
        }
        finally
        {
            _actionRunning = false;
            if (!_disposed) UpdateButtons();
        }
    }
    private async Task DetectClientAndTemplate()
    {
        CancellationToken cancellationToken = _lifetimeStop.Token;
        var target = await KumiryoTemplateStatus.ReadForPageAsync(KumiryoConfiguration.Discover, cancellationToken);
        if (_disposed) return;
        _target = target;
        var savedTemplate = await KumiryoTemplateStatus.ReadForPageAsync(() => KumiryoConfiguration.SavedTemplate(target.Version), cancellationToken);
        if (_disposed) return;
        SetTemplate(savedTemplate ?? KumiryoConfigPlan.Embedded(target.Version));
        _selection = new(savedTemplate is null ? KumiryoTemplateOrigin.Bundled : KumiryoTemplateOrigin.Local, _template.SourceVersion);
        try
        {
            var result = await ResolveOnline();
            if (!_disposed && savedTemplate is null) SelectOfficial(result);
        }
        catch (Exception error) when (error is IOException or HttpRequestException or CryptographicException or JsonException or UnauthorizedAccessException)
        {
            _onlineCheck = _catalog.CheckStatus;
        }
    }
    private async Task<KumiryoTemplateCatalogResult> ResolveOnline()
    {
        _onlineCheck = _onlineCheck with { State = KumiryoOnlineCheckState.Checking };
        ShowTemplateStatus();
        try { return await _catalog.ResolveAsync(_target!.Version, cancellationToken: _lifetimeStop.Token); }
        finally { _onlineCheck = _catalog.CheckStatus; if (!_disposed) ShowTemplateStatus(); }
    }
    private void SelectOfficial(KumiryoTemplateCatalogResult result)
    {
        SetTemplate(result.Template);
        _selection = new(result.FromCache ? KumiryoTemplateOrigin.VerifiedCache : KumiryoTemplateOrigin.OfficialOnline,
            result.Template.SourceVersion, result.Sequence, result.CatalogHash, result.PublishedAtUtc, result.Source);
    }
    private async Task CheckOnline()
    {
        if (_qa) return;
        _target ??= await KumiryoTemplateStatus.ReadForPageAsync(KumiryoConfiguration.Discover, _lifetimeStop.Token);
        if (_disposed) return;
        _ = await ResolveOnline();
        ShowTemplateStatus();
    }
    private async Task UseOfficialTemplate()
    {
        if (_qa) return;
        _target ??= await KumiryoTemplateStatus.ReadForPageAsync(KumiryoConfiguration.Discover, _lifetimeStop.Token);
        if (_disposed) return;
        var result = await ResolveOnline();
        if (_disposed) return;
        var details = new StackPanel { Spacing = 8 };
        details.Children.Add(new TextBlock
        {
            Text = $"Kumiryo {_target.Version} · 目录序号 {result.Sequence} · {(result.FromCache ? "本机已验证缓存" : result.Source)}",
            TextWrapping = TextWrapping.Wrap
        });
        details.Children.Add(new TextBlock
        {
            Text = "签名、模板摘要和设置结构均已通过核验。选择后仅更新本次预览目标，应用设置需要另行确认。在线检查结果及时间在页面单独显示。",
            TextWrapping = TextWrapping.Wrap
        });
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = "使用线上官方模板",
            Content = details,
            PrimaryButtonText = "使用并查看预览",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || _disposed) return;

        SelectOfficial(result);
        await Check();
        Tell("预览目标已切换", "当前设置尚未应用，持久设置检查与在线目录检查分别显示。", InfoBarSeverity.Informational);
    }
    private async Task OfferInstallation()
    {
        if (_qa || _busy || _disposed || _target is null || !KumiryoInstaller.ShouldOffer(_target)) return;
        if (KumiryoConfiguration.PendingOperation() is { } pending)
        {
            Tell("已有配置操作待处理", pending.NeedsDnsReview ? KumiryoConfiguration.DnsReviewPrompt :
                "请先完成或恢复之前的配置操作，再安装或升级 Kumiryo。", InfoBarSeverity.Warning);
            return;
        }
        SetBusy(true);
        try
        {
            string action = string.IsNullOrEmpty(_target.Executable) ? "安装" : "升级";
            var dialog = new ContentDialog
            {
                XamlRoot = XamlRoot, Title = $"{action} Kumiryo {KumiryoInstaller.Version}",
                Content = "工具箱将校验并启动随包提供的 Kumiryo 安装向导。升级可能短暂中断代理或热点。",
                PrimaryButtonText = $"开始{action}", CloseButtonText = "稍后", DefaultButton = ContentDialogButton.Close
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary || _disposed) return;
            StatusTitle.Text = "正在等待 Kumiryo 安装向导完成";
            _target = await Task.Run(KumiryoInstaller.InstallOrUpdateAsync);
            if (_disposed) return;
            _customTarget = false;
            await DetectClientAndTemplate();
            Tell("Kumiryo 安装完成", "如尚未登录，请先在 Kumiryo 初始化后重新检测设置。", InfoBarSeverity.Success);
        }
        finally
        {
            if (!_disposed) { SetBusy(false); await Check(); }
        }
    }
    private Button Add(Panel panel, string label, string id, Func<Task> run)
    {
        var button = new Button { Content = label };
        AutomationProperties.SetAutomationId(button, id);
        button.Click += async (_, _) =>
        {
            if (_actionRunning || _disposed) return;
            _actionRunning = true; UpdateButtons();
            try { await run(); }
            catch (Exception ex)
            {
                if (!_disposed)
                {
                    var incident = new DiagnosticLog(AppLog.DataRoot).Record("Kumiryo：" + label, ex);
                    Tell("操作未完成", KumiryoConfiguration.SafeError(ex) + $"\n错误编号：{incident.Id}\n日志：{incident.LogPath}", InfoBarSeverity.Error);
                }
            }
            finally { _actionRunning = false; if (!_disposed) UpdateButtons(); }
        };
        _actions.Add(button); panel.Children.Add(button); return button;
    }
    private async Task Check()
    {
        if (_busy || _disposed) return;
        ShowTemplateStatus();
        if (_qa)
        {
            _target = new() { Executable = @"C:\Apps\Kumiryo\kumiryo.exe", Preferences = @"C:\Users\Example\AppData\Roaming\com.kumiryo\Kumiryo\shared_preferences.json", Version = "0.2.6" };
            SetTemplate(KumiryoConfigPlan.Embedded("0.2.6"));
            var config = (JsonObject)_template.Settings.DeepClone();
            if (_qaScenario == "differences") config["patchClashConfig"]!["tun"]!["enable"] = false;
            _preview = new() { Target = _target, Rules = 95, Checks = KumiryoConfiguration.VerifyModules(config, _template),
                Differences = KumiryoConfigPlan.Differences(config, _template),
                UnmanagedTargetFieldCount = KumiryoConfigPlan.UnmanagedTargetFieldCount(config, _template),
                PolicyPreservedArrayCount = KumiryoConfigPlan.PolicyPreservedArrayCount(config, _template) };
            ConfigureQaStatus();
            ShowTemplateStatus();
        }
        else
        {
            var target = _target;
            var template = _template;
            var preview = await KumiryoTemplateStatus.ReadForPageAsync(
                () => KumiryoConfiguration.Preview(target ?? KumiryoConfiguration.Discover(), template), _lifetimeStop.Token);
            if (_disposed) return;
            _target = preview.Target;
            _preview = preview;
        }
        if (TemplateJsonExpander.IsExpanded) RefreshTemplateJson();
        _install.Visibility = !_qa && _target is not null && KumiryoInstaller.ShouldOffer(_target)
            ? Visibility.Visible : Visibility.Collapsed;
        ExecutablePath.Text = _target?.Executable ?? ""; PreferencesPath.Text = _target?.Preferences ?? "";
        BlockingReasons.Text = string.Join("\n", _preview.Blocks.Select(x => "• " + x));
        StatusTitle.Text = KumiryoTemplateStatus.SettingsTitle(_preview);
        StatusDetail.Text = PreviewCoverageDetail(_preview);
        ShowChecks(_preview.Checks);
        DifferenceItems.ItemsSource = _preview.Differences.Take(200).Select(x => $"{x.Path}\n{x.Before} → {x.After}").ToList();
        UpdateButtons();
    }
    private async Task Verify()
    {
        await Check(); if (_disposed || _qa || _target is null || _preview?.CanApply != true) return;
        var runtime = await KumiryoTemplateStatus.ReadForPageAsync(() =>
        {
            using var client = new KumiryoClient();
            return client.Runtime(_target, _template);
        }, _lifetimeStop.Token);
        if (_disposed) return;
        ShowChecks(_preview.Checks.Concat(runtime));
        StatusTitle.Text = KumiryoTemplateStatus.SettingsTitle(_preview) + " · " + KumiryoTemplateStatus.RuntimeSummary(runtime);
        StatusDetail.Text = PreviewCoverageDetail(_preview) + " 本次只读核验，没有退出客户端、写入设置或切换网络。";
    }
    private async Task Apply()
    {
        if (_qa || _busy) return; await Check();
        if (_disposed) return;
        if (_preview is { NeedsAdministrator: true } && UseAdministrator.IsChecked == true) await AdministratorCheck();
        if (_disposed || _preview is not { CanApply: true }) return;
        bool same = _preview.Differences.Count == 0;
        var content = new StackPanel { Spacing = 12 };
        content.Children.Add(new TextBlock { Text = $"仅按所选模板声明字段更新，处理 {_preview.Differences.Count} 处差异，目标规则共 {_preview.Rules} 条。{KumiryoTemplateStatus.Coverage(_preview.UnmanagedTargetFieldCount, _preview.PolicyPreservedArrayCount)}", TextWrapping = TextWrapping.Wrap });
        string rulePolicy = _template.PreserveExistingRules ? "目标电脑已有自定义规则时保留原规则列表。" : "自定义规则按预览替换。";
        string dnsPolicy = _template.PreserveDnsSelection ? "保留本机非空的默认、常规和代理服务器 DNS 选择列表。" : "";
        content.Children.Add(new TextBlock { Text = $"目标设置按预览更新。{rulePolicy}{dnsPolicy}账号、登录凭据、订阅及当前订阅选择保留。", TextWrapping = TextWrapping.Wrap });
        content.Children.Add(new TextBlock { Text = "执行时会自动退出并重新打开 Kumiryo，代理可能短暂中断。先建立当前用户加密备份，失败尝试恢复；后续设置冲突会停止恢复并保留记录。", TextWrapping = TextWrapping.Wrap });
        var uiFallback = UiStopFallbackOption(); content.Children.Add(uiFallback);
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = same ? "所选模板声明字段已一致，可核验或重新加载" : "确认 Kumiryo 配置变更", PrimaryButtonText = same ? "备份后重新加载" : "确认并执行", SecondaryButtonText = same ? "仅核验" : "", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close, Content = content };
        var choice = await dialog.ShowAsync();
        if (_disposed) return;
        if (choice == ContentDialogResult.Secondary) { await Verify(); return; }
        if (choice != ContentDialogResult.Primary) return;
        await Launch(KumiryoConfiguration.Create(_preview, _template, allowUiStopFallback: uiFallback.IsChecked == true), false);
    }
    private void ShowAdministratorState(KumiryoAdministratorState state)
    {
        if (_disposed) return;
        Notice.IsOpen = false;
        _preview = state.Preview;
        StatusTitle.Text = state.Title;
        StatusDetail.Text = state.Preview is { } preview
            ? $"{KumiryoTemplateStatus.AdministratorDifferences(preview)}{PreviewCoverageDetail(preview)} 本次只读核验。"
            : "差异数暂不可用。";
        BlockingReasons.Text = state.BlockingReasons;
        ShowChecks(state.Preview?.Checks ?? []);
        DifferenceItems.ItemsSource = state.Preview?.Differences.Take(200)
            .Select(x => $"{x.Path}\n{x.Before} → {x.After}").ToList();
        UpdateButtons();
    }

    private async Task AdministratorCheck()
    {
        if (_qa || _busy || _disposed) return;
        SetBusy(true);
        ShowAdministratorState(KumiryoAdministratorState.Waiting);
        try
        {
            if (_target is null) throw new InvalidOperationException("请选择客户端并重新预览。");
            string id = KumiryoConfiguration.CreateAdministratorPreview(_target, _template);
            var start = new ProcessStartInfo(AdminClient.EnginePath) { UseShellExecute = true, Verb = "runas", WindowStyle = ProcessWindowStyle.Hidden };
            foreach (string value in new[] { "--kumiryo-preview", id, "--owner", Contract.Sid }) start.ArgumentList.Add(value);
            using var process = await Task.Run(() => Process.Start(start)) ?? throw new IOException("管理员核验未启动。");
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(60)); await process.WaitForExitAsync(timeout.Token);
            if (_disposed) return;
            if (process.ExitCode == 43) throw new InvalidOperationException("管理员授权必须使用发起操作的同一 Windows 账户，未读取其他账户配置。");
            if (process.ExitCode != 0) throw new InvalidOperationException("管理员核验未完成，未执行配置修改。请核对标准配置目录及客户端安装。");
            ShowAdministratorState(KumiryoAdministratorState.Completed(KumiryoConfiguration.ReadAdministratorPreview(id)));
        }
        catch (Exception ex) { ShowAdministratorState(KumiryoAdministratorState.Failed(ex)); }
        finally { if (!_disposed) SetBusy(false); }
    }
    private async Task Launch(string id, bool recover)
    {
        if (_disposed) { if (!recover) KumiryoConfiguration.CancelUnstarted(id); return; }
        bool administrator = UseAdministrator.IsChecked == true;
        if (Contract.Elevated && !administrator) { if (!recover) KumiryoConfiguration.CancelUnstarted(id); throw new InvalidOperationException("工具箱当前以管理员运行，普通执行请先正常打开工具箱。"); }
        string engine = AdminClient.EnginePath;
        if (!File.Exists(engine)) { if (!recover) KumiryoConfiguration.CancelUnstarted(id); RefreshHistory(id); throw new FileNotFoundException("配置工作组件缺失，请重新解压完整程序目录或修复安装。"); }
        KumiryoConfiguration.SetCaller(id, recovery: recover);
        var start = new ProcessStartInfo(engine) { UseShellExecute = administrator, CreateNoWindow = !administrator, WorkingDirectory = Path.GetDirectoryName(engine)!, WindowStyle = ProcessWindowStyle.Hidden };
        if (administrator) start.Verb = "runas";
        foreach (string value in new[] { recover ? "--kumiryo-recover" : "--kumiryo-job", id, "--owner", Contract.Sid }) start.ArgumentList.Add(value);
        _worker?.Dispose(); _worker = null; _launchTime = DateTimeOffset.UtcNow;
        SetBusy(true); OperationProgress.Value = 0; StatusTitle.Text = administrator ? "等待 Windows 管理员授权" : "正在启动配置工作组件";
        StatusDetail.Text = "执行组件启动前不写入客户端配置；请处理 Windows 授权窗口。";
        try
        {
            var worker = await Task.Run(() => Process.Start(start)) ?? throw new IOException("配置工作组件未能启动。");
            // The independent transaction and its recovery watcher own completion.
            if (_disposed) { worker.Dispose(); return; }
            _worker = worker;
        }
        catch (System.ComponentModel.Win32Exception ex) when (ex.NativeErrorCode == 1223)
        { if (!recover) KumiryoConfiguration.CancelUnstarted(id, true); if (_disposed) return; SetBusy(false); RefreshHistory(id); Tell("管理员授权已取消", "尚未执行本次配置操作。", InfoBarSeverity.Warning); return; }
        catch { if (!recover) KumiryoConfiguration.CancelUnstarted(id); if (!_disposed) { SetBusy(false); RefreshHistory(id); } throw; }
        _job = id; RefreshHistory(id); SetBusy(true); _poll.Start();
        AppLog.Write("kumiryo-operation-started", new { id, recover, administrator });
    }
    private async Task Poll()
    {
        if (_disposed || _job is null) return;
        try
        {
            var report = KumiryoConfiguration.ReadReport(_job); if (report is null) return;
            bool workerExited = _worker is not null && !WorkerExists(_worker.Id);
            if (workerExited && !report.WriteStarted)
            {
                try { if (_worker!.ExitCode == 43) { KumiryoConfiguration.CancelUnstarted(_job, wrongAccount: true); report = KumiryoConfiguration.ReadReport(_job)!; } }
                catch (Exception ex) when (ex is InvalidOperationException or System.ComponentModel.Win32Exception) { }
            }
            StatusTitle.Text = report.Phase; StatusDetail.Text = report.Summary;
            OperationProgress.Value = report.Progress; ShowChecks(report.Checks); ShowReport(report);
            if (report.Finished && (report.Updated >= _launchTime || _worker is null))
            {
                _poll.Stop(); SetBusy(false); RefreshHistory(report.Id);
                Tell(report.Phase, report.Summary, report.Success ? report.RuntimeComplete ? InfoBarSeverity.Success : InfoBarSeverity.Warning : report.Restored ? InfoBarSeverity.Warning : InfoBarSeverity.Error);
                _worker?.Dispose(); _worker = null;
                AppLog.Write("kumiryo-operation-finished", new { report.Id, report.Success, report.FileComplete, report.RuntimeComplete, report.Restored });
            }
            else if (workerExited && !KumiryoConfiguration.WorkerAlive(report))
            {
                _worker?.Dispose(); _worker = null;
                _poll.Stop(); SetBusy(false); RefreshHistory(report.Id);
                Tell("操作进程已经退出", "独立观察进程会检查是否需要恢复；也可以选择此记录，点击“恢复中断操作”。", InfoBarSeverity.Warning);
            }
        }
        catch (IOException) { }
        catch (Exception ex) { _poll.Stop(); SetBusy(false); Tell("无法读取操作进度", KumiryoConfiguration.SafeError(ex), InfoBarSeverity.Error); }
        await Task.CompletedTask;
    }
    private static bool WorkerExists(int pid)
    {
        try { using var process = Process.GetProcessById(pid); return true; }
        catch (ArgumentException) { return false; }
    }
    private void SetBusy(bool busy)
    {
        _busy = busy; OperationProgress.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
        ChooseExe.IsEnabled = ChoosePreferences.IsEnabled = !busy && !_qa; UpdateButtons();
    }
    private void UpdateButtons()
    {
        if (_disposed) return;
        foreach (var button in _actions) button.IsEnabled = !_busy && !_actionRunning && !_qa;
        _previewAction.IsEnabled = !_busy && !_actionRunning;
        _install.IsEnabled = !_qa && !_busy && !_actionRunning && !_historyBlocked;
        _apply.IsEnabled = !_qa && !_busy && !_actionRunning && !_historyBlocked && (_preview?.CanApply == true || _preview is { NeedsAdministrator: true } && UseAdministrator.IsChecked == true && _preview.Blocks.Count == 0);
        UseAdministrator.IsEnabled = !_busy && !_actionRunning && !_qa;
        var selected = (OperationHistory.SelectedItem as HistoryRow)?.Report;
        _restore.IsEnabled = !_qa && !_busy && !_actionRunning && selected is { BackupReady: true, Written: true, Restored: false } && selected.Finished;
        _confirmDns.Visibility = selected?.NeedsDnsReview == true ? Visibility.Visible : Visibility.Collapsed;
        _confirmDns.IsEnabled = !_qa && !_busy && !_actionRunning && selected?.NeedsDnsReview == true;
        _recover.IsEnabled = !_qa && !_busy && !_actionRunning && selected is { BlocksNextOperation: true, NeedsDnsReview: false } &&
            !KumiryoConfiguration.WorkerAlive(selected);
        _exportLog.IsEnabled = !_qa && !_actionRunning && selected is not null;
    }
    private void ShowChecks(IEnumerable<KumiryoCheck> checks)
    {
        var ordered = KumiryoTemplateStatus.OrderChecks(checks);
        CheckSummary.Text = KumiryoTemplateStatus.CheckSummary(ordered);
        CheckItems.ItemsSource = ordered.Select(x => new Row($"{x.Name} · {x.State}", x.Detail)).ToList();
    }
    private static string PreviewCoverageDetail(KumiryoPreview preview) =>
        KumiryoTemplateStatus.SettingsBoundary + " " +
        KumiryoTemplateStatus.Coverage(preview.UnmanagedTargetFieldCount, preview.PolicyPreservedArrayCount);

    private void ShowTemplateStatus()
    {
        if (_disposed) return;
        TemplateLabel.Text = _selection.DisplayName;
        TemplateDetails.Text = $"适用客户端 {_selection.ClientVersion} · 本机客户端 {_target?.Version ?? "待识别"} · {(_selection.Sequence is long sequence ? $"目录序号 {sequence}" : "无官方目录序号")} · 9 个模块";
        var freshness = KumiryoTemplateStatus.Freshness(_selection, _onlineCheck, DateTimeOffset.UtcNow);
        OnlineStatus.Title = freshness.Title;
        OnlineStatus.Message = "";
        OnlineStatus.Severity = freshness.ConfirmedCurrent ? InfoBarSeverity.Success :
            _onlineCheck.State is KumiryoOnlineCheckState.Failed or KumiryoOnlineCheckState.Offline ? InfoBarSeverity.Warning : InfoBarSeverity.Informational;
        OnlineCheckDetails.Text = freshness.Detail;
        string published = _selection.PublishedAtUtc?.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss") ?? "无（随包或本机模板）";
        string attempt = _onlineCheck.AttemptedAtUtc?.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss") ?? "尚未检查";
        TemplateTimeDetails.Text = $"原模板名称：{_template.Name}\n原始采集时间：{_template.Captured.ToLocalTime():yyyy-MM-dd HH:mm:ss}\n所选目录发布时间：{published}\n最近检查发起时间：{attempt}\n所选来源：{_selection.Source}\n模板自定义规则：{(_template.Settings["globalAddedRules"] as JsonArray)?.Count ?? 0} 条（按保留策略比较本机设置）。";
    }
    internal async Task ConfigureQaScenario(string scenario)
    {
        if (!_qa) throw new InvalidOperationException("合成模板状态只用于隔离 QA。");
        if (scenario is not ("current" or "failed" or "offline" or "stale" or "custom" or "newer" or "differences"))
            throw new InvalidDataException("未知合成模板状态。");
        _qaScenario = scenario;
        await Check();
    }
    private void ConfigureQaStatus()
    {
        var now = DateTimeOffset.UtcNow;
        var checkedAt = _qaScenario == "stale" ? now.AddDays(-2) : now.AddMinutes(-2);
        var last = new KumiryoOnlineCatalog(_qaScenario == "newer" ? 4 : 3, new string('a', 64), "0.2.6", checkedAt, "fixture.invalid");
        _selection = new(_qaScenario == "custom" ? KumiryoTemplateOrigin.Local : KumiryoTemplateOrigin.VerifiedCache,
            "0.2.6", 3, new string('a', 64), now.AddDays(-1), "合成 QA，无真实下载");
        _onlineCheck = new(_qaScenario == "failed" ? KumiryoOnlineCheckState.Failed :
            _qaScenario == "offline" ? KumiryoOnlineCheckState.Offline : KumiryoOnlineCheckState.Succeeded, now, last);
        Notice.Title = "隔离界面验证"; Notice.Message = "使用合成配置，不读取本机 Kumiryo，不执行应用或联网。";
        Notice.Severity = InfoBarSeverity.Informational; Notice.IsOpen = true;
    }
    private void RefreshHistory(string? selectedId = null)
    {
        var rows = _qa ? new List<HistoryRow>() : KumiryoConfiguration.History().Select(x => new HistoryRow(x)).ToList();
        _historyBlocked = rows.Any(row => row.Report.BlocksNextOperation);
        string? previous = selectedId ?? (OperationHistory.SelectedItem as HistoryRow)?.Report.Id;
        OperationHistory.ItemsSource = rows; OperationHistory.SelectedItem = rows.FirstOrDefault(x => x.Report.Id == previous) ?? rows.FirstOrDefault(); UpdateButtons();
    }
    private void History_SelectionChanged(object sender, SelectionChangedEventArgs args)
    { if (_disposed) return; if (OperationHistory.SelectedItem is HistoryRow row) ShowReport(row.Report); if (_loaded) UpdateButtons(); }
    private void ShowReport(KumiryoReport report)
    {
        HistorySummary.Text = $"{report.Summary}\n执行权限：{report.ExecutionPrivilege}；本次所选模板声明字段或恢复范围：{(report.FileComplete ? "已核验" : "未完成或已撤回")}；运行状态核验：{(report.RuntimeComplete ? "已确认" : "仍有待核对项")}；原设置恢复：{(report.Restored ? "已核验" : "未执行或未完成")}。\n初始原件备份：{(report.InitialBackupReady ? "已建立并校验" : "未完成或旧记录未区分")}；写入恢复备份：{(report.BackupReady ? "已建立并校验" : "尚未进入写入准备")}。\n客户端退出：{report.ClientExitMethod}；界面兜底已授权：{report.UiStopFallbackAllowed}；实际使用：{report.UiStopFallbackUsed}。";
        LogItems.ItemsSource = report.Events.Select(x => $"{x.Time.ToLocalTime():HH:mm:ss} · {x.Phase}\n{x.Detail}").ToList();
    }
    private async Task ConfirmCurrentDns()
    {
        if (_qa || OperationHistory.SelectedItem is not HistoryRow { Report.NeedsDnsReview: true } row) return;
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot, Title = "保留客户端当前的 DNS 选择？",
            Content = "请先在 Kumiryo 核对当前 DNS。确认后仅关闭这条待核对记录，允许再次应用或安装。不会改写设置、重启客户端或删除备份。原操作仍标记为未完整核验。",
            PrimaryButtonText = "确认保留", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || _disposed) return;
        try { KumiryoConfiguration.ConfirmCurrentDns(row.Report.Id, row.Report.Updated); }
        finally { RefreshHistory(row.Report.Id); }
        _preview = null;
        DifferenceItems.ItemsSource = null;
        BlockingReasons.Text = "";
        ShowChecks([]);
        StatusTitle.Text = "请重新预览";
        StatusDetail.Text = "当前 DNS 选择已确认，旧预览已失效。";
        Tell("已确认保留当前 DNS", "本次只更新了操作记录，应用前请重新预览。", InfoBarSeverity.Informational);
    }
    private async Task Restore()
    {
        if (_qa || OperationHistory.SelectedItem is not HistoryRow row) return;
        var content = new StackPanel { Spacing = 12 };
        content.Children.Add(new TextBlock { Text = "会退出并重新打开 Kumiryo，只恢复该次修改涉及的字段。若这些字段之后又发生改动，会拒绝覆盖；本次恢复也会建立自己的加密备份。", TextWrapping = TextWrapping.Wrap });
        var uiFallback = UiStopFallbackOption(); content.Children.Add(uiFallback);
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "恢复所选操作的原设置", PrimaryButtonText = "核对后恢复", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close, Content = content };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary && !_disposed) await Launch(KumiryoConfiguration.CreateRestore(row.Report.Id, uiFallback.IsChecked == true), false);
    }
    private static CheckBox UiStopFallbackOption()
    {
        var box = new CheckBox { IsChecked = true, Content = new TextBlock { Text = "允许退出兜底：先核验备份与进程身份，再仅结束 Kumiryo 客户端界面。内核和辅助服务不在结束范围；未保存的界面状态可能丢失。", TextWrapping = TextWrapping.Wrap } };
        AutomationProperties.SetAutomationId(box, "Configuration.AllowUiStopFallback"); return box;
    }
    private async Task Recover()
    {
        if (_qa || OperationHistory.SelectedItem is not HistoryRow row) return;
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "处理未完成操作", PrimaryButtonText = "检查并恢复", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close,
            Content = new TextBlock { Text = "根据加密备份核对实际文件。写入前中断则保留原文件；已写入则仅恢复本次字段。发现后续改动会停止并保留资料。", TextWrapping = TextWrapping.Wrap } };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary && !_disposed) await Launch(row.Report.Id, true);
    }
    private async Task CaptureTemplate()
    {
        if (_qa || _target is null) return;
        var captured = await KumiryoTemplateStatus.ReadForPageAsync(() => KumiryoConfiguration.Capture(_target), _lifetimeStop.Token);
        if (_disposed) return;
        SetTemplate(captured); KumiryoConfiguration.SaveTemplate(_template);
        _selection = new(KumiryoTemplateOrigin.Local, _template.SourceVersion); await Check();
        Tell("本机模板已更新", "九个设置模块已保存，未导出账号、订阅或登录凭据。", InfoBarSeverity.Success);
    }
    private async Task ImportTemplate()
    {
        if (_qa) return; var picker = new FileOpenPicker(); picker.FileTypeFilter.Add(".json"); InitPicker(picker);
        var file = await picker.PickSingleFileAsync(); if (_disposed || file is null) return;
        if (new FileInfo(file.Path).Length > 1024 * 1024) throw new InvalidDataException("模板过大。");
        var template = Contract.Decode<KumiryoTemplate>(await File.ReadAllTextAsync(file.Path)); KumiryoConfigPlan.Validate(template);
        if (_disposed) return;
        KumiryoConfiguration.SaveTemplate(template); SetTemplate(template);
        _selection = new(KumiryoTemplateOrigin.Local, _template.SourceVersion); await Check();
    }
    private async Task ExportTemplate()
    {
        if (_qa) return; var path = await SavePath("Kumiryo-完整设置"); if (_disposed || path is null) return;
        await File.WriteAllTextAsync(path, JsonSerializer.Serialize(_template, new JsonSerializerOptions(Contract.Json) { WriteIndented = true }));
        Tell("模板已导出", "可带到另一台电脑，在本页导入。该模板不包含账号、登录凭据或订阅。", InfoBarSeverity.Success);
    }
    private async Task ExportLog()
    {
        if (_qa || OperationHistory.SelectedItem is not HistoryRow row) return;
        var path = await SavePath("Kumiryo-操作日志-" + row.Report.Id[..8]); if (_disposed || path is null) return;
        await File.WriteAllTextAsync(path, JsonSerializer.Serialize(row.Report, new JsonSerializerOptions(Contract.Json) { WriteIndented = true }));
        Tell("脱敏日志已导出", "仅包含步骤、检查结论和本软件操作编号，不含配置原文、账号或订阅。", InfoBarSeverity.Success);
    }
    private async Task<string?> SavePath(string name)
    {
        var picker = new FileSavePicker { SuggestedFileName = name }; picker.FileTypeChoices.Add("JSON 文件", new List<string> { ".json" }); InitPicker(picker); return (await picker.PickSaveFileAsync())?.Path;
    }
    private void InitPicker(object picker) => WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(_owner));
    private async void ChooseExe_Click(object sender, RoutedEventArgs e)
    {
        try { var picker = new FileOpenPicker(); picker.FileTypeFilter.Add(".exe"); InitPicker(picker); var file = await picker.PickSingleFileAsync(); if (_disposed || file is null) return; _target ??= KumiryoConfiguration.Discover(); _target.Executable = file.Path; _customTarget = true; await Check(); }
        catch (Exception ex) { Tell("无法选择程序", KumiryoConfiguration.SafeError(ex), InfoBarSeverity.Error); }
    }
    private async void ChoosePreferences_Click(object sender, RoutedEventArgs e)
    {
        try { var picker = new FileOpenPicker(); picker.FileTypeFilter.Add(".json"); InitPicker(picker); var file = await picker.PickSingleFileAsync(); if (_disposed || file is null) return; _target ??= KumiryoConfiguration.Discover(); _target.Preferences = file.Path; _customTarget = true; await Check(); }
        catch (Exception ex) { Tell("无法选择配置", KumiryoConfiguration.SafeError(ex), InfoBarSeverity.Error); }
    }
    private void Tell(string title, string detail, InfoBarSeverity severity) { if (_disposed) return; Notice.Title = title; Notice.Message = detail; Notice.Severity = severity; Notice.IsOpen = true; }
    private void TemplateJsonExpander_Expanding(Expander sender, ExpanderExpandingEventArgs e) => RefreshTemplateJson();
    private void SetTemplate(KumiryoTemplate template)
    {
        if (_disposed || ReferenceEquals(_template, template)) return;
        _template = template;
        _serializedTemplateJson = "";
        if (TemplateJson is not null) TemplateJson.Text = "";
    }
    private void RefreshTemplateJson()
    {
        if (_disposed) return;
        if (_serializedTemplateJson.Length == 0)
            _serializedTemplateJson = _template.Settings.ToJsonString(new JsonSerializerOptions { WriteIndented = true });
        TemplateJson.Text = _serializedTemplateJson;
    }
    private void Privilege_Changed(object sender, RoutedEventArgs e) { if (_loaded) UpdateButtons(); }
    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _lifetimeStop.Cancel();
        _poll.Stop(); _freshnessTimer.Stop(); _worker?.Dispose(); _worker = null;
        _lifetimeStop.Dispose();
    }
}
