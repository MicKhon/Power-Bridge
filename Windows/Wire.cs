using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace MacBridge;

internal enum Kind : byte { Hello = 1, Proof, Ping, Pong, Message, Delivered, Image, ImageAck, ScreenStopped, Sealed, ScreenRole, Caption }
internal record Packet(Kind Kind, byte[] Data);

internal static class CaptionWire
{
    public static readonly byte[] Probe = "macbridge/captions?1"u8.ToArray();
    public static readonly byte[] Reply = "macbridge/captions!1"u8.ToArray();
    public const int Limit = 1200;

    public static byte[] Encode(string text)
    {
        var bytes = new byte[Limit];
        int written = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (!rune.TryEncodeToUtf8(bytes.AsSpan(written), out int count)) break;
            written += count;
        }
        return bytes[..written];
    }

    public static string? Decode(byte[] bytes)
    {
        if (bytes.Length is 0 or > Limit) return null;
        try
        {
            string text = new UTF8Encoding(false, true).GetString(bytes);
            return string.IsNullOrWhiteSpace(text) ? null : text;
        }
        catch (DecoderFallbackException) { return null; }
    }
}

internal static class Wire
{
    public static byte[] Id(Guid id) => Encoding.ASCII.GetBytes(id.ToString().ToUpperInvariant());
    public static Guid ReadId(ReadOnlySpan<byte> bytes) =>
        bytes.Length >= 36 && Guid.TryParseExact(Encoding.ASCII.GetString(bytes[..36]), "D", out var id)
            ? id : throw new InvalidDataException("Неверный идентификатор пакета.");

    public static Guid Service(Guid code) =>
        new(SHA256.HashData([.. "mac-bridge-service/1/"u8, .. Id(code)]).AsSpan(0, 16), bigEndian: true);

    public static byte[] Proof(Guid code, bool host, byte[] hostNonce, byte[] guestNonce) =>
        HMACSHA256.HashData(Id(code), Context("mac-bridge-auth/1", host, hostNonce, guestNonce));

    public static byte[] Key(Guid code, bool host, byte[] hostNonce, byte[] guestNonce) =>
        HKDF.DeriveKey(HashAlgorithmName.SHA256, Id(code), 32, null,
            Context("mac-bridge-channel/1", host, hostNonce, guestNonce));

    private static byte[] Context(string label, bool host, byte[] hostNonce, byte[] guestNonce) =>
        [.. Encoding.ASCII.GetBytes(label), host ? (byte)1 : (byte)0, .. hostNonce, .. guestNonce];

    public static async Task<Packet> Read(Stream stream, CancellationToken token)
    {
        var header = new byte[3];
        await stream.ReadExactlyAsync(header, token);
        int length = BinaryPrimitives.ReadUInt16BigEndian(header.AsSpan(1));
        if (length > 4096 || !Enum.IsDefined((Kind)header[0])) throw new InvalidDataException("Неверный пакет Bluetooth.");
        var data = new byte[length];
        await stream.ReadExactlyAsync(data, token);
        return new Packet((Kind)header[0], data);
    }

    public static async Task Write(Stream stream, Packet packet, CancellationToken token)
    {
        if (packet.Data.Length > 4096) throw new InvalidDataException("Пакет Bluetooth слишком велик.");
        var bytes = new byte[3 + packet.Data.Length];
        bytes[0] = (byte)packet.Kind;
        BinaryPrimitives.WriteUInt16BigEndian(bytes.AsSpan(1), (ushort)packet.Data.Length);
        packet.Data.CopyTo(bytes, 3);
        await stream.WriteAsync(bytes, token);
    }
}

internal sealed class PacketCipher(byte[] key) : IDisposable
{
    private readonly ChaCha20Poly1305 cipher = new(key);
    private ulong sequence;

    public Packet Seal(Packet packet)
    {
        byte[] plaintext = [(byte)packet.Kind, .. packet.Data];
        var result = new byte[12 + plaintext.Length + 16];
        BinaryPrimitives.WriteUInt64BigEndian(result.AsSpan(4), sequence);
        cipher.Encrypt(result.AsSpan(0, 12), plaintext, result.AsSpan(12, plaintext.Length), result.AsSpan(^16));
        sequence++;
        return new Packet(Kind.Sealed, result);
    }

