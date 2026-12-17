import AppKit
import SwiftUI

@main
struct MacBridgeApp: App {
    @StateObject private var session = Session()
    @StateObject private var preferences = BridgePreferences()
    @StateObject private var layouts = WorkspaceStore()
    @StateObject private var menuChat = MenuChat()

    var body: some Scene {
        Window("Power Bridge", id: "main") {
            BridgeView(session: session, preferences: preferences, layouts: layouts, menuChat: menuChat)
        }
        .defaultSize(width: 1040, height: 650)
        .commands {
            CommandGroup(replacing: .systemServices) {}
        }

        Settings { BridgeSettings(preferences: preferences) }
    }
}

struct BridgeView: View {
    @ObservedObject var session: Session
    @ObservedObject var preferences: BridgePreferences
    @ObservedObject var layouts: WorkspaceStore
    let menuChat: MenuChat
    @Environment(\.openWindow) private var openWindow
    @AppStorage("hostInvitation") private var hostInvitation = ""
    @AppStorage("guestInvitation") private var guestInvitation = ""

    private var guestCode: UUID? {
        UUID(uuidString: guestInvitation.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: session.connected ? "dot.radiowaves.left.and.right" : "circle.dotted")
                    .foregroundStyle(session.connected ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Power Bridge").font(.headline)
                    Text(session.status).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if session.active {
                    if session.windows {
                        Button("Скопировать код", action: copyInvitation)
                            .disabled(session.windowsPort == nil)
                    }
                    Button("Завершить сеанс") { session.stop() }
                }
                Button(action: menuChat.toggle) {
                    Image(systemName: "bubble.left.and.bubble.right").accessibilityLabel("Чат")
                }
                .help("Открыть чат в строке меню")
                WorkspacePicker(store: layouts, preferences: preferences)
                SettingsLink { Image(systemName: "gearshape").accessibilityLabel("Настройки") }
            }
            .padding()
            .background(.bar)
            Divider()
            if session.active {
                screen.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView { setup.frame(maxWidth: .infinity) }
            }
            if !session.notice.isEmpty {
                Divider()
                Text(session.notice)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
        }
        .frame(minWidth: 690, minHeight: 420)
        .onAppear {
            if UUID(uuidString: hostInvitation) == nil { hostInvitation = UUID().uuidString }
            menuChat.install(session: session, preferences: preferences) {
                openWindow(id: "main")
                NSApplication.shared.activate()
            }
        }
        .onChange(of: session.active) { if !session.active { preferences.clearSuggestion() } }
        .tint(preferences.tint)
    }

    private var setup: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 18) {
                macCard.frame(minWidth: 320, idealWidth: 365)
                windowsCard.frame(minWidth: 350, idealWidth: 365)
            }
            VStack(spacing: 16) {
                macCard
                windowsCard
            }
        }
        .frame(maxWidth: 810)
        .padding(24)
    }

    private var macCard: some View {
        connectionCard("Mac ↔ Mac", icon: "laptopcomputer.and.arrow.down") {
            VStack(alignment: .leading, spacing: 9) {
                Text("Пригласить второй Mac").font(.subheadline.bold())
                invitationRow
                Button("Создать сеанс") {
                    if let code = UUID(uuidString: hostInvitation) {
                        session.start(host: true, code: code)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                Text("Войти в сеанс").font(.subheadline.bold())
                TextField("Код с первого Mac", text: $guestInvitation)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(join)
                Button("Подключиться", action: join).disabled(guestCode == nil)
            }
        }
    }

    private var windowsCard: some View {
        connectionCard("Windows 11", icon: "display") {
            Text("Сначала выполните сопряжение в настройках Bluetooth.")
                .font(.subheadline).foregroundStyle(.secondary)
            DisclosureGroup("Подключиться по коду Windows") {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Вставьте код из Power Bridge на Windows", text: $session.windowsCode)
                        .textFieldStyle(.roundedBorder)
                    Button("Подключиться и показать Mac") { joinWindows(showMac: true) }
                    Button("Подключиться и смотреть Windows") { joinWindows(showMac: false) }
                }
                .disabled(WindowsInvitation(session.windowsCode) == nil)
                .padding(.top, 8)
            }
            Divider()
            DisclosureGroup("Создать код на Mac") {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Показывать экран Mac") { startWindows(showMac: true) }
                    Button("Смотреть экран Windows") { startWindows(showMac: false) }
                }
                .padding(.top, 8)
            }
        }
    }

    private func connectionCard<Content: View>(_ title: String, icon: String,
                                               @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: icon).font(.title2.weight(.semibold))
                .labelStyle(.titleAndIcon)
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary))
    }

    private var invitationRow: some View {
        HStack {
            Text(hostInvitation)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button(action: copyInvitation) {
                Image(systemName: session.copied ? "checkmark" : "doc.on.doc")
            }
            .help("Скопировать код")
            .accessibilityLabel("Скопировать код")
            Button {
                hostInvitation = UUID().uuidString
                session.copied = false
            } label: { Image(systemName: "arrow.clockwise") }
                .help("Новый код")
                .accessibilityLabel("Новый код")
        }
    }

    private func copyInvitation() {
        let code = session.windowsPort.map { "\(hostInvitation)/\($0)" } ?? hostInvitation
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        session.copied = true
    }

    private var screen: some View {
        Group {
            if session.host {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Демонстрация экрана").font(.title2.bold())
                    Text(session.sharing ? "Вы показываете выбранное окно или экран." : "Выберите окно или экран для показа.")
                        .foregroundStyle(.secondary)
                    Button(session.sharing ? "Остановить показ" : session.choosing ? "Отменить выбор" : "Выбрать окно или экран") {
                        session.toggleSharing()
                    }
                    .buttonStyle(.borderedProminent)
                    SpeechControls(session: session, preferences: preferences, speech: session.speech)
                }
                .padding()
            } else {
                ViewerWorkspace(session: session, preferences: preferences, layouts: layouts)
            }
        }
    }

    private func startWindows(showMac: Bool) {
        if let code = UUID(uuidString: hostInvitation) {
            session.start(host: showMac, code: code, windows: true)
        }
    }

    private func join() {
        if let code = guestCode { session.start(host: false, code: code) }
    }

    private func joinWindows(showMac: Bool) {
        guard let target = WindowsInvitation(session.windowsCode) else { return }
        session.start(host: showMac, code: target.code, windowsInvitation: target)
    }
}

