import Foundation

@MainActor func testWorkspaces() throws {
    require(WorkspaceGrid.panorama.valid && WorkspaceGrid.sideRail.valid, "Invalid built-in grid")
    var grid = WorkspaceGrid.sideRail
    let before = grid
    var tile = grid.tiles[0]
    tile.width += 1
    require(!grid.place(tile) && grid == before, "Overlapping edit changed active grid")
    grid.tiles.removeAll { $0.block == .chat }
    require(grid.add(.chat) && grid.valid, "Removed block could not be added")
    let payload = String(decoding: try JSONEncoder().encode(grid), as: UTF8.self)
    require(try WorkspaceGrid.proposal("```json\n" + payload + "\n```") == grid, "Fenced proposal lost coordinates")
    rejects({ _ = try WorkspaceGrid.proposal(payload.replacingOccurrences(of: "\"block\":\"screen\"", with: "\"block\":\"script\"")) }, "Unknown block accepted")
    rejects({ _ = try WorkspaceGrid.proposal(#"{"columns":8,"rows":8,"scale":100,"tiles":[{"block":"screen","column":9223372036854775807,"row":0,"height":1,"width":1}]}"#) }, "Out-of-bounds coordinate accepted")

    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "layouts.json")
    let store = WorkspaceStore(file: file)
    require(store.activeGrid == nil, "Standard layout should open initially")
    for index in 1...48 {
        try store.save(grid, name: "Сценарий \(index)", replacing: nil)
    }
    let reopened = WorkspaceStore(file: file)
    require(reopened.saved.count == 48 && reopened.selected?.name == "Сценарий 48", "Saved scenarios were lost")
    let selected = reopened.selected!.id
    try reopened.save(.panorama, name: "Утро", replacing: selected)
    require(reopened.saved.count == 48 && reopened.selected?.grid == .panorama, "Editing created a duplicate")
    try reopened.remove(selected)
    require(reopened.selection == WorkspaceStore.standard, "Removing active scenario did not restore standard layout")
    try reopened.select(WorkspaceStore.panorama)
    require(WorkspaceStore(file: file).activeGrid == .panorama, "Built-in preset selection was lost")
}
