using System.Text.Json;

namespace MacBridge;

internal static class WorkspaceTests
{
    public static void Run(string folder)
    {
        Require(WorkspaceGrid.Panorama.Valid && WorkspaceGrid.SideRail.Valid, "Invalid built-in layout");
        var grid = WorkspaceGrid.SideRail;
        Require(grid.Place(grid.Tiles[0] with { Width = 6 }) is null, "Overlapping tile was accepted");
        var removed = grid with { Tiles = grid.Tiles.Where(tile => tile.Block != WorkspaceBlock.Chat).ToArray() };
        var restored = removed.Add(WorkspaceBlock.Chat) ?? throw new Exception("Removed block could not be added");
        Require(restored.Valid && restored.Tiles.Length == 5, "Restored grid is invalid");
        var payload = JsonSerializer.Serialize(restored, WorkspaceGrid.Json);
        Require(WorkspaceGrid.ParseProposal("```json\n" + payload + "\n```").Tiles.SequenceEqual(restored.Tiles), "Fenced proposal lost rectangles");
        try
        {
            WorkspaceGrid.ParseProposal("""{"columns":8,"rows":8,"scale":100,"tiles":[{"block":"screen","column":2147483647,"row":0,"height":1,"width":1}]}""");
            throw new Exception("Out-of-bounds coordinate accepted");
        }
        catch (InvalidDataException) { }
        try
        {
            WorkspaceGrid.ParseProposal(payload.Replace("\"block\":\"screen\"", "\"block\":\"script\""));
            throw new Exception("Unknown block accepted");
        }
        catch (InvalidDataException) { }

        string path = Path.Combine(folder, "workspaces.json");
        var store = new WorkspaceStore(path);
        Require(store.ActiveGrid is null, "Standard layout should open initially");
        for (int index = 1; index <= 48; index++) store.Save(grid, $"Сценарий {index}", null);
        var reopened = new WorkspaceStore(path);
        Require(reopened.Saved.Count == 48 && reopened.Selected?.Name == "Сценарий 48", "Saved scenarios were lost");
        var id = reopened.Selected!.Id;
        reopened.Save(WorkspaceGrid.Panorama, "Утро", id);
        Require(reopened.Saved.Count == 48 && reopened.Selected?.Grid == WorkspaceGrid.Panorama, "Editing created a duplicate");
        reopened.Remove(id);
        Require(reopened.Selection == WorkspaceStore.Standard, "Removing active layout did not restore standard");
        reopened.Select(WorkspaceStore.Panorama);
        Require(new WorkspaceStore(path).ActiveGrid == WorkspaceGrid.Panorama, "Preset selection was lost");
    }

    private static void Require(bool condition, string reason)
    {
        if (!condition) throw new Exception(reason);
    }
}
