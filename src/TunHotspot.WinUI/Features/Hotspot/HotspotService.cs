using TunHotspot.Core;

namespace TunHotspot;

internal sealed class HotspotService : IAsyncDisposable
{
    private readonly HotspotWorkerClient _worker = new(AdminClient.EnginePath, AppLog.DataRoot);

    internal Task<HotspotSnapshot> ReadState() => _worker.Send("read");
    internal Task<HotspotSnapshot> StartAsync(CancellationToken token) => _worker.Send("start", token);
    internal Task<HotspotSnapshot> StopAsync() => _worker.Send("stop");
    internal Task<HotspotSnapshot> KeepConnectedAsync() => _worker.Send("keepalive");
    public ValueTask DisposeAsync() => _worker.DisposeAsync();
}
