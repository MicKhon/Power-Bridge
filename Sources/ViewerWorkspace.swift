import AppKit
import SwiftUI

@MainActor private final class ViewerPanels: ObservableObject {
    @Published var chat = true
    @Published var text = false
    @Published var captions = false
    @Published var assistant = true
    @Published var confirmAuto = false
}

struct ViewerWorkspace: View {
    @ObservedObject var session: Session
    @ObservedObject var preferences: BridgePreferences
    @ObservedObject var layouts: WorkspaceStore
    @StateObject private var panels = ViewerPanels()
    @StateObject private var assistant = FrameAssistant()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let grid = layouts.activeGrid { customWorkspace(grid) }
            else { standardWorkspace }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            while !Task.isCancelled {
                if showsAssistant, session.connected, let frame = session.displayFrame { assistant.analyze(frame) }
                do { try await Task.sleep(for: .milliseconds(400)) }
                catch { return }
            }
        }
        .onChange(of: session.connected) {
            if !session.connected { assistant.pause() }
        }
        .onChange(of: session.displayFrame?.id) {
            if session.displayFrame == nil { assistant.pause() }
        }
        .onChange(of: showsAssistant) {
            if !showsAssistant { assistant.reset() }
        }
        .onDisappear { assistant.reset() }
        .confirmationDialog("Включить Full Auto?", isPresented: $panels.confirmAuto) {
            Button("Включить Full Auto") {
                if let config = preferences.visionConfiguration {
                    assistant.enable(config, pattern: preferences.pattern)
                }
            }
        } message: {
            Text("Кадры демонстрации будут отправляться в \(preferences.endpoint) при изменении изображения. Включайте режим с согласия ведущего.")
        }
    }

    private var showsAssistant: Bool {
        layouts.activeGrid?.tiles.contains(where: { $0.block == .assistant }) ?? true
    }

    private var standardWorkspace: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 10) {
                viewport(title: ViewerBlock.screen.title, minimumHeight: 170)
                block(.text, title: ViewerBlock.text.title)
            }
            ScrollView {
                VStack(spacing: 10) {
                    block(.assistant, title: ViewerBlock.assistant.title)
                    block(.captions, title: ViewerBlock.captions.title)
                    block(.chat, title: ViewerBlock.chat.title)
                }
            }
            .frame(width: 302)
        }
    }

    private func customWorkspace(_ grid: WorkspaceGrid) -> some View {
        GeometryReader { geometry in
            let scale = CGFloat(grid.scale) / 100
            let unitWidth = max(62, geometry.size.width / CGFloat(grid.columns)) * scale
            let unitHeight = max(66, geometry.size.height / CGFloat(grid.rows)) * scale
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    ForEach(grid.tiles) { tile in
                        let width = max(1, CGFloat(tile.width) * unitWidth - 8)
                        let height = max(1, CGFloat(tile.height) * unitHeight - 8)
                        Group {
                            if tile.block == .screen { viewport(title: tile.title, minimumHeight: 0) }
                            else { block(tile.block, title: tile.title, widget: true) }
                        }
                        .frame(width: width, height: height, alignment: .topLeading)
                        .background(.quinary, in: RoundedRectangle(cornerRadius: 10))
                        .clipped()
                        .offset(x: CGFloat(tile.column) * unitWidth, y: CGFloat(tile.row) * unitHeight)
                    }
                    if grid.tiles.isEmpty {
                        Text("В этой раскладке нет блоков. Добавьте их в конструкторе.").foregroundStyle(.secondary).padding()
                    }
                }
                .frame(width: CGFloat(grid.columns) * unitWidth, height: CGFloat(grid.rows) * unitHeight, alignment: .topLeading)
            }
        }
    }

    @ViewBuilder private func block(_ kind: ViewerBlock, title: String, widget: Bool = false) -> some View {
        switch kind {
        case .screen: viewport(title: title, minimumHeight: 0)
        case .text:
            module(title, icon: kind.symbol, expanded: $panels.text, growsUp: !widget, widget: widget) {
                VStack(alignment: .leading, spacing: 8) {
                    ViewThatFits(in: .horizontal) {
                        HStack { textActions; textStatus }
                        VStack(alignment: .leading) { textActions; textStatus }
                    }
                    if !session.recognizedScreenText.isEmpty { scrollText(session.recognizedScreenText, height: 96) }
                }
            }
        case .assistant:
            module(title, icon: kind.symbol, expanded: $panels.assistant, widget: widget) { assistantContent }
        case .captions:
            module(title, icon: kind.symbol, expanded: $panels.captions, widget: widget) {
                if session.captions.isEmpty {
                    Text("Ожидание реплик от ведущего").font(.caption).foregroundStyle(.secondary)
                } else {
                    scrollText(session.captions.joined(separator: "\n\n"), height: 92)
                    Button("Скопировать расшифровку") { copy(session.captions.joined(separator: "\n\n")) }
                }
            }
        case .chat:
            module(title, icon: kind.symbol, expanded: $panels.chat, widget: widget) {
                ChatPanel(session: session, preferences: preferences, embedded: true, openMain: {})
            }
        }
    }

    @ViewBuilder private var textActions: some View {
        Button("Распознать кадр") { session.readTextFromScreen() }
            .help("Клавиша = распознаёт текст текущего кадра и сразу копирует его")
            .disabled(!session.canCopyText)
        Button("Скопировать") { copy(session.recognizedScreenText) }.disabled(session.recognizedScreenText.isEmpty)
    }

    @ViewBuilder private var textStatus: some View {
        if let message = session.textCopyState.message { Text(message).font(.caption).foregroundStyle(.secondary) }
    }

    private func viewport(title: String, minimumHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack {
                Label(title, systemImage: "display").font(.headline).lineLimit(1)
                Spacer()
                if let frame = session.displayFrame {
                    Text("\(frame.pixels.width) × \(frame.pixels.height)").monospacedDigit()
                }
                Label(session.connected ? "Bluetooth" : "Ожидание связи",
                      systemImage: session.connected ? "checkmark.circle.fill" : "circle.dotted")
                    .foregroundStyle(session.connected ? Color.green : Color.secondary)
            }
            .font(.caption)
            .padding(10)
            if let frame = session.displayFrame {
                GeometryReader { geometry in
                    Image(nsImage: frame.image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
                .background(.black)
                .overlay(alignment: .topLeading) {
                    if !session.connected {
                        Text("Переподключение · последний кадр")
                            .padding(7)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                            .padding(8)
                    }
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "display").font(.title2)
                    Text(session.connected ? "Ожидание демонстрации" : "Ожидание соединения")
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quinary)
            }
            if session.showCaptions, let latest = session.captions.last {
                HStack {
                    Text(latest).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Скрыть") { session.showCaptions = false }
                }
                .font(.caption)
                .padding(8)
            } else if !session.captions.isEmpty {
                Button("Показать субтитры") { session.showCaptions = true }
                    .buttonStyle(.link)
                    .padding(5)
            }
        }
        .frame(minHeight: minimumHeight)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var assistantContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(assistant.enabled ? "Остановить Full Auto" : "Включить Full Auto") {
                    if assistant.enabled { assistant.disable() }
                    else { panels.confirmAuto = true }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!assistant.enabled && preferences.visionConfiguration == nil)
                if assistant.busy { ProgressView().controlSize(.small) }
            }
            if preferences.visionConfiguration == nil {
                SettingsLink { Text("Настроить API") }.buttonStyle(.link)
            } else if assistant.enabled {
                Text(!session.connected || session.displayFrame == nil ? "Ждём свежий кадр" : assistant.busy ? "Анализируем кадр…" : "Анализ новых кадров включён")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !assistant.failure.isEmpty {
                Text(assistant.failure).font(.caption).foregroundStyle(.orange)
            }
            if !assistant.answer.isEmpty {
                if let time = assistant.frameTime {
                    Text("Ответ по кадру \(time.formatted(.dateTime.hour().minute().second()))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                scrollText(assistant.answer, height: 98)
                HStack {
                    Button("Скопировать") { copy(assistant.answer) }
                    Button("В черновик чата") {
                        if !session.draft.isEmpty { session.draft += "\n\n" }
                        session.draft += assistant.answer
                        withAnimation(animation) { panels.chat = true }
                    }
                }
            }
        }
    }

    private var animation: Animation? { reduceMotion ? nil : .smooth(duration: 0.24, extraBounce: 0) }

    private func module<Content: View>(_ title: String, icon: String, expanded: Binding<Bool>,
                                       growsUp: Bool = false, widget: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        let control = Button {
            withAnimation(animation) { expanded.wrappedValue.toggle() }
        } label: {
            HStack {
                Label(title, systemImage: icon).font(.headline).lineLimit(1)
                Spacer()
                Image(systemName: expanded.wrappedValue ? "chevron.down" : growsUp ? "chevron.up" : "chevron.right")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded.wrappedValue ? "Раскрыто" : "Свёрнуто")

        return VStack(alignment: .leading, spacing: 8) {
            if !growsUp { control }
            if expanded.wrappedValue {
                if !growsUp { Divider() }
                Group {
                    if widget { ScrollView { content().frame(maxWidth: .infinity, alignment: .leading) } }
                    else { content().frame(maxWidth: .infinity, alignment: .leading) }
                }
                .transition(reduceMotion ? .identity : .offset(y: growsUp ? 8 : -8).combined(with: .opacity))
                if growsUp { Divider() }
            }
            if growsUp { control }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func scrollText(_ text: String, height: CGFloat) -> some View {
        ScrollView {
            Text(text).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: height)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
