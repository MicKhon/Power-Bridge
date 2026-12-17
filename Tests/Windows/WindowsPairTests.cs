using System.Net;
using System.Net.Sockets;

namespace MacBridge;

internal static class WindowsPairTests
{
    public static async Task Run(string folder)
    {
        Invitations();
        await Connect(folder, connectorShares: true);
        await Connect(folder, connectorShares: false);
        Console.WriteLine("OK: Windows-to-Windows roles, bidirectional chat, frames, idle heartbeat and reconnect");
    }

    private static void Invitations()
    {
        Guid code = Guid.NewGuid();
        ulong address = 0x001A2B3C4D5E;
        Require(BluetoothInvitation.TryParse(code.ToString(), out var legacy) &&
            legacy == new BluetoothInvitation(code, 0, null), "Legacy Mac code was rejected");
        Require(BluetoothInvitation.TryParse($"{code}/17", out var mac) &&
            mac == new BluetoothInvitation(code, 17, null), "Mac code with a channel was rejected");
        string full = Bluetooth.FormatInvitation(code, address, 17);
        Require(BluetoothInvitation.TryParse($"  {full.ToLowerInvariant()}\n", out var windows) &&
            windows == new BluetoothInvitation(code, 17, address), "Windows code lost its paired Bluetooth address");
        foreach (var invalid in new[] { $"{code}/0", $"{code}/000000000000/17", $"{code}/123456789XYZ/17",
                     $"{code}/123456789ABC/31", $"{code}/123456789ABC/17/1" })
            Require(!BluetoothInvitation.TryParse(invalid, out _), "A malformed invitation was accepted");
    }

    private static async Task Connect(string folder, bool connectorShares)
    {
        Guid code = Guid.NewGuid();
        using var lifetime = new CancellationTokenSource(TimeSpan.FromSeconds(32));
        var token = lifetime.Token;
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var endpoint = (IPEndPoint)listener.LocalEndpoint;
        var firstSocket = new TaskCompletionSource<Socket>(TaskCreationOptions.RunContinuationsAsynchronously);
        int accepts = 0;

        var invited = new ClientSession(code, new ChatStore(Path.Combine(folder, $"win-invited-{code:N}.json")),
            async wait =>
            {
                var socket = await listener.AcceptSocketAsync(wait);
                if (Interlocked.Increment(ref accepts) == 1) firstSocket.TrySetResult(socket);
                return new NetworkStream(socket, ownsSocket: true);
            }, incoming: true);
        var connector = new ClientSession(code, new ChatStore(Path.Combine(folder, $"win-connector-{code:N}.json")),
            async wait =>
            {
                var socket = new Socket(SocketType.Stream, ProtocolType.Tcp);
                try
                {
                    await socket.ConnectAsync(endpoint, wait);
                    return new NetworkStream(socket, ownsSocket: true);
                }
                catch { socket.Dispose(); throw; }
            }, showLocalScreen: connectorShares);

        var invitedRole = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var connectorRole = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var firstFrame = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var nextFrame = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        invited.Role += value => invitedRole.TrySetResult(value);
        connector.Role += value => connectorRole.TrySetResult(value);
        var sender = connectorShares ? connector : invited;
        var viewer = connectorShares ? invited : connector;
        int frames = 0;
        viewer.Frame += frame =>
        {
            if (frame is null) return;
            frame.Dispose();
            if (Interlocked.Increment(ref frames) == 1) firstFrame.TrySetResult();
            else nextFrame.TrySetResult();
        };
        Task running = Task.WhenAll(invited.Run(token), connector.Run(token));
        try
        {
            Require(await invitedRole.Task.WaitAsync(token) == !connectorShares &&
                await connectorRole.Task.WaitAsync(token) == connectorShares, "The peers got incompatible screen roles");
            sender.Share(new CaptureTarget());
            await firstFrame.Task.WaitAsync(token);

            invited.Queue("Сообщение с первого Windows");
            connector.Queue("Ответ со второго Windows");
            await WaitForMessages(invited, 2, token);
            await WaitForMessages(connector, 2, token);

            if (connectorShares)
            {
                // The read deadline is 13 seconds. Neither chat nor screen sends data here.
                await Task.Delay(TimeSpan.FromSeconds(14), token);
                Require(Volatile.Read(ref accepts) == 1, "Idle Windows peers disconnected");
                (await firstSocket.Task.WaitAsync(token)).Shutdown(SocketShutdown.Both);
                connector.Queue("Сообщение после обрыва");
                await nextFrame.Task.WaitAsync(token);
                await WaitForMessages(invited, 3, token);
                await WaitForMessages(connector, 3, token);
                Require(Volatile.Read(ref accepts) > 1, "Windows peers failed to reconnect");
            }
        }
        finally
        {
            lifetime.Cancel();
            try { await running.WaitAsync(TimeSpan.FromSeconds(5)); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        }
    }

    private static async Task WaitForMessages(ClientSession session, int count, CancellationToken token)
    {
        while (true)
        {
            var history = session.HistoryItems;
            if (history.Length == count && history.All(entry => entry.Delivered) &&
                history.Select(entry => entry.Id).Distinct().Count() == count) return;
            await Task.Delay(50, token);
        }
    }

    private static void Require(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }
}
