import AppKit
import Carbon
import SwiftUI

@MainActor
final class BridgePreferences: ObservableObject {
    @AppStorage("chatWidth") var chatWidth = 390.0 { didSet { objectWillChange.send() } }
    @AppStorage("chatOpacity") var chatOpacity = 1.0 { didSet { objectWillChange.send(); opacityChanged?() } }
    @AppStorage("chatAccent") var chatAccent = "Системный" { didSet { objectWillChange.send() } }
    @AppStorage("chatHotkeyEnabled") var hotkeyEnabled = true { didSet { objectWillChange.send(); shortcutChanged?() } }
    @AppStorage("chatHotkey") var hotkey = Int(kVK_F9) { didSet { objectWillChange.send(); shortcutChanged?() } }
    @AppStorage("cloudEndpoint") var endpoint = "https://api.openai.com/v1"
    @AppStorage("chatModel") var model = "gpt-4.1-mini"
    @AppStorage("chatPattern") var pattern = "Объясняй ход решения, задавай уточняющие вопросы и предлагай подсказки."
    @AppStorage("speechModel") var speechModel = ""
    @AppStorage("speechSpeakers") var speakers = false
    @Published var key = ""
    @Published var suggestion = ""
    @Published var draftStatus = ""
    @Published var drafting = false
    @Published var hotkeyError = ""
    private var draftTask: Task<Void, Never>?
    private var draftID = UUID()
    var opacityChanged: (() -> Void)?
    var shortcutChanged: (() -> Void)?

    var tint: Color {
        switch chatAccent {
        case "Синий": .blue
        case "Бирюзовый": .teal
        case "Фиолетовый": .purple
        default: .accentColor
        }
    }

    var speechConfiguration: CloudConfiguration? {
        let selected = speechModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return CloudConfiguration(endpoint: endpoint, key: key, model: selected.isEmpty
                                  ? (speakers ? "gpt-4o-transcribe-diarize" : "gpt-4o-transcribe") : selected)
    }

    var visionConfiguration: CloudConfiguration? {
        CloudConfiguration(endpoint: endpoint, key: key, model: model)
    }

    func suggest(prompt: String) {
        guard !drafting else { return }
        guard let configuration = visionConfiguration else {
            draftStatus = "Укажите HTTPS-адрес, модель и ключ в настройках Power Bridge."
            return
        }
        suggestion = ""
        draftStatus = ""
        drafting = true
        let pattern = self.pattern
        let id = UUID()
        draftID = id
        draftTask = Task {
            defer { if draftID == id { drafting = false; draftTask = nil } }
            do {
                let text = try await CloudTools.draft(configuration, pattern: pattern, prompt: prompt)
                if !Task.isCancelled { suggestion = text }
            } catch {
                if !Task.isCancelled { draftStatus = error.localizedDescription }
            }
        }
    }

    func clearSuggestion() {
        draftID = UUID()
        draftTask?.cancel()
        draftTask = nil
        drafting = false
        suggestion = ""
        draftStatus = ""
    }
}

@MainActor
final class MenuChat: ObservableObject {
    private let popover = NSPopover()
    private var item: NSStatusItem?
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var preferences: BridgePreferences?

    func install(session: Session, preferences: BridgePreferences, showMain: @escaping () -> Void) {
        guard item == nil else { return }
        self.preferences = preferences
        preferences.shortcutChanged = { [weak self] in self?.updateShortcut() }
        preferences.opacityChanged = { [weak self] in self?.updateOpacity() }
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: ChatPanel(session: session, preferences: preferences) { [weak self] in
            self?.popover.close()
            showMain()
        })
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: "Power Bridge · чат")
        item.button?.toolTip = "Power Bridge · чат"
        item.button?.target = self
        item.button?.action = #selector(toggle)
        self.item = item

        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, OSType(kEventParamDirectObject), OSType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x4D425247, id.id == 1 else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async {
                Unmanaged<MenuChat>.fromOpaque(context).takeUnretainedValue().toggle()
            }
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if installed != noErr { preferences.hotkeyError = "Не удалось зарегистрировать горячую клавишу." }
        updateShortcut()
    }

    func updateShortcut() {
        if let hotkey { UnregisterEventHotKey(hotkey); self.hotkey = nil }
        guard let preferences, preferences.hotkeyEnabled else { return }
        guard handler != nil else { return }
        let status = RegisterEventHotKey(UInt32(clamping: preferences.hotkey), UInt32(optionKey | shiftKey),
                                         EventHotKeyID(signature: 0x4D425247, id: 1),
                                         GetApplicationEventTarget(), 0, &hotkey)
        preferences.hotkeyError = status == noErr ? "" : "Эта комбинация недоступна. Выберите другую."
    }

    func updateOpacity() {
        popover.contentViewController?.view.window?.alphaValue = preferences?.chatOpacity ?? 1
    }

    @objc func toggle() {
        if popover.isShown { popover.performClose(nil); return }
        guard let button = item?.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        updateOpacity()
    }
}

struct BridgeSettings: View {
    @ObservedObject var preferences: BridgePreferences

    var body: some View {
        TabView {
            Form {
                Toggle("Горячая клавиша чата", isOn: $preferences.hotkeyEnabled)
                Picker("Комбинация", selection: $preferences.hotkey) {
                    Text("⌥ ⇧ F7").tag(Int(kVK_F7))
                    Text("⌥ ⇧ F8").tag(Int(kVK_F8))
                    Text("⌥ ⇧ F9").tag(Int(kVK_F9))
                    Text("⌥ ⇧ F10").tag(Int(kVK_F10))
                    Text("⌥ ⇧ F11").tag(Int(kVK_F11))
                    Text("⌥ ⇧ F12").tag(Int(kVK_F12))
                }
                .disabled(!preferences.hotkeyEnabled)
                if !preferences.hotkeyError.isEmpty { Text(preferences.hotkeyError).foregroundStyle(.secondary) }
                Slider(value: $preferences.chatWidth, in: 340...540, step: 10) { Text("Ширина чата") }
                Slider(value: $preferences.chatOpacity, in: 0.72...1, step: 0.01) { Text("Непрозрачность чата") }
                Picker("Акцент", selection: $preferences.chatAccent) {
                    ForEach(["Системный", "Синий", "Бирюзовый", "Фиолетовый"], id: \.self) { Text($0) }
                }
            }
            .padding()
            .tabItem { Label("Чат", systemImage: "bubble.left") }

            Form {
                TextField("API-адрес (HTTPS)", text: $preferences.endpoint)
                SecureField("Ключ API", text: $preferences.key)
                TextField("Модель для текста и кадров", text: $preferences.model)
                TextField("Шаблон ответа", text: $preferences.pattern, axis: .vertical).lineLimit(2...4)
                TextField("Модель речи (автовыбор)", text: $preferences.speechModel)
                Toggle("Пометки говорящих", isOn: $preferences.speakers)
                Text("Ключ хранится до закрытия приложения. Черновик или звук отправляется на указанный адрес только при запуске соответствующей функции.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding()
            .tabItem { Label("ИИ и речь", systemImage: "waveform") }
        }
        .frame(width: 540, height: 320)
    }
}