    public Packet Open(Packet packet)
    {
        var bytes = packet.Data.AsSpan();
        if (packet.Kind != Kind.Sealed || bytes.Length < 29 || BinaryPrimitives.ReadUInt32BigEndian(bytes) != 0 ||
            BinaryPrimitives.ReadUInt64BigEndian(bytes[4..]) != sequence)
            throw new InvalidDataException("Защищённые пакеты получены вне очереди.");
        var plaintext = new byte[bytes.Length - 28];
        cipher.Decrypt(bytes[..12], bytes[12..^16], bytes[^16..], plaintext);
        sequence++;
        if (!Enum.IsDefined((Kind)plaintext[0])) throw new InvalidDataException("Неизвестный тип пакета.");
        return new Packet((Kind)plaintext[0], plaintext[1..]);
    }

    public void Dispose() => cipher.Dispose();
}

internal sealed class PeerConnection(Stream stream, Guid code, bool protocolHost) : IDisposable
{
    private readonly SemaphoreSlim writes = new(1, 1);
    private readonly CancellationTokenSource closed = new();
    private PacketCipher? outgoing;
    private PacketCipher? incoming;
    public CancellationToken Closed => closed.Token;

    public async Task Authenticate(CancellationToken token)
    {
        byte[] nonce = RandomNumberGenerator.GetBytes(32);
        var hello = new Packet(Kind.Hello, nonce);
        if (protocolHost) await Wire.Write(stream, hello, token);
        var greeting = await Wire.Read(stream, token);
        if (greeting.Kind != Kind.Hello || greeting.Data.Length != 32)
            throw new InvalidDataException("Второй компьютер не прислал приветствие Power Bridge.");
        if (!protocolHost) await Wire.Write(stream, hello, token);
        byte[] hostNonce = protocolHost ? nonce : greeting.Data;
        byte[] guestNonce = protocolHost ? greeting.Data : nonce;
        var localProof = new Packet(Kind.Proof, Wire.Proof(code, protocolHost, hostNonce, guestNonce));
        if (!protocolHost) await Wire.Write(stream, localProof, token);
        var proof = await Wire.Read(stream, token);
        if (proof.Kind != Kind.Proof ||
            !CryptographicOperations.FixedTimeEquals(proof.Data, Wire.Proof(code, !protocolHost, hostNonce, guestNonce)))
            throw new InvalidDataException("Код сеанса не совпадает.");
        if (protocolHost) await Wire.Write(stream, localProof, token);
        incoming = new(Wire.Key(code, !protocolHost, hostNonce, guestNonce));
        outgoing = new(Wire.Key(code, protocolHost, hostNonce, guestNonce));
    }

    public async Task<Packet> Read(CancellationToken token)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token, Closed);
        timeout.CancelAfter(TimeSpan.FromSeconds(13));
        try { return incoming!.Open(await Wire.Read(stream, timeout.Token)); }
        catch (OperationCanceledException) when (!token.IsCancellationRequested && !Closed.IsCancellationRequested)
        { throw new IOException("Второй компьютер не ответил вовремя."); }
    }

    public async Task Send(Packet packet, CancellationToken token)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token, Closed);
        timeout.CancelAfter(TimeSpan.FromSeconds(10));
        await writes.WaitAsync(timeout.Token);
        try { await Wire.Write(stream, outgoing!.Seal(packet), timeout.Token); }
        catch { Abort(); throw; }
        finally { writes.Release(); }
    }

    public async Task SendCaption(byte[] bytes, CancellationToken token)
    {
        if (!writes.Wait(0, token)) return;
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token, Closed);
        timeout.CancelAfter(TimeSpan.FromSeconds(10));
        try { await Wire.Write(stream, outgoing!.Seal(new(Kind.Caption, bytes)), timeout.Token); }
        catch { Abort(); throw; }
        finally { writes.Release(); }
    }

    public void Abort() => closed.Cancel();

    public void Dispose()
    {
        Abort();
        incoming?.Dispose();
        stream.Dispose();
        // Wait for a concurrent screen or chat send before destroying its cipher.
        writes.Wait();
        try { outgoing?.Dispose(); }
        finally { writes.Release(); }
    }
}
