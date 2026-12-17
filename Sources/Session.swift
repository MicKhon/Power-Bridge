import AppKit
import CoreGraphics
import Foundation

@MainActor
final class Session: ObservableObject {
    struct DisplayFrame {
        let id: UUID
        let image: NSImage
        let pixels: CGImage
    }

    enum TextCopyState: Equatable {
        case idle, recognizing, recognized, copied, noText, failed

        var message: String? {
            switch self {
            case .idle: nil
            case .recognizing: "Распознаём текст…"
            case .recognized: "Текст распознан"
            case .copied: "Текст скопирован"
            case .noText: "На кадре не найден читаемый текст"
            case .failed: "Не удалось распознать текст"
            }
        }
    }

    @Published private(set) var active = false
    @Published private(set) var host = false
    @Published private(set) var windows = false
    @Published private(set) var windowsPort: UInt8?
    @Published private(set) var connected = false
    @Published private(set) var sharing = false
    @Published private(set) var choosing = false
    @Published private(set) var status = "Создайте сеанс или введите код"
    @Published private(set) var notice = ""
    @Published private(set) var messages: [ChatEntry] = []
    @Published private(set) var displayFrame: DisplayFrame?
    @Published private(set) var textCopyState = TextCopyState.idle
    @Published private(set) var recognizedScreenText = ""
    @Published var draft = ""
    @Published var copied = false
    @Published var windowsCode = ""
    @Published private(set) var captionsReady = false
    @Published private(set) var captions: [String] = []
    @Published var showCaptions = true
    let speech = SpeechCapture()

    private struct OutboundImage {
        let id: UUID
        let encoded: EncodedImage
        var offset = 0
        var sentAt: TimeInterval = 0
        var firstSentAt: TimeInterval = 0
        var inFlight = 0
    }

    private struct InboundImage {
        let id: UUID
        let isUpdate: Bool
        let startedAt: TimeInterval
        var bytes = Data()
    }

    private struct EncodedImage: Sendable {
        let bytes: Data
        let reference: ScreenRaster?
    }

    private static let legacyImageLimit = 48 * 1024
    private static let chunkSize = 3 * 1024
    private var link: BluetoothLink?
    private var log: ChatLog?
    private var ticker: Timer?
    private var messageSent: (id: UUID, at: TimeInterval)?
    private let capture = CaptureSource()
    private var captureTask: Task<Void, Never>?
    private var receivingTask: Task<Void, Never>?
    private var textCopyTask: Task<Void, Never>?
    private var textRecognition: (frameID: UUID, copyToClipboard: Bool)?
    private var queuedTextFrame: DisplayFrame?
    private var cachedText: (frameID: UUID, text: String)?
    private var captureID: UUID?
    private var connectionID = UUID()
    private var lastFrame: UUID?
    private var imageBudget = 24 * 1024
    private var screenTransfer = ScreenTransfer()
    private var usesScreenUpdates = false
    private var sentReference: ScreenReference?
    private var receivedReference: ScreenReference?
    private var outboundImage: OutboundImage?
    private var inboundImage: InboundImage?

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var canCopyText: Bool { active && connected && !host && displayFrame != nil && textCopyTask == nil }

