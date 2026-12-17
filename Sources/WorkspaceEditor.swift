import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor final class WorkspacePickerState: ObservableObject {
    @Published var editor = false
    @Published var error = ""
}

struct WorkspacePicker: View {
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var preferences: BridgePreferences
    @StateObject private var state = WorkspacePickerState()

    var body: some View {
        Menu {
            choice("Стандартная", tag: WorkspaceStore.standard)
            choice("Панорама", tag: WorkspaceStore.panorama)
            ForEach(store.saved) { choice($0.name, tag: $0.tag) }
            Divider()
            Button("Конструктор…") { state.editor = true }
        } label: { Label("Раскладка", systemImage: "square.grid.2x2") }
        .fixedSize()
        .sheet(isPresented: $state.editor) {
            WorkspaceEditor(store: store, preferences: preferences)
        }
        .alert("Не удалось сохранить раскладку", isPresented: Binding(get: { !state.error.isEmpty }, set: { if !$0 { state.error = "" } })) {
            Button("Готово") { state.error = "" }
        } message: { Text(state.error) }
    }

    private func choice(_ title: String, tag: String) -> some View {
        Button {
            do { try store.select(tag) } catch { state.error = error.localizedDescription }
        } label: {
            if store.selection == tag { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }
}

@MainActor private final class WorkspaceDraft: ObservableObject {
    @Published var grid: WorkspaceGrid
    @Published var name: String
    @Published var selected: ViewerBlock?
    @Published var brief = ""
    @Published var sketch: URL?
    @Published var issue = ""
    @Published var busy = false
    @Published var proposal: WorkspaceGrid?
    @Published var confirmDelete = false
    let id: UUID?
    var task: Task<Void, Never>?

    init(store: WorkspaceStore) {
        grid = store.activeGrid ?? .sideRail
        id = store.selected?.id
        name = store.selected?.name ?? "Моя раскладка"
    }

    func changeGrid(_ update: (inout WorkspaceGrid) -> Void) {
        var revised = grid
        update(&revised)
        if revised.valid { grid = revised; issue = "" }
        else { issue = "Блоки должны оставаться внутри сетки и не пересекаться." }
    }

    func changeTile(_ revised: WorkspaceTile) {
        changeGrid { grid in
            if let index = grid.tiles.firstIndex(where: { $0.block == revised.block }) { grid.tiles[index] = revised }
        }
    }
}

struct WorkspaceEditor: View {
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var preferences: BridgePreferences
    @StateObject private var draft: WorkspaceDraft
    @Environment(\.dismiss) private var dismiss

    init(store: WorkspaceStore, preferences: BridgePreferences) {
        self.store = store
        self.preferences = preferences
        _draft = StateObject(wrappedValue: WorkspaceDraft(store: store))
    }

    private var zoom: CGFloat { 52 * CGFloat(draft.grid.scale) / 100 }
    private var tile: WorkspaceTile? { draft.grid.tiles.first { $0.block == draft.selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Конструктор раскладок").font(.title2.bold())
                    Text("Перетащите блок или потяните за его нижний правый угол.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                TextField("Название", text: $draft.name).textFieldStyle(.roundedBorder).frame(width: 215)
            }
            .padding()
            Divider()
            HStack(alignment: .top, spacing: 0) {
                ScrollView([.horizontal, .vertical]) {
                    ZStack(alignment: .topLeading) {
                        Canvas { context, size in
                            var lines = Path()
                            for col in 0...draft.grid.columns {
                                let x = CGFloat(col) * zoom
                                lines.move(to: CGPoint(x: x, y: 0))
                                lines.addLine(to: CGPoint(x: x, y: size.height))
                            }
                            for row in 0...draft.grid.rows {
                                let y = CGFloat(row) * zoom
                                lines.move(to: CGPoint(x: 0, y: y))
                                lines.addLine(to: CGPoint(x: size.width, y: y))
                            }
                            context.stroke(lines, with: .color(.secondary.opacity(0.38)), lineWidth: 1)
                        }.accessibilityHidden(true)
                        ForEach(draft.grid.tiles) { tile in
                            WorkspaceEditorTile(tile: tile, cell: zoom, selected: draft.selected == tile.block) { changed in
                                draft.selected = changed.block
                                draft.changeTile(changed)
                            }
                        }
                    }
                    .frame(width: zoom * CGFloat(draft.grid.columns), height: zoom * CGFloat(draft.grid.rows))
                    .background(.quinary)
                    .padding(16)
                }
                .frame(maxWidth: .infinity)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Сетка").font(.headline)
                        Stepper("Колонки  \(draft.grid.columns)", value: dimension(\.columns), in: 2...12)
                        Stepper("Строки  \(draft.grid.rows)", value: dimension(\.rows), in: 2...16)
                        Stepper("Масштаб  \(draft.grid.scale)%", value: dimension(\.scale), in: 60...160, step: 10)
                        Menu("Размер сетки") {
                            ForEach([4, 6, 8, 10, 12], id: \.self) { size in
                                Button("\(size) × \(size)") {
                                    draft.changeGrid { $0.columns = size; $0.rows = size }
                                }
                            }
                        }
                        Divider()
                        Picker("Блок", selection: $draft.selected) {
                            Text("Выберите блок").tag(nil as ViewerBlock?)
                            ForEach(draft.grid.tiles) { Text($0.title).tag(Optional($0.block)) }
                        }
                        if let tile { inspector(tile) }
                        Menu("Добавить блок") {
                            let missing = ViewerBlock.allCases.filter { block in !draft.grid.tiles.contains { $0.block == block } }
                            ForEach(missing) { block in
                                Button(block.title) {
                                    if draft.grid.add(block) { draft.selected = block; draft.issue = "" }
                                    else { draft.issue = "Нет свободных ячеек. Увеличьте сетку или уменьшите блок." }
                                }
                            }
                        }
                        .disabled(draft.grid.tiles.count == ViewerBlock.allCases.count)
                        Divider()
                        assistant
                    }
                    .padding(14)
                }
                .frame(width: 298)
            }
            Divider()
            HStack {
                if draft.id != nil {
                    Button("Удалить раскладку…", role: .destructive) { draft.confirmDelete = true }
                }
                if !draft.issue.isEmpty {
                    Text(draft.issue).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(draft.issue)
                }
                Spacer(minLength: 6)
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                if draft.id != nil { Button("Сохранить копию") { save(copy: true) } }
                Button("Сохранить") { save(copy: false) }.buttonStyle(.borderedProminent)
            }
            .padding()
        }
        .frame(minWidth: 760, minHeight: 550)
        .onDisappear { draft.task?.cancel() }
        .confirmationDialog("Удалить эту раскладку?", isPresented: $draft.confirmDelete) {
            Button("Удалить", role: .destructive) {
                guard let id = draft.id else { return }
                do { try store.remove(id); dismiss() } catch { draft.issue = error.localizedDescription }
            }
        }
    }

