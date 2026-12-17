import CoreGraphics
import CoreText
import Foundation

func require(_ condition: Bool, _ message: String) {
    guard condition else { fatalError(message) }
}

func rejects(_ operation: () throws -> Void, _ message: String) {
    do { try operation() } catch { return }
    fatalError(message)
}

func screenshot(lines: [String], width: Int = 960, height: Int = 280, fontSize: CGFloat = 48) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
    let attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font
    ]
    for (index, text) in lines.enumerated() {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.textPosition = CGPoint(x: 35, y: height - 95 - index * 80)
        CTLineDraw(line, context)
    }
    return context.makeImage()!
}

func testScreenUpdates() throws {
    let first = ScreenRaster(image: screenshot(lines: ["MAC BRIDGE 123", "Привет, мир!"], width: 1_920, height: 1_080))!
    let second = ScreenRaster(image: screenshot(lines: ["MAC BRIDGE 123", "Привет, экран!"], width: 1_920, height: 1_080))!
    let full = ScreenUpdate.encode(first, previous: nil)!
    let rendered = ScreenUpdate.decode(full, previous: nil)!
    require(rendered.width == 1_920 && rendered.height == 1_080, "Full screen lost its dimensions")
    require(rendered.difference(from: first) == nil, "Text fixture should use lossless compression")
    let id = UUID()
    require(ScreenUpdate.encode(first, previous: ScreenReference(id: id, raster: first)) == nil,
            "Unchanged screen was sent again")
    let delta = ScreenUpdate.encode(second, previous: ScreenReference(id: id, raster: first))!
    require(delta.first == 1 && delta.count < full.count, "Small change was not sent as a smaller patch")
    require(ScreenUpdate.decode(delta, previous: nil) == nil, "Patch was accepted with no base")
    require(ScreenUpdate.decode(delta, previous: ScreenReference(id: UUID(), raster: rendered)) == nil,
            "Patch was accepted with the wrong base")
    let refreshed = ScreenUpdate.decode(delta, previous: ScreenReference(id: id, raster: rendered))!
    require(refreshed.difference(from: second) == nil, "Applied patch corrupted the screen")
    let recognized = try ScreenshotText.recognize(image: refreshed.image()!)
    require(recognized.contains("MAC BRIDGE 123") && recognized.contains("экран"), "Reassembled frame was not readable")
    let recovered = ScreenUpdate.encode(second, previous: nil)!
    require(ScreenUpdate.decode(recovered, previous: nil)?.difference(from: second) == nil, "Full refresh did not recover")
    require(ScreenUpdate.decode(Data(full.prefix(12)), previous: nil) == nil, "Truncated update accepted")
    require(ScreenUpdate.decodeImage(Data([0, 1, 2])) == nil, "Malformed frame decoded")
    let reduced = ScreenUpdate.encode(second, previous: nil, budget: 42 * 1024)
    require(reduced != nil && reduced!.count <= 42 * 1024, "Limited link exceeded the frame budget")
    print("Screen fixture: full \(full.count) bytes, patch \(delta.count) bytes")
}

func testConnectionRecovery() {
    var retry = BluetoothRecovery()
    let delays = (0..<8).map { _ in retry.nextDelay() }
    require(delays == [0.5, 1, 2, 4, 8, 8, 8, 8], "Unexpected Bluetooth retry schedule")
    retry.connected()
    require(retry.nextDelay() == 0.5, "A successful connection must reset the retry delay")

    var transfer = ScreenTransfer()
    let initialBudget = transfer.budget
    transfer.completed(bytes: 3 * 1024, elapsed: 0.2)
    require(transfer.budget == initialBudget, "A tiny patch distorted the link budget")
    transfer.completed(bytes: 90 * 1024, elapsed: 6)
    require(transfer.budget < initialBudget, "A slow frame did not reduce the budget")
    for _ in 0..<12 { transfer.expired() }
    require(transfer.budget == 42 * 1024, "Expired frames have an invalid budget floor")
    transfer.completed(bytes: 42 * 1024, elapsed: 0.25)
    require(transfer.budget > 42 * 1024, "The budget did not recover on a faster link")

    var handshake = BluetoothHeartbeat(now: 10)
    require(handshake.check(at: 17, authenticated: false) == .idle, "Handshake timed out early")
    require(handshake.check(at: 18, authenticated: false) == .reconnect, "Handshake timeout did not trigger")

    var established = BluetoothHeartbeat(now: 20)
    require(established.check(at: 23, authenticated: true) == .ping, "No heartbeat sent")
    established.received(at: 24)
    require(established.check(at: 35, authenticated: true) == .ping, "Receive did not extend liveness")
    require(established.check(at: 36, authenticated: true) == .reconnect, "Silent link was not reconnected")
}

