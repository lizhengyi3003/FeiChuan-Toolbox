using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TunHotspot.Core;
using System.Runtime.InteropServices;
using Windows.Graphics;

namespace TunHotspot;

public sealed partial class HotspotPage : UserControl
{
    private readonly HotspotService _service = new();
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromSeconds(3) };
    private readonly HotspotRecoveryPolicy _recovery = new();
    private HotspotSnapshot? _snapshot;
    private bool _refreshing;
    private bool _busy;
    private bool _hotspotWasOn;
    private bool _closed, _ready;
    private int _operationVersion;
    private CancellationTokenSource? _manualStart;
    private int _startRequests;
    private int _stopRequests;

    public HotspotPage()
    {
        InitializeComponent();
        _ready = true;
        _timer.Tick += async (_, _) => await RefreshAsync();
        // Health observation continues when switching workspaces or minimizing to the tray.
        _timer.Start();
        Loaded += async (_, _) => { if (_snapshot is not null) Render(_snapshot); await RefreshAsync(); };
    }

    private async Task RefreshAsync()
    {
        if (_refreshing || _busy || _closed) return;
        _refreshing = true;
        var version = _operationVersion;
        bool recover;
        try
        {
            var state = await _service.ReadState();
            if (_closed || _busy || version != _operationVersion) return;
            recover = ApplySnapshot(state);
        }
        catch (Exception ex)
        {
            if (_closed || _busy || version != _operationVersion) return;
            _recovery.Observe(DateTimeOffset.UtcNow, false, "Unknown");
            _snapshot = new(false, "Unknown", 0, ex.Message);
            Render(_snapshot);
            ShowError(ex.Message);
            return;
        }
        finally { _refreshing = false; }

        // Release the read guard first so even a failed attempt can refresh immediately.
        if (recover) await OperateAsync(true, recovery: true);
    }

    private bool ApplySnapshot(HotspotSnapshot state)
    {
        var recover = _recovery.Observe(DateTimeOffset.UtcNow, state.TunConnected, state.State);
        if (_snapshot != state)
        {
            AppLog.Write("hotspot-state-changed", new { previous = _snapshot?.State, state.State, state.TunConnected, state.Clients, state.IdleTimeoutEnabled, recoveryRequested = _recovery.Requested });
            if (_hotspotWasOn && state.State is "Off" or "Unavailable")
            {
                _hotspotWasOn = false;
                if (!_recovery.Requested || _recovery.Exhausted)
                    ShowError(state.TunConnected ? "检测到热点已关闭。可查看热点类别日志后手动重试。" : "Kumiryo TUN 已断开，共享状态暂时无法确认。");
            }
            if (state.IsSharing)
            {
                _hotspotWasOn = true;
                if (_snapshot is { IsSharing: false }) MessageBar.IsOpen = false;
            }
            _snapshot = state;
            Render(state);
        }
        else RenderRecovery();

        AppLog.SaveState(new { time = DateTimeOffset.Now, pid = Environment.ProcessId,
            tunConnected = state.TunConnected, hotspotState = state.State, clients = state.Clients,
            userStartRequests = _startRequests, userStopRequests = _stopRequests,
            recoveryRequested = _recovery.Requested, recoveryAttempts = _recovery.Attempts,
            noConnectionsTimeoutEnabled = state.IdleTimeoutEnabled, automaticNetworkSwitching = false });
        return recover;
    }

    private void Render(HotspotSnapshot state)
    {
        StatusText.Text = state.State switch { "On" => "热点已开启", "Off" => "热点已关闭", "InTransition" => "热点正在切换", _ => "等待网络准备就绪" };
        StatusDescription.Text = state.IsSharing ? "手机连接原来的电脑热点即可。"
            : state.CanStart ? "可手动开启兼容热点。"
            : state.State == "Unavailable" ? "等待 Kumiryo TUN 恢复。"
            : "正在核对共享状态。";
        TunText.Text = state.TunConnected ? "Kumiryo · 已连接" : state.State == "Unknown" ? "待确认" : "未连接";
        ClientsText.Text = state.IsOn ? $"{state.Clients} 台" : "—";
        StartButton.IsEnabled = state.CanStart;
        StopButton.IsEnabled = state.IsOn || state.IsTransitioning || state.State == "Unknown";
        KeepAliveToggle.IsEnabled = state.IsSharing || _recovery.Requested;
        RenderRecovery();
    }

    private void RenderRecovery()
    {
        RecoveryText.Text = _snapshot switch
        {
            _ when !_recovery.Requested => "开启后，热点意外断开时会自动重连。手动关闭热点会停止重连。",
            { State: "Unavailable" } => "等待 Kumiryo TUN 恢复后重新核对热点状态。",
            { CanStart: true } when _recovery.Exhausted => "已尝试重连 3 次，热点仍未稳定。可手动开启热点后重试。",
            { CanStart: true } => $"正在等待热点状态稳定，随后尝试第 {_recovery.Attempts + 1} 次重连（最多 3 次）。",
            { IsSharing: true } => "自动重连已开启。热点持续稳定一分钟后恢复重试次数。",
            _ => "正在核对 TUN 和热点状态。"
        };
    }

    private async void KeepAlive_Toggled(object sender, RoutedEventArgs e)
    {
        if (!_ready || _closed) return;
        _recovery.SetRequested(KeepAliveToggle.IsOn);
        AppLog.Write("hotspot-recovery-opt-in", new { enabled = _recovery.Requested });
        RenderRecovery();
        if (!_recovery.Requested)
        {
            KeepAliveToggle.IsEnabled = _snapshot?.IsSharing == true;
            return;
        }
        var version = _operationVersion;
        try { await _service.KeepConnectedAsync(); }
        catch (Exception ex)
        {
            if (!_closed && version == _operationVersion && _recovery.Requested)
                ShowError("未能关闭热点空闲超时：" + ex.Message);
        }
    }

    internal ValueTask StopAsync()
    {
        _closed = true;
        _timer.Stop();
        _manualStart?.Cancel();
        _recovery.SetRequested(false);
        return _service.DisposeAsync();
    }

    private async void Start_Click(object sender, RoutedEventArgs e)
    {
        if (_busy || _closed || _snapshot?.CanStart != true) return;
        _recovery.SetRequested(KeepAliveToggle.IsOn);
        _startRequests++;
        using var start = new CancellationTokenSource();
        _manualStart = start;
        try { await OperateAsync(true); }
        finally { if (_manualStart == start) _manualStart = null; }
    }

    private async void Stop_Click(object sender, RoutedEventArgs e)
    {
        if (_closed) return;
        _manualStart?.Cancel();
        _recovery.SetRequested(false);
        KeepAliveToggle.IsOn = false;
        _stopRequests++;
        await OperateAsync(false);
    }

    private async Task OperateAsync(bool start, bool recovery = false)
    {
        var version = ++_operationVersion;
        _busy = true;
        _snapshot = null;
        MessageBar.IsOpen = false;
        StartButton.IsEnabled = false;
        StopButton.IsEnabled = start;
        KeepAliveToggle.IsEnabled = start && _recovery.Requested;
        StatusText.Text = start ? "正在开启热点…" : "正在关闭热点…";
        StatusDescription.Text = "请稍等，正在应用你的操作。";
        if (recovery)
        {
            int attempt = _recovery.Attempts + 1;
            RecoveryText.Text = $"正在进行第 {attempt} 次重连（最多 3 次）。";
            AppLog.Write("hotspot-recovery-request", new { attempt, userOptIn = true });
        }
        AppLog.Write(recovery ? "hotspot-recovery-start" : start ? "user-start-request" : "user-stop-request", new { version });
        HotspotSnapshot? result = null;
        try
        {
            if (recovery)
                result = await _recovery.RecoverAsync(DateTimeOffset.UtcNow, _service.StartAsync);
            else if (start)
                result = await _service.StartAsync(_manualStart!.Token);
            else
                result = await _service.StopAsync();

            if (_closed || version != _operationVersion) return;
            if (!start && !result.IsOn) _hotspotWasOn = false;
            if (!result.MatchesRequest(start))
                throw new InvalidOperationException("热点状态与请求不一致，请查看当前热点和 TUN 状态。");
            AppLog.Write(recovery ? "hotspot-recovery-completed" : "user-operation-completed", new { start, version, result.State, result.TunConnected });
        }
        catch (OperationCanceledException) when (_closed || version != _operationVersion || (recovery && !_recovery.Requested))
        {
            AppLog.Write("hotspot-operation-cancelled", new { start, version, recovery });
        }
        catch (Exception ex)
        {
            if (!_closed && version == _operationVersion && (!recovery || _recovery.Exhausted)) ShowError(ex.Message);
            AppLog.Write(recovery ? "hotspot-recovery-error" : "user-operation-error", new { start, version, ex.Message });
        }
        finally
        {
            if (!_closed && version == _operationVersion)
            {
                _busy = false;
                if (result is not null) ApplySnapshot(result);
                else
                {
                    StopButton.IsEnabled = true;
                    await RefreshAsync();
                }
            }
        }
    }

    private void ShowError(string message)
    {
        var incident=new DiagnosticLog(AppLog.DataRoot).Event("热点","错误","热点状态或操作未完成",message);
        MessageBar.Title = "操作未完成";
        MessageBar.Message = message+$"\n日志编号：{incident.Id}；设置 → 日志查看器 → 热点。";
        MessageBar.Severity = InfoBarSeverity.Error;
        MessageBar.IsOpen = true;
    }

    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(nint handle);
}