    func start(host: Bool, code: UUID, windows: Bool = false, windowsInvitation: WindowsInvitation? = nil) {
        guard !active else { return }
        let windows = windows || windowsInvitation != nil
        let invitation = Invitation(code: code)
        let root = URL.applicationSupportDirectory.appending(path: "MacBridge")
        let role = windows ? "windows" : (host ? "host" : "guest")
        do {
            log = try ChatLog(file: root.appending(path: "\(invitation.serviceID)-\(role).json"))
            messages = log?.entries ?? []
        } catch {
            status = "Не удалось открыть историю сообщений"
            notice = error.localizedDescription
            return
        }

        self.host = host
        self.windows = windows
        active = true
        status = "Запуск Bluetooth…"
        notice = ""
        let link = BluetoothLink(host: windows || host, invitation: invitation, windows: windows, windowsInvitation: windowsInvitation)
        link.onStatus = { [weak self] in self?.status = $0 }
        link.onReady = { [weak self] in self?.updateConnection($0) }
        link.onPacket = { [weak self] in self?.receive($0) }
        link.onWindowsPort = { [weak self] in self?.windowsPort = $0 }
        link.onCaptionsReady = { [weak self] ready in
            self?.captionsReady = ready
            if !ready { self?.speech.stop() }
        }
        self.link = link
        link.start()

        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    func stop() {
        speech.stop()
        captions.removeAll()
        stopSharing()
        ticker?.invalidate()
        ticker = nil
        link?.stop()
        link = nil
        log = nil
        active = false
        windows = false
        connected = false
        displayFrame = nil
        clearIncomingScreen()
        resetTextRecognition()
        recognizedScreenText = ""
        draft = ""
        notice = ""
        messageSent = nil
        status = "Сеанс завершён"
    }

    func startSpeech(_ configuration: CloudConfiguration, speakers: Bool) {
        guard host, connected, captionsReady else { return }
        speech.start(configuration, speakers: speakers) { [weak self] text in
            guard let self, self.host, self.connected, self.captionsReady else { return }
            self.link?.sendCaption(text)
        }
    }

    func readTextFromScreen(copyToClipboard: Bool = false) {
        guard active, connected, !host, let frame = displayFrame else { return }
        if let request = textRecognition {
            guard copyToClipboard else { return }
            if request.frameID == frame.id {
                textRecognition?.copyToClipboard = true
                queuedTextFrame = nil
            } else {
                queuedTextFrame = frame
            }
            return
        }
        recognizeText(in: frame, copyToClipboard: copyToClipboard)
    }

    private func recognizeText(in frame: DisplayFrame, copyToClipboard: Bool) {
        if let cachedText, cachedText.frameID == frame.id {
            showRecognizedText(cachedText.text, copyToClipboard: copyToClipboard)
            return
        }
        let (id, pixels) = (frame.id, frame.pixels)
        textRecognition = (id, copyToClipboard)
        textCopyState = .recognizing
        textCopyTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let recognized = await ScreenshotText.recognizeInBackground(image: pixels)
            guard let self, !Task.isCancelled else { return }
            let shouldCopy = self.textRecognition?.copyToClipboard == true
            self.textCopyTask = nil
            self.textRecognition = nil
            if let queued = self.queuedTextFrame {
                self.queuedTextFrame = nil
                self.recognizeText(in: queued, copyToClipboard: true)
                return
            }
            switch recognized {
            case .success(let text):
                self.cachedText = (id, text)
                self.showRecognizedText(text, copyToClipboard: shouldCopy)
            case .failure:
                self.textCopyState = .failed
            }
        }
    }

    private func showRecognizedText(_ text: String, copyToClipboard: Bool) {
        recognizedScreenText = text
        if copyToClipboard, !text.isEmpty {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            textCopyState = pasteboard.setString(text, forType: .string) ? .copied : .recognized
        } else {
            textCopyState = text.isEmpty ? .noText : .recognized
        }
    }

    private func resetTextRecognition() {
        textCopyTask?.cancel()
        textCopyTask = nil
        textRecognition = nil
        queuedTextFrame = nil
        cachedText = nil
        textCopyState = .idle
    }

    func send(_ text: String) -> Bool {
        guard active, ChatLog.isValid(text) else { return false }
        do {
            try log?.queue(text)
            refreshMessages()
            sendNextMessage()
            return true
        } catch {
            notice = "Не удалось сохранить сообщение. " + error.localizedDescription
            return false
        }
    }

    func toggleSharing() {
        guard active, host else { return }
        if sharing || choosing {
            stopSharing()
            return
        }
        notice = ""
        choosing = true
        capture.onStarted = { [weak self] in
            self?.choosing = false
            self?.sharing = true
            self?.captureID = UUID()
        }
        capture.onStopped = { [weak self] message in
            self?.stopSharing()
            if let message { self?.notice = message }
        }
        capture.present()
    }

    private func stopSharing() {
        guard sharing || choosing else { return }
        sharing = false
        choosing = false
        capture.stop()
        captureID = nil
        captureTask?.cancel()
        captureTask = nil
        lastFrame = nil
        sentReference = nil
        outboundImage = nil
        link?.discardQueuedMedia()
        link?.send(Packet(.screenStopped))
    }

    private func updateConnection(_ ready: Bool) {
        connected = ready
        resetTextRecognition()
        connectionID = UUID()
        outboundImage = nil
        clearIncomingScreen()
        messageSent = nil
        lastFrame = nil
        sentReference = nil
        usesScreenUpdates = false
        imageBudget = 24 * 1024
        screenTransfer = ScreenTransfer()
        if ready {
            displayFrame = nil
            if link?.windows == true { link?.send(Packet(.screenRole, Data([host ? 1 : 0]))) }
            if host && !sharing { link?.send(Packet(.screenStopped)) }
            sendNextMessage()
        }
    }

