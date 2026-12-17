using System.Diagnostics;

namespace MacBridge;

internal static class SessionTests
{
    private static void Require(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
    }

    public static async Task Main(string[] args)
    {
        await TestCaptureResumes(args);
        await TestChatAndIncomingFrames(args, incoming: false);
        await TestChatAndIncomingFrames(args, incoming: true);
        await TestCaptions(args, sends: false);
        await TestCaptions(args, sends: true);
        await WindowsPairTests.Run(args[1]);
        await CloudTests.Run();
        WorkspaceTests.Run(args[1]);
        Console.WriteLine("OK: invitations, rejected proof, screen packets, reconnect, chat, captions, cloud requests and saved workspace layouts");
    }

    private static async Task TestCaptureResumes(string[] args)
    {
        var code = Guid.NewGuid();
        using var lifetime = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        var resumed = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        var dropped = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var captureFailed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int attempts = 0;
        var session = new ClientSession(code, new ChatStore(Path.Combine(args[1], "capture.json")),
            async token =>
            {
                switch (++attempts)
                {
                    case 1: return new PeerStream(args[0], code, "capture-drop", dropped, failOnWrite: 5);
                    case 2: return new PeerStream(args[0], code, "capture-recovered", completion: resumed);
                    default:
                        await Task.Delay(Timeout.Infinite, token);
                        throw new OperationCanceledException(token);
                }
            });
        var source = new CaptureTarget();
        session.Role += sender =>
        {
            Require(sender, "Sender role was not negotiated");
            if (attempts == 1) session.Share(source);
        };
        session.CaptureFailed += (_, _) => captureFailed.TrySetResult();
        Task run = session.Run(lifetime.Token);
        try
        {
            await dropped.Task.WaitAsync(lifetime.Token);
            Task outcome = await Task.WhenAny(resumed.Task, captureFailed.Task).WaitAsync(lifetime.Token);
            Require(outcome == resumed.Task, "Network failure reset the capture");
            Require(await resumed.Task == 0, "Swift did not receive a full screen update after reconnecting");
        }
        finally { await Stop(run, lifetime); }
    }

    private static async Task TestChatAndIncomingFrames(string[] args, bool incoming)
    {
        var code = Guid.NewGuid();
        using var lifetime = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        var received = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        var frame = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var path = Path.Combine(args[1], incoming ? "listen-chat.json" : "chat.json");
        var store = new ChatStore(path);
        int attempts = 0;
        string invitation = incoming ? Bluetooth.FormatInvitation(code, 0x001A2B3C4D5E, 17) : code.ToString();
        var session = new ClientSession(code, store, async token =>
        {
            Require((token == lifetime.Token) == incoming, "Waiting for an inbound connection used the handshake deadline");
            attempts++;
            if (incoming && attempts == 1) return new PeerStream(args[0], invitation, "bad-key");
            switch (incoming ? attempts - 1 : attempts)
            {
                case 1: return new PeerStream(args[0], invitation, "chat-retry");
                case 2: return new PeerStream(args[0], invitation, "receive", completion: received);
                default:
                    await Task.Delay(Timeout.Infinite, token);
                    throw new OperationCanceledException(token);
            }
        }, incoming: incoming);
        session.Queue("Windows → Mac 👋");
        session.Role += sender => Require(!sender && (!incoming || attempts > 1), "Receiver role was not authenticated");
        session.CaptionsReady += supported => Require(!supported, "An older peer's echo was mistaken for support");
        session.Frame += image =>
        {
            if (image is null) return;
            image.Dispose();
            frame.TrySetResult();
        };
        Task run = session.Run(lifetime.Token);
        try
        {
            await Task.WhenAll(frame.Task, received.Task).WaitAsync(lifetime.Token);
            Require(await received.Task == 0, "Swift did not receive all frame and chat acknowledgements");
            var saved = new ChatStore(path).Read();
            Require(saved.Length == 2 && saved[0] is { Outgoing: true, Delivered: true } &&
                saved[1] is { Text: "Mac → Windows 🚀", Outgoing: false, Delivered: true },
                "Chat history duplicated a message or lost its delivery state");
        }
        finally { await Stop(run, lifetime); }
    }

