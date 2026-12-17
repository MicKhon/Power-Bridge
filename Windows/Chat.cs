using System.Text;
using System.Text.Json;

namespace MacBridge;

internal record ChatEntry(Guid Id, string Text, bool Outgoing, bool Delivered);

internal sealed class ChatStore
{
    private readonly object gate = new();
    private readonly string path;
    private List<ChatEntry> entries;

    public ChatStore(Guid invitation) : this(Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MacBridge", invitation.ToString("N") + ".json")) { }

    internal ChatStore(string path)
    {
        this.path = path;
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        entries = File.Exists(path) ? JsonSerializer.Deserialize<List<ChatEntry>>(File.ReadAllText(path)) ?? [] : [];
    }

    public ChatEntry[] Read() { lock (gate) return entries.ToArray(); }

    public void Append(ChatEntry entry)
    {
        if (!Valid(entry.Text)) throw new InvalidDataException("Сообщение должно занимать от 1 до 2000 байт.");
        lock (gate)
        {
            if (entries.Exists(item => item.Id == entry.Id)) return;
            Save([.. entries, entry]);
        }
    }

    public void Deliver(Guid id)
    {
        lock (gate)
        {
            var index = entries.FindIndex(item => item.Id == id && item.Outgoing && !item.Delivered);
            if (index < 0) return;
            var updated = entries.ToList();
            updated[index] = entries[index] with { Delivered = true };
            Save(updated);
        }
    }

    public static bool Valid(string text) => !string.IsNullOrWhiteSpace(text) && Encoding.UTF8.GetByteCount(text) <= 2000;

    private void Save(List<ChatEntry> updated)
    {
        File.WriteAllText(path + ".tmp", JsonSerializer.Serialize(updated));
        File.Move(path + ".tmp", path, overwrite: true);
        entries = updated;
    }
}