    private func tick() {
        guard connected else { return }
        sendNextMessage()
        if let pending = outboundImage, now - pending.sentAt > 8 ||
            (pending.encoded.reference != nil && now - pending.firstSentAt >= ScreenTransfer.displayDeadline) {
            // A new frame ID makes the receiver discard the incomplete previous image.
            if pending.encoded.reference != nil {
                screenTransfer.expired()
            } else {
                imageBudget = max(10 * 1024, imageBudget / 2)
            }
            restartOutgoingScreen(clearReference: pending.offset == pending.encoded.bytes.count)
        }
        guard sharing, captureTask == nil, outboundImage == nil, let captureID else { return }
        let connectionID = self.connectionID
        let budget = imageBudget
        let screenBudget = screenTransfer.budget
        let sendUpdate = link?.supportsScreenUpdates == true
        if sendUpdate != usesScreenUpdates {
            usesScreenUpdates = sendUpdate
            sentReference = nil
            lastFrame = nil
        }
        let reference = sentReference
        captureTask = Task {
            defer {
                if self.captureID == captureID { captureTask = nil }
            }
            guard let (frameID, encoded) = await capture.encode(after: lastFrame, using: { image -> EncodedImage? in
                if sendUpdate {
                    return Self.encodeScreen(image, previous: reference, budget: screenBudget)
                }
                guard let jpeg = Self.encodeLegacy(image, budget: budget) else { return nil }
                return EncodedImage(bytes: jpeg, reference: nil)
            }),
                  self.captureID == captureID, self.connectionID == connectionID, !Task.isCancelled else { return }
            lastFrame = frameID
            guard let encoded else { return }
            outboundImage = OutboundImage(id: UUID(), encoded: encoded, firstSentAt: now)
            sendImageChunks()
        }
    }

    private func refreshMessages() {
        messages = log?.entries ?? []
    }

    private func sendNextMessage() {
        guard connected, let entry = messages.first(where: { $0.outgoing && !$0.delivered }) else { return }
        if let messageSent, messageSent.id == entry.id, now - messageSent.at < 5 { return }
        messageSent = (entry.id, now)
        var payload = Data(entry.id.uuidString.utf8)
        payload.append(contentsOf: entry.text.utf8)
        link?.send(Packet(.message, payload))
    }

    private func receive(_ packet: Packet) {
        switch packet.kind {
        case .caption where !host:
            guard let text = CaptionWire.decode(packet.payload) else { return }
            captions.append(text)
            if captions.count > 40 { captions.removeFirst() }
        case .message, .delivered:
            applyChat(packet)
        case .image where !host:
            receiveImageChunk(packet.payload)
        case .imageAck where host:
            guard var pending = outboundImage, parseID(packet.payload) == pending.id, pending.inFlight > 0 else { return }
            if packet.payload.count == 37, packet.payload.last == 0, pending.encoded.reference != nil {
                restartOutgoingScreen()
                return
            }
            guard packet.payload.count == 36 else { return }
            pending.inFlight -= 1
            pending.sentAt = now
            if pending.offset == pending.encoded.bytes.count && pending.inFlight == 0 {
                if let reference = pending.encoded.reference {
                    sentReference = ScreenReference(id: pending.id, raster: reference)
                    screenTransfer.completed(bytes: pending.encoded.bytes.count, elapsed: now - pending.firstSentAt)
                } else {
                    let measuredBudget = Int(Double(pending.encoded.bytes.count) * 0.45 / max(0.1, now - pending.firstSentAt))
                    let adjusted = (imageBudget * 2 + measuredBudget) / 3
                    imageBudget = min(Self.legacyImageLimit, max(10 * 1024, adjusted))
                }
                outboundImage = nil
            } else {
                outboundImage = pending
                sendImageChunks()
            }
        case .screenStopped where !host:
            clearIncomingScreen()
            displayFrame = nil
            resetTextRecognition()
        default: break
        }
    }

    private func applyChat(_ packet: Packet) {
        guard let id = parseID(packet.payload) else { return }
        do {
            if packet.kind == .message {
                guard let text = String(data: packet.payload.dropFirst(36), encoding: .utf8) else { return }
                try log?.receive(id: id, text: text)
                refreshMessages()
                link?.send(Packet(.delivered, Data(id.uuidString.utf8)))
            } else {
                guard packet.payload.count == 36 else { return }
                try log?.acknowledge(id)
                refreshMessages()
                sendNextMessage()
            }
        } catch {
            notice = "Ошибка при сохранении истории. " + error.localizedDescription
        }
    }

    private func parseID(_ bytes: Data) -> UUID? {
        guard bytes.count >= 36, let value = String(data: bytes.prefix(36), encoding: .utf8) else { return nil }
        return UUID(uuidString: value)
    }

