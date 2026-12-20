namespace TunHotspot.Core;

// Recovery requires a current user request. Merely observing an existing hotspot never arms it.
public sealed class HotspotRecoveryPolicy
{
    public bool Requested { get; private set; }
    public int Attempts { get; private set; }
    public bool Exhausted => Requested && Attempts >= 3 && _pending is null;
    private DateTimeOffset? _offSince, _onSince;
    private CancellationTokenSource? _pending;

    public void SetRequested(bool requested)
    {
        Requested = requested;
        Attempts = 0;
        _offSince = _onSince = null;
        _pending?.Cancel();
    }

    public bool Observe(DateTimeOffset now, bool tunConnected, string state)
    {
        if (!Requested || _pending is not null) return false;
        if (tunConnected && state == "On")
        {
            _offSince = null;
            _onSince ??= now;
            // A brief flap must not reset the retry budget and cause an endless restart loop.
            if (now - _onSince >= TimeSpan.FromMinutes(1)) Attempts = 0;
            return false;
        }
        _onSince = null;
        if (!tunConnected || state != "Off") { _offSince = null; return false; }
        _offSince ??= now;
        return Ready(now);
    }

    private bool Ready(DateTimeOffset now) =>
        Requested && _pending is null && !Exhausted && _offSince is { } since &&
        now - since >= TimeSpan.FromSeconds(Attempts switch { 0 => 12, 1 => 15, _ => 30 });

    public void AttemptStarted(DateTimeOffset now)
    {
        if (!Requested || Exhausted || _pending is not null) return;
        Attempts++;
        // Measure the delay from the next confirmed Off, after any stabilization work.
        _offSince = null;
    }

    public async Task<HotspotSnapshot> RecoverAsync(DateTimeOffset now, Func<CancellationToken, Task<HotspotSnapshot>> start)
    {
        if (!Ready(now)) throw new OperationCanceledException();
        AttemptStarted(now);
        using var attempt = new CancellationTokenSource();
        _pending = attempt;
        try
        {
            var state = await start(attempt.Token);
            attempt.Token.ThrowIfCancellationRequested();
            return state;
        }
        finally
        {
            _pending = null;
        }
    }
}
