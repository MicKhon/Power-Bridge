import AppKit
import Carbon
import Combine
import SwiftUI

@MainActor
final class BridgePreferences: ObservableObject {
    @AppStorage("chatWidth") var chatWidth = 390.0 { didSet { objectWillChange.send() } }
    @AppStorage("chatOpacity") var chatOpacity = 1.0 { didSet { objectWillChange.send(); opacityChanged?() } }
    @AppStorage("chatAccent") var chatAccent = "Системный" { didSet { objectWillChange.send() } }
    @AppStorage("chatHotkeyEnabled") var hotkeyEnabled = true { didSet { objectWillChange.send(); shortcutChanged?() } }
    @AppStorage("chatHotkey") var hotkey = Int(kVK_F9) { didSet { objectWillChange.send(); shortcutChanged?() } }
    @AppStorage("chatSymbolShortcutsEnabled") var symbolShortcutsEnabled = true { didSet { objectWillChange.send(); shortcutChanged?() } }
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

private final class MenuChatWindow: NSPanel {
    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

@MainActor
final class MenuChat: NSObject, ObservableObject, NSWindowDelegate {
    private enum Shortcut: UInt32 {
        case functionKey = 1, equals, keypadEquals, minus, keypadMinus
    }

    private struct Key {
        let code: UInt32
        let modifiers: UInt32

        init(_ code: Int, _ modifiers: Int = 0) {
            self.code = UInt32(clamping: code)
            self.modifiers = UInt32(modifiers)
        }
    }

    private var panel: NSPanel?
    private var item: NSStatusItem?
    private var statusItemObservation: AnyCancellable?
    private var hotkeys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private var preferences: BridgePreferences?
    private weak var session: Session?

    func install(session: Session, preferences: BridgePreferences, showMain: @escaping () -> Void) {
        guard item == nil else { return }
        self.preferences = preferences
        self.session = session
        preferences.shortcutChanged = { [weak self] in self?.updateShortcuts() }
        preferences.opacityChanged = { [weak self] in self?.updateOpacity() }
        let content = ChatPanel(session: session, preferences: preferences) { [weak self] in
            self?.panel?.orderOut(nil)
            showMain()
        }
        .fixedSize()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .onGeometryChange(for: CGSize.self, of: \.size) { [weak self] size in
            DispatchQueue.main.async { [weak self] in self?.resizePanel(to: size) }
        }
        let panel = MenuChatWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: true)
        panel.title = "Чат Power Bridge"
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.delegate = self
        panel.contentViewController = NSHostingController(rootView: content)
        self.panel = panel
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        self.item = item
        statusItemObservation = session.$active.combineLatest(session.$messages)
            .map { active, messages -> String? in
                guard active, let text = messages.last?.text, !text.isEmpty,
                      text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                return text
            }
            .removeDuplicates()
            .sink { [weak self] number in self?.updateStatusItem(number: number) }

        var events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, OSType(kEventParamDirectObject), OSType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x4D425247, let shortcut = Shortcut(rawValue: id.id) else {
                return OSStatus(eventNotHandledErr)
            }
            // Symbol shortcuts fire on key-up so a held key only triggers one action.
            let trigger = shortcut == .functionKey ? kEventHotKeyPressed : kEventHotKeyReleased
            guard GetEventKind(event) == UInt32(trigger) else { return noErr }
            let menuChat = Unmanaged<MenuChat>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { [weak menuChat] in menuChat?.perform(shortcut) }
            return noErr
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if installed != noErr {
            preferences.hotkeyError = "Не удалось подключить горячие клавиши."
            return
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(keyboardLayoutChanged(_:)),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil
        )
        updateShortcuts()
    }

    private func updateStatusItem(number: String?) {
        guard let item, let button = item.button else { return }
        if let number {
            button.image = nil
            button.title = number
            button.toolTip = nil
            button.setAccessibilityLabel("Открыть чат Power Bridge, последнее сообщение: \(number)")
            item.length = NSStatusItem.variableLength
        } else {
            button.title = ""
            button.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: nil)
            button.toolTip = "Power Bridge · чат"
            button.setAccessibilityLabel("Открыть чат Power Bridge")
            item.length = NSStatusItem.squareLength
        }
    }

    @objc private func keyboardLayoutChanged(_ notification: Notification) {
        if preferences?.symbolShortcutsEnabled == true { updateShortcuts() }
    }

