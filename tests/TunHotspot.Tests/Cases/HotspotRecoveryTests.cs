using TunHotspot.Core;

internal static class HotspotRecoveryTests
{
    private static readonly DateTimeOffset Epoch = DateTimeOffset.UnixEpoch;
    private static readonly HotspotSnapshot On = new(true, "On", 2, IdleTimeoutEnabled: false);
    private static readonly HotspotSnapshot Off = new(true, "Off", 0, IdleTimeoutEnabled: false);

    public static async Task Run(Action<bool, string> check)
    {
        CheckStartGuard(check);
        await CheckFlapping(check);
        await CheckCancellation(check);
        await CheckWorker(check);
    }

    private static void CheckStartGuard(Action<bool, string> check)
    {
        using var cancel = new ManualResetEvent(false);
        check(HotspotController.CheckStart(Off, cancel) && !HotspotController.CheckStart(On, cancel),
            "工作进程仅在确定关闭时允许开启，若已恢复则跳过写入");
        foreach (var state in new HotspotSnapshot[] { new(false, "Off", 0), new(true, "InTransition", 0), new(true, "Unknown", 0) })
        {
            try
            {
                HotspotController.CheckStart(state, cancel);
                throw new Exception("unsafe startup allowed");
            }
            catch (InvalidOperationException) { check(true, $"工作进程在写入前拒绝 TUN={state.TunConnected}、热点={state.State}"); }
        }
        cancel.Set();
        try
        {
            HotspotController.CheckStart(Off, cancel);
            throw new Exception("cancelled startup allowed");
        }
        catch (OperationCanceledException) { check(true, "写入前收到的取消信号优先于开启请求"); }
    }

    private static async Task CheckFlapping(Action<bool, string> check)
    {
        var policy = new HotspotRecoveryPolicy();
        bool At(int seconds, HotspotSnapshot state) =>
            policy.Observe(Epoch.AddSeconds(seconds), state.TunConnected, state.State);

        check(!At(0, Off) && !At(120, Off), "未开启自动重连时，观察到关闭也不会启动热点");
        policy.SetRequested(true);
        check(On.IsSharing && !Off.IsSharing && Off.CanStart && !On.CanStart &&
            !(On with { TunConnected = false }).IsSharing, "TUN 连通与热点开启分别核对");
        check(Off.MatchesRequest(false) && !On.MatchesRequest(false) && !Off.MatchesRequest(true) &&
            On.MatchesRequest(true) && !(On with { TunConnected = false }).MatchesRequest(true) &&
            !new HotspotSnapshot(false, "Unavailable", 0).MatchesRequest(false),
            "手动关闭后仍在线、开启后仍关闭和状态不可读均不能记为成功");
        foreach (var state in new HotspotSnapshot[]
        {
            new(false, "Off", 0), new(false, "Unavailable", 0), new(true, "InTransition", 0), new(true, "Unknown", 0)
        })
        {
            check(!state.CanStart && !At(0, Off) && !At(12, state) && !At(13, Off) && !At(24, Off),
                $"TUN={state.TunConnected}、热点={state.State} 时中断连续关闭计时");
            policy.SetRequested(true);
        }

        // First restart briefly serves clients, the second fails during stabilization,
        // and the third returns On before Windows drops the hotspot again.
        check(!At(0, On) && !At(1, Off) && !At(12, Off) && At(13, Off), "首次连续关闭 12 秒后可以恢复");
        var first = await policy.RecoverAsync(Epoch.AddSeconds(13), _ => Task.FromResult(On));
        check(!At(19, first) && !At(25, new(true, "InTransition", 0)) && !At(28, Off) &&
            !At(42, Off) && At(43, Off) && policy.Attempts == 1, "短暂上线后再次关闭，重新等待完整 15 秒");

        try
        {
            await policy.RecoverAsync(Epoch.AddSeconds(43), _ => throw new InvalidOperationException("fixture"));
            throw new Exception("expected failed stabilization");
        }
        catch (InvalidOperationException ex) when (ex.Message == "fixture") { }
        check(!At(49, Off) && !At(78, Off) && At(79, Off) && policy.Attempts == 2,
            "启动和稳定观察耗时不抵扣再次关闭后的 30 秒退避");

        var reply = new TaskCompletionSource<HotspotSnapshot>(TaskCreationOptions.RunContinuationsAsynchronously);
        var third = policy.RecoverAsync(Epoch.AddSeconds(79), _ => reply.Task);
        check(!policy.Exhausted && !At(80, Off), "最后一次重连在途时禁止重复启动并等候结果");
        reply.SetResult(On);
        check(!At(85, await third) && !At(94, new(true, "InTransition", 0)) && !At(97, Off) &&
            policy.Exhausted && !At(600, Off), "第三次短暂恢复后再次掉线，停止自动尝试");
        await ExpectCancellation(policy.RecoverAsync(Epoch.AddSeconds(600), _ => throw new Exception("fourth start")));
        At(610, On);
        At(670, On with { TunConnected = false });
        At(671, On);
        At(730, On);
        check(policy.Attempts == 3, "TUN 缺失打断稳定计时，即使热点仍报告 On");
        At(731, On);
        check(policy.Attempts == 0 && !At(732, Off) && At(744, Off), "共同稳定一分钟后，下次断线可以恢复");
        var stale = await policy.RecoverAsync(Epoch.AddSeconds(744), _ => Task.FromResult(Off));
        check(!stale.IsSharing && !At(750, stale) && At(765, Off), "开启应答后仍为 Off，依据真实状态继续有限退避");
    }