    private func dimension(_ key: WritableKeyPath<WorkspaceGrid, Int>) -> Binding<Int> {
        Binding(get: { draft.grid[keyPath: key] }, set: { value in draft.changeGrid { $0[keyPath: key] = value } })
    }

    private func inspector(_ tile: WorkspaceTile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Название блока", text: Binding(get: { tile.label ?? tile.block.title }, set: {
                var revised = tile
                revised.label = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
                draft.changeTile(revised)
            })).textFieldStyle(.roundedBorder)
            Stepper("Левый край  \(tile.column + 1)", value: tileValue(tile, \.column), in: 0...(draft.grid.columns - tile.width))
            Stepper("Верхний край  \(tile.row + 1)", value: tileValue(tile, \.row), in: 0...(draft.grid.rows - tile.height))
            Stepper("Ширина  \(tile.width)", value: tileValue(tile, \.width), in: 1...(draft.grid.columns - tile.column))
            Stepper("Высота  \(tile.height)", value: tileValue(tile, \.height), in: 1...(draft.grid.rows - tile.row))
            Button("Убрать блок", role: .destructive) {
                draft.grid.tiles.removeAll { $0.block == tile.block }
                draft.selected = nil
                draft.issue = ""
            }
        }
    }

    private func tileValue(_ tile: WorkspaceTile, _ key: WritableKeyPath<WorkspaceTile, Int>) -> Binding<Int> {
        Binding(get: { tile[keyPath: key] }, set: {
            var revised = tile
            revised[keyPath: key] = $0
            draft.changeTile(revised)
        })
    }

    private var assistant: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Раскладка с ИИ", systemImage: "sparkles").font(.headline)
            TextField("Например, большой экран и чат справа", text: $draft.brief, axis: .vertical)
                .lineLimit(2...4).textFieldStyle(.roundedBorder)
            HStack {
                Button("Прикрепить эскиз…") { chooseSketch() }
                if draft.sketch != nil {
                    Button("Убрать") { draft.sketch = nil }.buttonStyle(.link)
                }
            }
            if let sketch = draft.sketch { Text(sketch.lastPathComponent).font(.caption).lineLimit(1) }
            Text("Описание и выбранный эскиз отправляются вашему API-провайдеру.").font(.caption).foregroundStyle(.secondary)
            Button(draft.busy ? "Готовим предложение…" : "Предложить раскладку") { requestProposal() }
                .disabled(draft.busy || (draft.brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.sketch == nil))
            if let proposed = draft.proposal {
                Text("Предложение · \(proposed.columns) × \(proposed.rows) · \(proposed.tiles.count) блоков").font(.caption)
                Button("Загрузить в редактор") {
                    draft.grid = proposed
                    draft.selected = nil
                    draft.proposal = nil
                    draft.issue = ""
                }
            }
        }
    }

    private func chooseSketch() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK { draft.sketch = panel.url }
    }

    private func requestProposal() {
        guard let config = preferences.visionConfiguration else {
            draft.issue = "Укажите API-ключ и модель в настройках «ИИ и речь»."
            return
        }
        let current = draft.grid
        let description = draft.brief
        let sketch = draft.sketch
        draft.issue = ""
        draft.busy = true
        draft.proposal = nil
        draft.task = Task {
            defer { draft.busy = false }
            do {
                let jpeg = try await Task.detached(priority: .utility) { try sketch.map(WorkspaceSketch.load) }.value
                try Task.checkCancellation()
                let json = String(decoding: try JSONEncoder().encode(current), as: UTF8.self)
                let result = try await CloudTools.layoutDraft(config, brief: "Текущая раскладка: \(json)\nПожелания: \(description)", sketch: jpeg)
                try Task.checkCancellation()
                draft.proposal = try WorkspaceGrid.proposal(result)
            } catch {
                if !Task.isCancelled { draft.issue = error.localizedDescription }
            }
        }
    }

    private func save(copy: Bool) {
        let clean = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = copy && store.selected?.name == clean ? clean + " (копия)" : clean
        do { try store.save(draft.grid, name: name, replacing: copy ? nil : draft.id); dismiss() }
        catch { draft.issue = error.localizedDescription }
    }
}