    private func updateShortcuts() {
        for hotkey in hotkeys { UnregisterEventHotKey(hotkey) }
        hotkeys.removeAll()
        guard let preferences, handler != nil else { return }

        var bindings: [(Shortcut, Key)] = []
        if preferences.hotkeyEnabled {
            bindings.append((.functionKey, Key(preferences.hotkey, optionKey | shiftKey)))
        }
        if preferences.symbolShortcutsEnabled {
            bindings.append((.keypadEquals, Key(kVK_ANSI_KeypadEquals)))
            bindings.append((.keypadMinus, Key(kVK_ANSI_KeypadMinus)))
            bindings.append(contentsOf: symbolKeys())
        }

        var failed = false
        for (shortcut, key) in bindings {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(key.code, key.modifiers,
                                             EventHotKeyID(signature: 0x4D425247, id: shortcut.rawValue),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref { hotkeys.append(ref) }
            else { failed = true }
        }
        preferences.hotkeyError = failed ? "Некоторые горячие клавиши недоступны." : ""
    }

    private func symbolKeys() -> [(Shortcut, Key)] {
        guard let source = (TISCopyCurrentKeyboardLayoutInputSource() ??
                            TISCopyCurrentASCIICapableKeyboardLayoutInputSource())?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [] }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return [] }
        defer { withExtendedLifetime(source) {} }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())

        // Use the active input layout, including layouts where = requires Shift.
        var matches: [Shortcut: Key] = [:]
        for modifiers in [0, shiftKey] {
            for code in 0..<128 where code != kVK_ANSI_KeypadEquals && code != kVK_ANSI_KeypadMinus {
                var state: UInt32 = 0
                var count = 0
                var character: UniChar = 0
                guard UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), UInt32(modifiers >> 8),
                                     keyboardType, UInt32(kUCKeyTranslateNoDeadKeysMask), &state,
                                     1, &count, &character) == noErr, count == 1 else { continue }
                if character == 0x3D, matches[.equals] == nil { matches[.equals] = Key(code, modifiers) }
                if character == 0x2D, matches[.minus] == nil { matches[.minus] = Key(code, modifiers) }
                if matches.count == 2 { return matches.map { ($0.key, $0.value) } }
            }
        }
        return matches.map { ($0.key, $0.value) }
    }

    private func perform(_ shortcut: Shortcut) {
        switch shortcut {
        case .functionKey:
            toggle()
        case .equals, .keypadEquals:
            if let session, session.active, !session.host {
                session.readTextFromScreen(copyToClipboard: true)
            } else if !insertInActiveEditor("=") {
                toggle()
            }
        case .minus, .keypadMinus:
            guard !insertInActiveEditor("-"),
                  let session, session.active, let text = session.messages.last?.text else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    private func insertInActiveEditor(_ text: String) -> Bool {
        guard NSApp.isActive, panel?.isVisible != true,
              let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable else { return false }
        editor.insertText(text, replacementRange: editor.selectedRange())
        return true
    }

    func updateOpacity() {
        panel?.alphaValue = preferences?.chatOpacity ?? 1
    }

    @objc func toggle() {
        guard let panel, let content = panel.contentView else { return }
        if panel.isVisible { panel.orderOut(nil); return }

        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let top = min(bounds.maxY, screen.frame.maxY - screen.safeAreaInsets.top - 8)
        let size = content.fittingSize
        guard size.width > 0, size.height > 0 else { return }

        var right = bounds.maxX
        var upperEdge = top
        if let button = item?.button, let window = button.window,
           window.isOnActiveSpace, window.occlusionState.contains(.visible) {
            let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
            if screen.frame.intersects(anchor) {
                right = anchor.midX + size.width / 2
                upperEdge = min(top, anchor.minY - 4)
            }
        }
        let origin = CGPoint(x: max(bounds.minX, min(bounds.maxX, right) - size.width),
                             y: max(bounds.minY, upperEdge - size.height))
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        updateOpacity()
        panel.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        panel?.orderOut(nil)
    }

    private func resizePanel(to size: CGSize) {
        guard let panel, panel.isVisible, let screen = panel.screen, size != panel.frame.size else { return }
        let frame = panel.frame
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let origin = CGPoint(x: max(bounds.minX, frame.maxX - size.width),
                             y: max(bounds.minY, frame.maxY - size.height))
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
    }
}

struct BridgeSettings: View {
    @ObservedObject var preferences: BridgePreferences

    var body: some View {
        TabView {
            Form {
                Toggle("Горячие клавиши = и −", isOn: $preferences.symbolShortcutsEnabled)
                Text("У зрителя = распознаёт и копирует текст с экрана, у ведущего открывает и скрывает чат. − копирует последнее сообщение. Клавиши работают и в фоне.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Горячая клавиша с ⌥⇧", isOn: $preferences.hotkeyEnabled)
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
