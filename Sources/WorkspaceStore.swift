import Combine
import Foundation

struct SavedWorkspace: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var grid: WorkspaceGrid

    var tag: String { id.uuidString }
}

@MainActor final class WorkspaceStore: ObservableObject {
    nonisolated static let standard = "standard"
    nonisolated static let panorama = "panorama"
    private struct Library: Codable {
        var selection = WorkspaceStore.standard
        var saved: [SavedWorkspace] = []
    }

    @Published private var library: Library
    private let file: URL

    init(file: URL = URL.applicationSupportDirectory.appending(path: "MacBridge/workspaces.json")) {
        self.file = file
        var initial = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Library.self, from: $0) } ?? Library()
        initial.saved = initial.saved.filter { $0.grid.valid }
        if ![Self.standard, Self.panorama].contains(initial.selection),
           !initial.saved.contains(where: { $0.tag == initial.selection }) { initial.selection = Self.standard }
        library = initial
    }

    var selection: String { library.selection }
    var saved: [SavedWorkspace] { library.saved }
    var selected: SavedWorkspace? { saved.first { $0.tag == selection } }

    var activeGrid: WorkspaceGrid? {
        if selection == Self.panorama { return .panorama }
        return selected?.grid
    }

    func select(_ tag: String) throws {
        guard [Self.standard, Self.panorama].contains(tag) || saved.contains(where: { $0.tag == tag }) else { return }
        var changed = library
        changed.selection = tag
        try persist(changed)
    }

    func save(_ grid: WorkspaceGrid, name: String, replacing id: UUID?) throws {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 80 else { throw WorkspaceIssue.name }
        guard grid.valid else { throw WorkspaceIssue.invalidProposal }
        guard !saved.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(clean) == .orderedSame }),
              !["Стандартная", "Панорама"].contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame })
        else { throw WorkspaceIssue.duplicateName }
        var changed = library
        let item = SavedWorkspace(id: id ?? UUID(), name: clean, grid: grid)
        if let index = saved.firstIndex(where: { $0.id == item.id }) { changed.saved[index] = item }
        else { changed.saved.append(item) }
        changed.selection = item.tag
        try persist(changed)
    }

    func remove(_ id: UUID) throws {
        var changed = library
        changed.saved.removeAll { $0.id == id }
        if changed.selection == id.uuidString { changed.selection = Self.standard }
        try persist(changed)
    }

    private func persist(_ changed: Library) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(changed).write(to: file, options: .atomic)
        library = changed
    }
}
