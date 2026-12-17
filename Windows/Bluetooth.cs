using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;

namespace MacBridge;

internal sealed record BluetoothPeer(ulong Address, string Name)
{
    public override string ToString() => Name;
}

internal static class Bluetooth
{
    private const AddressFamily Family = (AddressFamily)32;
    private const ProtocolType Rfcomm = (ProtocolType)3;
    private const SocketOptionName RequireAuthentication = unchecked((SocketOptionName)0x80000001);

    public static async Task<Stream> Connect(BluetoothPeer device, Guid code, int port, CancellationToken token)
    {
        if (port is > 0 and <= 30)
        {
            using var direct = CancellationTokenSource.CreateLinkedTokenSource(token);
            direct.CancelAfter(TimeSpan.FromSeconds(6));
            try { return await Open(new BluetoothEndpoint(device.Address, Guid.Empty, port), direct.Token); }
            catch (SocketException) when (!token.IsCancellationRequested) { }
            catch (OperationCanceledException) when (!token.IsCancellationRequested) { }
        }
        return await Open(new BluetoothEndpoint(device.Address, Wire.Service(code), 0), token);
    }

    private static async Task<Stream> Open(BluetoothEndpoint endpoint, CancellationToken token)
    {
        var socket = new Socket(Family, SocketType.Stream, Rfcomm);
        try
        {
            using var registration = token.Register(socket.Dispose);
            await Task.Run(() => socket.Connect(endpoint), token);
            token.ThrowIfCancellationRequested();
            return new NetworkStream(socket, ownsSocket: true);
        }
        catch
        {
            socket.Dispose();
            token.ThrowIfCancellationRequested();
            throw;
        }
    }

    public static IReadOnlyList<BluetoothPeer> Paired()
    {
        var search = new Search { Size = (uint)Marshal.SizeOf<Search>(), Authenticated = 1, Remembered = 1, Connected = 1 };
        var info = new Device { Size = (uint)Marshal.SizeOf<Device>() };
        nint handle = BluetoothFindFirstDevice(ref search, ref info);
        if (handle == 0) return [];
        var devices = new Dictionary<ulong, BluetoothPeer>();
        try
        {
            do
            {
                if (info.Address != 0)
                    devices[info.Address] = new(info.Address, string.IsNullOrWhiteSpace(info.Name)
                        ? info.Address.ToString("X12") : $"{info.Name} ({info.Address:X12})");
                info = new Device { Size = (uint)Marshal.SizeOf<Device>() };
            } while (BluetoothFindNextDevice(handle, ref info));
        }
        finally { BluetoothFindDeviceClose(handle); }
        return devices.Values.OrderBy(item => item.Name).ToArray();
    }

    internal sealed class Listener(Guid code, Action<string> ready) : IDisposable
    {
        private Socket? socket;
        private BluetoothEndpoint? endpoint;

        private Socket Open()
        {
            var listener = new Socket(Family, SocketType.Stream, Rfcomm);
            try
            {
                listener.SetSocketOption((SocketOptionLevel)Rfcomm, RequireAuthentication, 1);
                listener.Bind(endpoint ?? new BluetoothEndpoint(0, Guid.Empty, -1)); // BT_PORT_ANY
                if (listener.LocalEndPoint is not BluetoothEndpoint local || local.Address == 0 || local.Port is < 1 or > 30)
                    throw new IOException("Windows не вернула адрес и канал Bluetooth RFCOMM.");
                listener.Listen(1);
                endpoint = local;
                ready(FormatInvitation(code, local.Address, local.Port));
                return listener;
            }
            catch
            {
                listener.Dispose();
                throw;
            }
        }

        public async Task<Stream> Accept(CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            var listener = socket ??= Open();
            using var registration = token.Register(listener.Dispose);
            Socket? accepted = null;
            try
            {
                // Use Winsock accept for AF_BTH; no IP socket extensions are needed.
                accepted = await Task.Run(() => listener.Accept(), token);
                token.ThrowIfCancellationRequested();
                return new NetworkStream(accepted, ownsSocket: true);
            }
            catch
            {
                accepted?.Dispose();
                Dispose();
                token.ThrowIfCancellationRequested();
                throw;
            }
        }

        public void Dispose()
        {
            socket?.Dispose();
            socket = null;
        }
    }

    internal static string FormatInvitation(Guid code, ulong address, int port) =>
        FormattableString.Invariant($"{code:D}/{address:X12}/{port}");

    internal static byte[] EncodeAddress(ulong address, Guid service, int port)
    {
        // SOCKADDR_BTH is packed: USHORT family, ULONGLONG address, GUID, ULONG port.
        var bytes = new byte[30];
        BinaryPrimitives.WriteUInt16LittleEndian(bytes, (ushort)Family);
        BinaryPrimitives.WriteUInt64LittleEndian(bytes.AsSpan(2), address);
        service.TryWriteBytes(bytes.AsSpan(10, 16));
        BinaryPrimitives.WriteUInt32LittleEndian(bytes.AsSpan(26), (uint)port);
        return bytes;
    }

    private sealed class BluetoothEndpoint(ulong address, Guid service, int port) : EndPoint
    {
        public ulong Address => address;
        public int Port => port;
        public override AddressFamily AddressFamily => Family;
        public override SocketAddress Serialize()
        {
            var result = new SocketAddress(Family, 30);
            EncodeAddress(address, service, port).CopyTo(result.Buffer);
            return result;
        }
        public override EndPoint Create(SocketAddress socketAddress)
        {
            var bytes = socketAddress.Buffer.Span;
            if (bytes.Length < 30 || socketAddress.Family != Family)
                throw new ArgumentException("Неверный адрес Bluetooth.", nameof(socketAddress));
            return new BluetoothEndpoint(BinaryPrimitives.ReadUInt64LittleEndian(bytes[2..]),
                new Guid(bytes.Slice(10, 16)), BinaryPrimitives.ReadInt32LittleEndian(bytes[26..]));
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Search
    {
        public uint Size;
        public int Authenticated, Remembered, Unknown, Connected, Inquiry;
        public byte TimeoutMultiplier;
        public nint Radio;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Device
    {
        public uint Size;
        public ulong Address;
        public uint Class;
        public int Connected, Remembered, Authenticated;
        public SystemTime LastSeen, LastUsed;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 248)] public string Name;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SystemTime
    {
        public ushort Year, Month, DayOfWeek, Day, Hour, Minute, Second, Milliseconds;
    }

    [DllImport("bthprops.cpl", ExactSpelling = true)]
    private static extern nint BluetoothFindFirstDevice(ref Search search, ref Device device);
    [DllImport("bthprops.cpl", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool BluetoothFindNextDevice(nint handle, ref Device device);
    [DllImport("bthprops.cpl", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool BluetoothFindDeviceClose(nint handle);
}