    private func sendImageChunks() {
        while var pending = outboundImage, pending.offset < pending.encoded.bytes.count,
              pending.inFlight < ScreenTransfer.mediaWindow {
            let bytes = pending.encoded.bytes
            let end = min(pending.offset + Self.chunkSize, bytes.count)
            var payload = Data(pending.id.uuidString.utf8)
            let kind: UInt8 = pending.encoded.reference == nil ? 0 : 2
            payload.append(kind + (end == bytes.count ? 1 : 0))
            payload.append(bytes[pending.offset..<end])
            pending.offset = end
            pending.inFlight += 1
            pending.sentAt = now
            outboundImage = pending
            link?.sendMedia(Packet(.image, payload))
        }
    }

    private func receiveImageChunk(_ payload: Data) {
        guard payload.count > 37, let id = parseID(payload) else { return }
        let flags = payload[payload.startIndex + 36]
        guard flags <= 3 else { return }
        let isUpdate = flags >= 2
        if inboundImage?.id != id {
            receivingTask?.cancel()
            receivingTask = nil
            inboundImage = InboundImage(id: id, isUpdate: isUpdate, startedAt: now)
        }
        let limit = isUpdate ? ScreenUpdate.maximumBytes : Self.legacyImageLimit
        guard var pending = inboundImage, pending.isUpdate == isUpdate,
              pending.bytes.count + payload.count - 37 <= limit else {
            inboundImage = nil
            acknowledgeImage(id, valid: false)
            return
        }
        pending.bytes.append(payload.dropFirst(37))
        if isUpdate, now - pending.startedAt >= ScreenTransfer.displayDeadline {
            inboundImage = nil
            acknowledgeImage(id, valid: false)
        } else if flags & 1 == 1 {
            inboundImage = nil
            decodeFrame(pending)
        } else {
            inboundImage = pending
            acknowledgeImage(id, valid: true)
        }
    }

    private func decodeFrame(_ pending: InboundImage) {
        let reference = receivedReference
        receivingTask = Task { [weak self] in
            let (pixels, raster) = await Task.detached(priority: .userInitiated) {
                if pending.isUpdate {
                    let raster = ScreenUpdate.decode(pending.bytes, previous: reference)
                    return (raster?.image(), raster)
                }
                return (ScreenUpdate.decodeImage(pending.bytes), nil)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.receivingTask = nil
            if let pixels {
                self.receivedReference = raster.map { ScreenReference(id: pending.id, raster: $0) }
                self.displayFrame = DisplayFrame(id: pending.id, image: NSImage(cgImage: pixels, size: .zero), pixels: pixels)
            }
            self.acknowledgeImage(pending.id, valid: pixels != nil || !pending.isUpdate)
        }
    }

    private func acknowledgeImage(_ id: UUID, valid: Bool) {
        var payload = Data(id.uuidString.utf8)
        if !valid { payload.append(0) }
        link?.send(Packet(.imageAck, payload))
    }

    private func clearIncomingScreen() {
        inboundImage = nil
        receivedReference = nil
        receivingTask?.cancel()
        receivingTask = nil
    }

    private func restartOutgoingScreen(clearReference: Bool = true) {
        link?.discardQueuedMedia()
        outboundImage = nil
        if clearReference { sentReference = nil }
        lastFrame = nil
    }

    nonisolated private static func encodeScreen(
        _ image: CGImage, previous: ScreenReference?, budget: Int
    ) -> EncodedImage? {
        let nativeSize = min(max(image.width, image.height), ScreenRaster.maximumDimension)
        let sizes = [nativeSize] + [1_280, 960].filter { $0 < nativeSize }
        for longestSide in sizes {
            guard let resized = ScreenUpdate.rescale(image, longestSide: longestSide),
                  let raster = ScreenRaster(image: resized) else { continue }
            if let bytes = ScreenUpdate.encode(raster, previous: previous, budget: budget) {
                return EncodedImage(bytes: bytes, reference: raster)
            }
            if let previous, raster.difference(from: previous.raster) == nil { return nil }
        }
        return nil
    }

    nonisolated private static func encodeLegacy(_ image: CGImage, budget: Int) -> Data? {
        let bitmap = NSBitmapImageRep(cgImage: image)
        for quality in [0.55, 0.38, 0.22, 0.12] {
            if let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]),
               jpeg.count <= budget {
                return jpeg
            }
        }
        for divisor in [2, 4] {
            let width = max(1, image.width / divisor)
            let height = max(1, image.height / divisor)
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { continue }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let smallerImage = context.makeImage() else { continue }
            let smaller = NSBitmapImageRep(cgImage: smallerImage)
            for quality in [0.25, 0.15, 0.08] {
                if let jpeg = smaller.representation(using: .jpeg, properties: [.compressionFactor: quality]),
                   jpeg.count <= budget { return jpeg }
            }
        }
        return nil
    }
}