    private static async Task TestCaptions(string[] args, bool sends)
    {
        var code = Guid.NewGuid();
        using var lifetime = new CancellationTokenSource(TimeSpan.FromSeconds(8));
        var received = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var peer = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        var scenario = sends ? "captions-send" : "captions-receive";
        var session = new ClientSession(code, new ChatStore(Path.Combine(args[1], scenario + ".json")),
            _ => Task.FromResult<Stream>(new PeerStream(args[0], code, scenario, completion: sends ? peer : null)));
        session.CaptionsReady += ready =>
        {
            if (ready && sends) session.QueueCaption("Говорящий B · Ответ");
        };
        session.Caption += text => received.TrySetResult(text);
        Task run = session.Run(lifetime.Token);
        try
        {
            if (sends) Require(await peer.Task.WaitAsync(lifetime.Token) == 0, "Swift did not receive the Windows caption");
            else Require(await received.Task.WaitAsync(lifetime.Token) == "Говорящий A · Привет 👋", "Invalid caption or lost Mac caption");
        }
        finally { await Stop(run, lifetime); }
    }

    private static async Task Stop(Task run, CancellationTokenSource lifetime)
    {
        lifetime.Cancel();
        try { await run.WaitAsync(TimeSpan.FromSeconds(5)); }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
    }
}

// Transport-only tests use a deterministic frame. The GDI codec runs only on Windows.
internal sealed class Bitmap() : IDisposable
{
    public Bitmap(Bitmap frame) : this() { }
    public void Dispose() { }
}

internal sealed class CaptureTarget
{
    public Bitmap Capture() => new();
}

internal sealed class Raster;

internal static class Frames
{
    public const int Limit = 512 * 1024;
    public static (byte[] Data, Raster Raster)? Encode(Bitmap frame, (Guid Id, Raster Raster)? previous, int budget)
        => previous is null ? ([17, 23], new Raster()) : null;

    public static Bitmap Decode(byte[] bytes, (Guid Id, Bitmap Bitmap)? previous)
        => bytes.AsSpan().SequenceEqual(new byte[] { 17, 23 }) ? new Bitmap() : throw new InvalidDataException();
}

internal sealed class PeerStream : Stream
{
    private readonly Process peer;
    private readonly Stream input;
    private readonly Stream output;
    private readonly TaskCompletionSource? injected;
    private readonly int failOnWrite;
    private int writes;

    public PeerStream(string program, Guid code, string scenario, TaskCompletionSource? injected = null,
        int failOnWrite = 0, TaskCompletionSource<int>? completion = null)
        : this(program, code.ToString(), scenario, injected, failOnWrite, completion) { }

    public PeerStream(string program, string invitation, string scenario, TaskCompletionSource? injected = null,
        int failOnWrite = 0, TaskCompletionSource<int>? completion = null)
    {
        var info = new ProcessStartInfo(program)
        {
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        info.ArgumentList.Add(invitation);
        info.ArgumentList.Add(scenario);
        peer = Process.Start(info)!;
        input = peer.StandardOutput.BaseStream;
        output = peer.StandardInput.BaseStream;
        this.injected = injected;
        this.failOnWrite = failOnWrite;
        if (completion is not null)
        {
            peer.Exited += (_, _) => completion.TrySetResult(peer.ExitCode);
            peer.EnableRaisingEvents = true;
        }
    }

    public override bool CanRead => true;
    public override bool CanSeek => false;
    public override bool CanWrite => true;
    public override long Length => throw new NotSupportedException();
    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
    public override void Flush() => output.Flush();
    public override int Read(byte[] buffer, int offset, int count) => input.Read(buffer, offset, count);
    public override void Write(byte[] buffer, int offset, int count) => output.Write(buffer, offset, count);
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
    public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken token) => input.ReadAsync(buffer, token);

    public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken token)
    {
        if (++writes == failOnWrite)
        {
            injected!.TrySetResult();
            throw new IOException("Simulated connection loss while writing an image");
        }
        await output.WriteAsync(buffer, token);
        await output.FlushAsync(token);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            try { if (!peer.HasExited) peer.Kill(); }
            catch (InvalidOperationException) { }
            peer.WaitForExit();
            peer.Dispose();
        }
        base.Dispose(disposing);
    }
}