func run() throws {
    testConnectionRecovery()
    let windowsCode = "051FD9C3-61B7-4C93-AF77-12F815B51533"
    let windows = WindowsInvitation(" \(windowsCode)/001a2b3c4d5e/30\n")
    require(windows?.code.uuidString == windowsCode && windows?.address == "00:1A:2B:3C:4D:5E" && windows?.port == 30,
            "Windows invitation did not preserve its Bluetooth endpoint")
    for invalid in [windowsCode, "\(windowsCode)/20", "\(windowsCode)/000000000000/20",
                    "\(windowsCode)/001A2B3C4D5X/20", "\(windowsCode)/001A2B3C4D5E/0", "\(windowsCode)/001A2B3C4D5E/31"] {
        require(WindowsInvitation(invalid) == nil, "Invalid Windows invitation accepted")
    }
    let original = Packet(.message, Data("Проверка 👋".utf8))
    let bytes = original.encoded() + Packet(.ping).encoded()
    for offset in 0...bytes.count {
        var decoder = PacketDecoder()
        let first = try decoder.consume(Data(bytes.prefix(offset)))
        let second = try decoder.consume(Data(bytes.dropFirst(offset)))
        let received = first + second
        require(received.count == 2, "Cannot read split and concatenated packets")
        require(received[0].payload == original.payload && received[1].kind == .ping, "Decoded packet differs")
    }
    rejects({ var decoder = PacketDecoder(); _ = try decoder.consume(Data([3, 16, 1])) },
            "Oversize packet accepted")

    let invitation = Invitation(code: UUID())
    let hostNonce = Data(repeating: 3, count: 32)
    let guestNonce = Data(repeating: 1, count: 32)
    let proof = invitation.proof(host: true, hostNonce: hostNonce, guestNonce: guestNonce)
    require(invitation.verifyProof(proof, host: true, hostNonce: hostNonce, guestNonce: guestNonce),
            "Valid proof rejected")
    require(!invitation.verifyProof(proof, host: false, hostNonce: hostNonce, guestNonce: guestNonce),
            "Reflection accepted")
    require(!Invitation(code: UUID()).verifyProof(proof, host: true, hostNonce: hostNonce, guestNonce: guestNonce),
            "Invalid invitation accepted")
    let key = invitation.channelKey(host: true, hostNonce: hostNonce, guestNonce: guestNonce)
    var sender = PacketCipher(key: key)
    var receiver = PacketCipher(key: key)
    let first = try sender.seal(original)
    let second = try sender.seal(Packet(.ping))
    rejects({ _ = try receiver.open(second) }, "Out-of-order packet accepted")
    var damaged = first.payload
    damaged[damaged.count - 1] ^= 1
    rejects({ _ = try receiver.open(Packet(.sealed, damaged)) }, "Damaged ciphertext accepted")
    let decoded = try receiver.open(first)
    require(decoded.kind == original.kind && decoded.payload == original.payload, "Encrypted round trip failed")
    rejects({ _ = try receiver.open(first) }, "Replay accepted")
    let next = try receiver.open(second)
    require(next.kind == .ping, "Receiver could not process next packet")

    let chatPacket = Packet(.message, Data(String(repeating: "аб", count: 480).utf8))
    let mediaPacket = Packet(.image, Data(repeating: 245, count: 800))
    for mtu in [20, 1_024, 2_048] {
        var streamSender = PacketCipher(key: key)
        let wire = try streamSender.seal(chatPacket).encoded() + streamSender.seal(mediaPacket).encoded()
        var streamReceiver = PacketCipher(key: key)
        var decoder = PacketDecoder()
        var received: [Packet] = []
        for offset in stride(from: 0, to: wire.count, by: mtu) {
            let fragment = Data(wire[offset..<min(offset + mtu, wire.count)])
            for packet in try decoder.consume(fragment) {
                received.append(try streamReceiver.open(packet))
            }
        }
        require(received.map(\.payload) == [chatPacket.payload, mediaPacket.payload],
                "Fragmented L2CAP data did not reassemble")
    }

    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let senderFile = root.appending(path: "sender.json")
    let receiverFile = root.appending(path: "receiver.json")
    var persistedSender = try ChatLog(file: senderFile)
    var persistedReceiver = try ChatLog(file: receiverFile)
    try persistedSender.queue("Сообщение во время обрыва")
    persistedSender = try ChatLog(file: senderFile)
    let queued = persistedSender.entries[0]
    require(!queued.delivered && queued.outgoing, "Outgoing message did not survive a restart")
    try persistedReceiver.receive(id: queued.id, text: queued.text)
    persistedReceiver = try ChatLog(file: receiverFile)
    try persistedReceiver.receive(id: queued.id, text: queued.text)
    require(persistedReceiver.entries.count == 1, "Retry created a duplicate")
    try persistedSender.acknowledge(queued.id)
    persistedSender = try ChatLog(file: senderFile)
    require(persistedSender.entries[0].delivered, "Delivery acknowledgement did not survive a restart")
    require(!ChatLog.isValid(String(repeating: "🙂", count: 501)), "Text limit does not count UTF-8 bytes")

    let rendered = screenshot(lines: ["MAC BRIDGE 123", "Привет, мир!"], width: 1_920, height: 1_080, fontSize: 20)
    let ocrStarted = ProcessInfo.processInfo.systemUptime
    let text = try ScreenshotText.recognize(image: rendered)
    let ocrElapsed = ProcessInfo.processInfo.systemUptime - ocrStarted
    print(String(format: "OCR fixture (1920 × 1080, mixed languages): %.2f seconds", ocrElapsed))
    require(text.contains("MAC BRIDGE 123"), "OCR missed English text")
    require(text.contains("Привет") && text.contains("мир"), "OCR missed Russian text")
    let empty = try ScreenshotText.recognize(image: screenshot(lines: []))
    require(empty.isEmpty, "OCR returned text for a blank frame")
    try testScreenUpdates()
}

try run()
try await testCloudRequests()
try testWorkspaces()
print("OK: Bluetooth recovery, protected chat, screen and OCR, cloud requests and saved workspace layouts")
