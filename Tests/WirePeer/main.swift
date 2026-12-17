import Foundation

let input = FileHandle.standardInput
let output = FileHandle.standardOutput

func readExactly(_ count: Int) throws -> Data {
    var bytes = Data()
    while bytes.count < count {
        guard let chunk = try input.read(upToCount: count - bytes.count), !chunk.isEmpty else {
            throw CocoaError(.fileReadUnknown)
        }
        bytes.append(chunk)
    }
    return bytes
}

func readPacket() throws -> Packet {
    let header = try readExactly(3)
    let length = Int(header[1]) * 256 + Int(header[2])
    guard let kind = PacketKind(rawValue: header[0]), length <= Packet.maximumPayload else {
        throw ProtocolError.invalidHeader
    }
    return Packet(kind, try readExactly(length))
}

func send(_ packet: Packet) throws {
    let bytes = packet.encoded()
    // Write the packet header separately from the payload.
    try output.write(contentsOf: bytes.prefix(2))
    try output.write(contentsOf: bytes.dropFirst(2))
}

let rawCode = CommandLine.arguments[1]
let sessionID: UUID
if rawCode.contains("/") {
    guard let target = WindowsInvitation(rawCode), target.address == "00:1A:2B:3C:4D:5E", target.port == 17 else {
        throw ProtocolError.invalidHeader
    }
    sessionID = target.code
} else {
    sessionID = UUID(uuidString: rawCode)!
}
let code = Invitation(code: sessionID)
let scenario = CommandLine.arguments[2]
let role: UInt8 = ["receive", "chat-retry", "captions-receive"].contains(scenario) ? 1 : 0
let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
try send(Packet(.hello, nonce))
let greeting = try readPacket()
let proof = try readPacket()
guard greeting.kind == .hello, greeting.payload.count == 32, proof.kind == .proof,
      code.verifyProof(proof.payload, host: false, hostNonce: nonce, guestNonce: greeting.payload) else {
    throw ProtocolError.invalidHeader
}
if scenario == "bad-key" {
    try send(Packet(.proof, Data(repeating: 0, count: 32)))
    exit(EXIT_SUCCESS)
}
try send(Packet(.proof, code.proof(host: true, hostNonce: nonce, guestNonce: greeting.payload)))
var incoming = PacketCipher(key: code.channelKey(host: false, hostNonce: nonce, guestNonce: greeting.payload))
var outgoing = PacketCipher(key: code.channelKey(host: true, hostNonce: nonce, guestNonce: greeting.payload))
try send(outgoing.seal(Packet(.screenRole, Data([role]))))
let frameId = Data("C0FFEE00-0000-4000-8000-000000000000".utf8)
if scenario == "receive" {
    try send(outgoing.seal(Packet(.image, frameId + Data([2, 17]))))
    try send(outgoing.seal(Packet(.image, frameId + Data([3, 23]))))
}
var frameAcks = 0
var replyAcks = 0
while true {
    let packet = try incoming.open(readPacket())
    switch packet.kind {
    case .ping:
        let captions = scenario.hasPrefix("captions-") && packet.payload == CaptionWire.probe
        try send(outgoing.seal(Packet(.pong, captions ? CaptionWire.reply : packet.payload)))
        if captions && scenario == "captions-receive" {
            try send(outgoing.seal(Packet(.caption, Data([255]))))
            try send(outgoing.seal(CaptionWire.encode("Говорящий A · Привет 👋")!))
        }
    case .caption:
        guard scenario == "captions-send", CaptionWire.decode(packet.payload) == "Говорящий B · Ответ" else {
            throw ProtocolError.invalidHeader
        }
        exit(EXIT_SUCCESS)
    case .message:
        let id = Data(packet.payload.prefix(36))
        let text = Data(packet.payload.dropFirst(36))
        guard String(data: text, encoding: .utf8) == "Windows → Mac 👋" else {
            throw ProtocolError.invalidMessage
        }
        if scenario == "chat-retry" {
            exit(EXIT_SUCCESS)
        } else {
            try send(outgoing.seal(Packet(.delivered, id)))
            let replyId = Data("DEADBEEF-0000-4000-8000-000000000000".utf8)
            let reply = Packet(.message, replyId + Data("Mac → Windows 🚀".utf8))
            try send(outgoing.seal(reply))
            try send(outgoing.seal(reply))
        }
    case .image:
        guard scenario == "capture-recovered", packet.payload.suffix(3) == Data([3, 17, 23]) else {
            throw ProtocolError.invalidHeader
        }
        try send(outgoing.seal(Packet(.imageAck, Data(packet.payload.prefix(36)))))
        exit(EXIT_SUCCESS)
    case .imageAck:
        guard scenario == "receive", packet.payload == frameId else { throw ProtocolError.invalidHeader }
        frameAcks += 1
    case .screenStopped: break
    case .delivered:
        guard frameAcks == 2, String(data: packet.payload, encoding: .ascii) == "DEADBEEF-0000-4000-8000-000000000000" else {
            throw ProtocolError.invalidMessage
        }
        replyAcks += 1
        if replyAcks == 2 { exit(EXIT_SUCCESS) }
    default: throw ProtocolError.invalidHeader
    }
}