private enum WorkspaceSketch {
    static func load(_ url: URL) throws -> Data {
        _ = url.startAccessingSecurityScopedResource()
        defer { url.stopAccessingSecurityScopedResource() }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 24 * 1024 * 1024,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600
              ] as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        return try FrameJPEG.encode(frame)
    }
}

@MainActor private final class WorkspaceDrag: ObservableObject {
    @Published var move = CGSize.zero
    @Published var resize = CGSize.zero
}

private struct WorkspaceEditorTile: View {
    let tile: WorkspaceTile
    let cell: CGFloat
    let selected: Bool
    let commit: (WorkspaceTile) -> Void
    @StateObject private var drag = WorkspaceDrag()

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Button { commit(tile) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Label(tile.title, systemImage: tile.block.symbol).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text("\(tile.width) × \(tile.height)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .onChanged { drag.move = $0.translation }
                .onEnded {
                    var changed = tile
                    changed.column += steps($0.translation.width)
                    changed.row += steps($0.translation.height)
                    drag.move = .zero
                    commit(changed)
                })

            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.caption.weight(.medium))
                .padding(7)
                .contentShape(Rectangle())
                .accessibilityLabel("Изменить размер блока")
                .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { drag.resize = $0.translation }
                    .onEnded {
                        var changed = tile
                        changed.width = max(1, tile.width + steps($0.translation.width))
                        changed.height = max(1, tile.height + steps($0.translation.height))
                        drag.resize = .zero
                        commit(changed)
                    })
        }
        .frame(width: max(cell - 4, cell * CGFloat(tile.width) + drag.resize.width - 4),
               height: max(cell - 4, cell * CGFloat(tile.height) + drag.resize.height - 4))
        .background(.background, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.5), lineWidth: selected ? 2 : 1))
        .offset(x: cell * CGFloat(tile.column) + 2 + drag.move.width,
                y: cell * CGFloat(tile.row) + 2 + drag.move.height)
        .zIndex(drag.move == .zero && drag.resize == .zero ? 0 : 1)
    }

    private func steps(_ offset: CGFloat) -> Int { Int((offset / cell).rounded()) }
}
