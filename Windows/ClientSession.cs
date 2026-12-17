using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Channels;

namespace MacBridge;

internal sealed class ClientSession(Guid code, ChatStore chat, Func<CancellationToken, Task<Stream>> connect,
    bool incoming = false, bool? showLocalScreen = null)
{
    public ClientSession(BluetoothPeer device, BluetoothInvitation invitation, ChatStore chat, bool showLocalScreen)
        : this(invitation.Code, chat, token => Bluetooth.Connect(device, invitation, token),
            showLocalScreen: invitation.Address.HasValue ? showLocalScreen : null) { }

    private CaptureTarget? capture;
    private volatile bool canShare;
    private volatile bool captionsReady;
    private readonly Channel<byte[]> captions = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(1)
    { SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest });

    public event Action<string, bool>? Status;
    public event Action<bool>? Role;
    public event Action<Bitmap?>? Frame;
    public event Action? History;
    public event Action<CaptureTarget, string>? CaptureFailed;
    public event Action<bool>? CaptionsReady;
    public event Action<string>? Caption;

    public void QueueCaption(string text)
    {
        if (captionsReady && canShare && !string.IsNullOrWhiteSpace(text)) captions.Writer.TryWrite(CaptionWire.Encode(text));
    }

    public void Share(CaptureTarget? source)
    {
        if (source is null || canShare) Volatile.Write(ref capture, source);
    }

    public void Queue(string text)
    {
        chat.Append(new ChatEntry(Guid.NewGuid(), text, true, false));
        History?.Invoke();
    }

    public ChatEntry[] HistoryItems => chat.Read();

    public async Task Run(CancellationToken token)
    {
        int delay = 350;
        while (!token.IsCancellationRequested)
        {
            try
            {
                Status?.Invoke(incoming ? "Ожидание второго компьютера · Bluetooth RFCOMM" : "Подключение по Bluetooth RFCOMM…", false);
                using var connecting = CancellationTokenSource.CreateLinkedTokenSource(token);
                if (!incoming) connecting.CancelAfter(TimeSpan.FromSeconds(18));
                using var connection = new PeerConnection(await connect(incoming ? token : connecting.Token), code,
                    protocolHost: showLocalScreen.HasValue);
                if (incoming) connecting.CancelAfter(TimeSpan.FromSeconds(8));
                await connection.Authenticate(connecting.Token);
                if (showLocalScreen is bool show)
                {
                    await connection.Send(new(Kind.ScreenRole, [show ? (byte)1 : (byte)0]), connecting.Token);
                    canShare = show;
                }
                else
                {
                    var role = await connection.Read(connecting.Token);
                    if (role.Kind != Kind.ScreenRole || role.Data.Length != 1 || role.Data[0] > 1)
                        throw new InvalidDataException("Второй компьютер не выбрал направление показа.");
                    canShare = role.Data[0] == 0;
                }
                if (!canShare) Volatile.Write(ref capture, null);
                Role?.Invoke(canShare);
                Frame?.Invoke(null);
                Status?.Invoke("Соединение по Bluetooth RFCOMM", true);
                delay = 350;
                await connection.Send(new(Kind.Ping, CaptionWire.Probe), connecting.Token);

                var acks = Channel.CreateBounded<Packet>(new BoundedChannelOptions(32)
                {
                    SingleReader = true, SingleWriter = true, FullMode = BoundedChannelFullMode.DropOldest
                });
                using var live = CancellationTokenSource.CreateLinkedTokenSource(token, connection.Closed);
                Task[] jobs = [Read(connection, acks.Writer, live.Token), SendChat(connection, live.Token),
                    SendScreen(connection, acks.Reader, live.Token), SendCaptions(connection, live.Token),
                    KeepAlive(connection, live.Token)];
                Task finished = await Task.WhenAny(jobs);
                live.Cancel();
                try { await finished; }
                finally
                {
                    try { await Task.WhenAll(jobs); }
                    catch (Exception) when (live.IsCancellationRequested) { }
                }
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { break; }
            catch (Exception error) when (error is IOException or System.Net.Sockets.SocketException or
                                           System.Security.Cryptography.CryptographicException or OperationCanceledException ||
                                           (incoming && error is InvalidDataException))
            {
                string reason = error is OperationCanceledException ? "истекло время подключения" : error.Message;
                Status?.Invoke("Переподключение · " + reason, false);
            }
            finally
            {
                captionsReady = false;
                CaptionsReady?.Invoke(false);
                while (captions.Reader.TryRead(out _)) { }
            }
            if (!token.IsCancellationRequested)
            {
                await Task.Delay(delay, token);
                delay = Math.Min(delay * 2, 4000);
            }
        }
    }

    private static async Task KeepAlive(PeerConnection link, CancellationToken token)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(4));
        while (await timer.WaitForNextTickAsync(token))
            await link.Send(new(Kind.Ping, []), token);
    }

    private async Task Read(PeerConnection link, ChannelWriter<Packet> acks, CancellationToken token)
    {
        (Guid Id, Bitmap Bitmap)? last = null;
        MemoryStream? building = null;
        Guid buildingId = Guid.Empty;
        long started = 0;
        try
        {
            while (true)
            {
                var packet = await link.Read(token);
                switch (packet.Kind)
                {
                    case Kind.Ping:
                        await link.Send(new(Kind.Pong, packet.Data.AsSpan().SequenceEqual(CaptionWire.Probe) ? CaptionWire.Reply : packet.Data), token);
                        break;
                    case Kind.Pong when !captionsReady && packet.Data.AsSpan().SequenceEqual(CaptionWire.Reply):
                        captionsReady = true;
                        CaptionsReady?.Invoke(true);
                        break;
                    case Kind.Caption when !canShare:
                        if (CaptionWire.Decode(packet.Data) is { } caption) Caption?.Invoke(caption);
                        break;
                    case Kind.Message:
                        var id = Wire.ReadId(packet.Data);
                        string text = new UTF8Encoding(false, true).GetString(packet.Data.AsSpan(36));
                        chat.Append(new(id, text, false, true));
                        History?.Invoke();
                        await link.Send(new(Kind.Delivered, Wire.Id(id)), token);
                        break;
                    case Kind.Delivered when packet.Data.Length == 36:
                        chat.Deliver(Wire.ReadId(packet.Data));
                        History?.Invoke();
                        break;
                    case Kind.ImageAck when canShare:
                        acks.TryWrite(packet);
                        break;
                    case Kind.ScreenStopped when !canShare:
                        building?.Dispose();
                        building = null;
                        last?.Bitmap.Dispose();
                        last = null;
                        Frame?.Invoke(null);
                        break;
                    case Kind.Image when !canShare:
                        if (packet.Data.Length <= 37 || packet.Data[36] is < 2 or > 3)
                            throw new InvalidDataException("Неизвестный формат кадра.");
                        Guid frameId = Wire.ReadId(packet.Data);
                        if (building is null || buildingId != frameId)
                        {
                            building?.Dispose();
                            building = new MemoryStream();
                            buildingId = frameId;
                            started = Stopwatch.GetTimestamp();
                        }
                        bool valid = building.Length + packet.Data.Length - 37 <= Frames.Limit &&
                                     Stopwatch.GetElapsedTime(started).TotalSeconds < 7;
                        if (valid)
                        {
                            building.Write(packet.Data, 37, packet.Data.Length - 37);
                            if (packet.Data[36] == 3)
                            {
                                Bitmap? bitmap = null;
                                try { bitmap = Frames.Decode(building.ToArray(), last); }
                                catch (Exception error) when (error is ArgumentException or InvalidDataException or ExternalException)
                                { valid = false; }
                                if (bitmap is not null)
                                {
                                    last?.Bitmap.Dispose();
                                    last = (frameId, bitmap);
                                    Frame?.Invoke(new Bitmap(bitmap));
                                }
                                building.Dispose();
                                building = null;
                            }
                        }
                        if (!valid) { building?.Dispose(); building = null; }
                        await link.Send(new(Kind.ImageAck, valid ? Wire.Id(frameId) : [.. Wire.Id(frameId), 0]), token);
                        break;
                }
            }
        }
        finally
        {
            last?.Bitmap.Dispose();
            building?.Dispose();
        }
    }

    private async Task SendCaptions(PeerConnection link, CancellationToken token)
    {
        await foreach (var caption in captions.Reader.ReadAllAsync(token))
            await link.SendCaption(caption, token);
    }

    private async Task SendChat(PeerConnection link, CancellationToken token)
    {
        Guid sent = Guid.Empty;
        long at = 0;
        while (true)
        {
            var pending = chat.Read().FirstOrDefault(item => item.Outgoing && !item.Delivered);
            if (pending is not null && (pending.Id != sent || Stopwatch.GetElapsedTime(at).TotalSeconds >= 5))
            {
                await link.Send(new(Kind.Message, [.. Wire.Id(pending.Id), .. Encoding.UTF8.GetBytes(pending.Text)]), token);
                sent = pending.Id;
                at = Stopwatch.GetTimestamp();
            }
            await Task.Delay(150, token);
        }
    }

    private async Task SendScreen(PeerConnection link, ChannelReader<Packet> acks, CancellationToken token)
    {
        (Guid Id, Raster Raster)? previous = null;
        CaptureTarget? prior = null;
        int budget = 96 * 1024;
        while (true)
        {
            token.ThrowIfCancellationRequested();
            CaptureTarget? selected = Volatile.Read(ref capture);
            if (canShare && !ReferenceEquals(selected, prior))
            {
                await link.Send(new(Kind.ScreenStopped, []), token);
                previous = null;
                prior = selected;
            }
            if (canShare && selected is not null)
            {
                (byte[] Data, Raster Raster)? update = null;
                try
                {
                    using var bitmap = selected.Capture();
                    update = Frames.Encode(bitmap, previous, budget);
                }
                catch (Exception error) when (error is IOException or ExternalException or ArgumentException)
                {
                    if (ReferenceEquals(Interlocked.CompareExchange(ref capture, null, selected), selected))
                        CaptureFailed?.Invoke(selected, error.Message);
                }
                if (update is { } encoded)
                {
                    var id = Guid.NewGuid();
                    long start = Stopwatch.GetTimestamp();
                    if (await Transmit(link, acks, selected, id, encoded.Data, token))
                    {
                        previous = (id, encoded.Raster);
                        double elapsed = Stopwatch.GetElapsedTime(start).TotalSeconds;
                        if (encoded.Data.Length >= 16 * 1024)
                            budget = Math.Clamp((budget + (int)(encoded.Data.Length * 2 / Math.Max(.15, elapsed))) / 2,
                                42 * 1024, 192 * 1024);
                    }
                    else
                    {
                        previous = null;
                        budget = Math.Max(42 * 1024, budget * 2 / 3);
                    }
                }
            }
            await Task.Delay(150, token);
        }
    }

    private async Task<bool> Transmit(PeerConnection link, ChannelReader<Packet> acks, CaptureTarget source,
        Guid id, byte[] bytes, CancellationToken token)
    {
        const int chunk = 3072, window = 6;
        int offset = 0, inFlight = 0;
        long started = Stopwatch.GetTimestamp();
        var identity = Wire.Id(id);
        while (ReferenceEquals(Volatile.Read(ref capture), source) && Stopwatch.GetElapsedTime(started).TotalSeconds < 7)
        {
            while (offset < bytes.Length && inFlight < window && ReferenceEquals(Volatile.Read(ref capture), source))
            {
                int size = Math.Min(chunk, bytes.Length - offset);
                var data = new byte[37 + size];
                identity.CopyTo(data, 0);
                data[36] = (byte)(offset + size == bytes.Length ? 3 : 2);
                Array.Copy(bytes, offset, data, 37, size);
                await link.Send(new(Kind.Image, data), token);
                offset += size;
                inFlight++;
            }
            while (acks.TryRead(out var ack))
            {
                if (ack.Data.Length < 36 || Wire.ReadId(ack.Data) != id) continue;
                if (ack.Data.Length != 36) return false;
                inFlight--;
            }
            if (offset == bytes.Length && inFlight == 0) return true;
            await Task.Delay(20, token);
        }
        return false;
    }
}
