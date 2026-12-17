using System.Diagnostics;

namespace MacBridge;

internal sealed class FrameScanGate
{
    private long? previous;
    private long startsAt;

    public bool Claim(long version, long now)
    {
        if (previous == version || now < startsAt) return false;
        previous = version;
        startsAt = now + Stopwatch.Frequency * 5;
        return true;
    }
}