struct ChatPanel: View {
    @ObservedObject var session: Session
    @ObservedObject var preferences: BridgePreferences
    var embedded = false
    let openMain: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !embedded {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Чат Power Bridge").font(.headline)
                        Text(session.status).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(action: openMain) { Image(systemName: "macwindow").accessibilityLabel("Открыть Power Bridge") }
                        .buttonStyle(.plain)
                }
                if session.active { Divider() }
            }
            if session.active {
                history.frame(height: embedded ? 126 : 265)
                composer
                if !session.host && (!preferences.suggestion.isEmpty || preferences.drafting || !preferences.draftStatus.isEmpty) {
                    suggestion
                }
            }
        }
        .padding(embedded ? 0 : 12)
        .frame(width: embedded ? nil : preferences.chatWidth)
        .tint(preferences.tint)
    }

    private var history: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if session.messages.isEmpty {
                        Text("Сообщений пока нет")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(session.messages) { message in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(message.text).textSelection(.enabled)
                            Text(message.outgoing ? (message.delivered ? "Доставлено" : "В очереди") : "Получено")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(message.outgoing ? Color.accentColor.opacity(0.12) : Color.gray.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 8))
                        .id(message.id)
                    }
                }
            }
            .onChange(of: session.messages.count, initial: true) {
                if let last = session.messages.last { scroll.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Сообщение", text: $session.draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                if !session.host {
                    Button { preferences.suggest(prompt: session.draft) } label: {
                        Image(systemName: "sparkles").accessibilityLabel("Подготовить черновик с ИИ")
                    }
                    .help("Отправить текст из поля ввода выбранному ИИ-провайдеру")
                    .disabled(preferences.drafting || session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Button("Отправить", action: send)
                    .buttonStyle(.borderedProminent)
                    .disabled(!ChatLog.isValid(session.draft))
            }
            if session.draft.utf8.count > 2_000 {
                Text("Сообщение превышает 2 000 байт").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var suggestion: some View {
        VStack(alignment: .leading, spacing: 6) {
            if preferences.drafting { ProgressView("Подготовка черновика…").controlSize(.small) }
            if !preferences.draftStatus.isEmpty { Text(preferences.draftStatus).font(.caption).foregroundStyle(.secondary) }
            if !preferences.suggestion.isEmpty {
                ScrollView { Text(preferences.suggestion).textSelection(.enabled) }.frame(height: 72)
                HStack {
                    Button("Вставить в поле") { session.draft = preferences.suggestion; preferences.suggestion = "" }
                    Button("Закрыть") { preferences.suggestion = "" }
                }
            }
        }
    }

    private func send() {
        if session.send(session.draft) { session.draft = "" }
    }
}

private struct SpeechControls: View {
    @ObservedObject var session: Session
    @ObservedObject var preferences: BridgePreferences
    @ObservedObject var speech: SpeechCapture
    @StateObject private var dialog = SpeechConfirmation()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if speech.active {
                Button { speech.stop() } label: { Label("Микрофон включён · остановить", systemImage: "mic.fill") }
                    .tint(.red)
            } else {
                Button { dialog.presented = true } label: { Label("Включить расшифровку", systemImage: "waveform") }
                    .disabled(!session.connected || !session.captionsReady || preferences.speechConfiguration == nil)
                    .help("Укажите API-ключ в настройках. На обоих компьютерах нужна актуальная версия Power Bridge.")
            }
            if !speech.problem.isEmpty { Text(speech.problem).font(.caption).foregroundStyle(.secondary) }
        }
        .confirmationDialog("Включить микрофон?", isPresented: $dialog.presented) {
            Button("Начать расшифровку") {
                if let configuration = preferences.speechConfiguration {
                    session.startSpeech(configuration, speakers: preferences.speakers)
                }
            }
        } message: {
            Text("Звук отправляется на \(preferences.endpoint). Собеседник увидит текст в окне демонстрации. Получите согласие участников записи.")
        }
    }
}

@MainActor private final class SpeechConfirmation: ObservableObject {
    @Published var presented = false
}