    private static async Task CheckCancellation(Action<bool, string> check)
    {
        var policy = new HotspotRecoveryPolicy();
        policy.SetRequested(true);
        policy.Observe(Epoch, true, "Off");
        policy.SetRequested(false);
        await ExpectCancellation(policy.RecoverAsync(Epoch.AddSeconds(12), _ => throw new Exception("cancelled start")));
        check(policy.Attempts == 0, "等待中手动关闭撤销恢复请求");
        policy.SetRequested(true);
        policy.Observe(Epoch, true, "Off");
        CancellationToken operation = default;
        var late = new TaskCompletionSource<HotspotSnapshot>(TaskCreationOptions.RunContinuationsAsynchronously);
        var pending = policy.RecoverAsync(Epoch.AddSeconds(12), token =>
        {
            operation = token;
            return late.Task;
        });
        policy.SetRequested(false);
        check(operation.IsCancellationRequested, "关闭重连开关会通知在途操作取消");
        late.SetResult(On);
        await ExpectCancellation(pending);
        check(!policy.Requested && !policy.Observe(Epoch.AddMinutes(5), true, "Off"), "迟到的开启结果不能恢复已撤销的意图");
    }

    private static async Task ExpectCancellation(Task operation)
    {
        try { await operation.WaitAsync(TimeSpan.FromSeconds(5)); }
        catch (OperationCanceledException) { return; }
        throw new Exception("expected cancelled hotspot request");
    }

    private static string ReadyName(int pid) => $"TunHotspot.Tests.StartReady.{pid}";

    private static async Task CheckWorker(Action<bool, string> check)
    {
        var root = Directory.CreateTempSubdirectory("TunHotspot-reconnect-");
        try
        {
            using var ready = new EventWaitHandle(false, EventResetMode.ManualReset, ReadyName(Environment.ProcessId),
                HotspotWorker.CancelOptions);
            var fixture = Path.ChangeExtension(typeof(HotspotRecoveryTests).Assembly.Location, ".exe");
            await using var worker = new HotspotWorkerClient(fixture, root.FullName);
            using var first = new CancellationTokenSource();
            var active = worker.Send("start", first.Token);
            check(ready.WaitOne(TimeSpan.FromSeconds(8)), "合成工作进程收到开启请求");
            using var queued = new CancellationTokenSource();
            var waiting = worker.Send("start", queued.Token);
            queued.Cancel();
            await ExpectCancellation(waiting);
            first.Cancel();
            var stop = worker.Send("stop");
            await ExpectCancellation(active);
            check((await stop.WaitAsync(TimeSpan.FromSeconds(5))).State == "Off",
                "取消排队与在途请求后，手动关闭收到自己的应答");
            check((await worker.Send("start").WaitAsync(TimeSpan.FromSeconds(5))).IsSharing,
                "取消信号不会污染下一次手动开启");
        }
        finally { root.Delete(true); }
    }

    // A separate test executable exchanges the same commands without touching WinRT or the network.
    public static async Task RunWorker(string[] args)
    {
        int reads = 0;
        while (await Console.In.ReadLineAsync() is string command)
        {
            if (command == "start" && args.Length == 3 && int.TryParse(args[1], out int parent))
            {
                await RunCancellationFixture(parent);
                return;
            }
            if (command == "keepalive") await Task.Delay(Timeout.Infinite);
            if (++reads > 1) Environment.Exit(37);
            Console.WriteLine(Contract.Encode(new HotspotReply(true, new(false, "Unavailable", 0, "fixture"))));
            await Console.Out.FlushAsync();
        }
    }

    private static async Task RunCancellationFixture(int parentPid)
    {
        var name = HotspotWorker.CancelStartName(parentPid, Environment.ProcessId);
        var options = HotspotWorker.CancelOptions;
        using (var cancel = EventWaitHandle.OpenExisting(name, options))
        using (var ready = EventWaitHandle.OpenExisting(ReadyName(parentPid), options))
        {
            ready.Set();
            if (!cancel.WaitOne(TimeSpan.FromSeconds(10))) throw new TimeoutException();
        }
        Console.WriteLine(Contract.Encode(new HotspotReply(true, On)));
        if (await Console.In.ReadLineAsync() != "stop") throw new InvalidOperationException();
        Console.WriteLine(Contract.Encode(new HotspotReply(true, Off)));
        if (await Console.In.ReadLineAsync() != "start") throw new InvalidOperationException();
        using var next = EventWaitHandle.OpenExisting(name, options);
        if (next.WaitOne(0)) throw new InvalidOperationException();
        Console.WriteLine(Contract.Encode(new HotspotReply(true, On)));
    }
}
