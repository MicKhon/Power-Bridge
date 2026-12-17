import CryptoKit
import Foundation

struct WindowsInvitation {
    let code: UUID
    let address: String
    let port: UInt8

    init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, let code = UUID(uuidString: String(parts[0])),
              parts[1].utf8.count == 12, parts[1].utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              UInt64(parts[1], radix: 16) != 0, let port = UInt8(parts[2]), (1...30).contains(port) else { return nil }
        let hex = Array(parts[1].uppercased())
        self.code = code
        self.address = stride(from: 0, to: hex.count, by: 2).map { String(hex[$0...($0 + 1)]) }.joined(separator: ":")
        self.port = port
    }
}

struct Invitation {
    let code: UUID

    var serviceID: String {
        let digest = SHA256.hash(data: Data(("mac-bridge-service/1/" + code.uuidString).utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )).uuidString
    }

    func proof(host: Bool, hostNonce: Data, guestNonce: Data) -> Data {
        let transcript = context(label: "mac-bridge-auth/1", host: host, hostNonce: hostNonce, guestNonce: guestNonce)
        return Data(HMAC<SHA256>.authenticationCode(for: transcript, using: secret))
    }

    func verifyProof(_ proof: Data, host: Bool, hostNonce: Data, guestNonce: Data) -> Bool {
        let transcript = context(label: "mac-bridge-auth/1", host: host, hostNonce: hostNonce, guestNonce: guestNonce)
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: transcript, using: secret)
    }

    func channelKey(host: Bool, hostNonce: Data, guestNonce: Data) -> SymmetricKey {
        let info = context(label: "mac-bridge-channel/1", host: host, hostNonce: hostNonce, guestNonce: guestNonce)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, info: info, outputByteCount: 32)
    }

    private var secret: SymmetricKey { SymmetricKey(data: Data(code.uuidString.utf8)) }

    private func context(label: String, host: Bool, hostNonce: Data, guestNonce: Data) -> Data {
        var transcript = Data(label.utf8)
        transcript.append(host ? 1 : 0)
        transcript.append(hostNonce)
        transcript.append(guestNonce)
        return transcript
    }
}

enum PacketKind: UInt8 {
    case hello = 1, proof, ping, pong, message, delivered, image, imageAck, screenStopped, sealed, screenRole, caption
}

enum CaptionWire {
    static let probe = Data("macbridge/captions?1".utf8)
    static let reply = Data("macbridge/captions!1".utf8)
    static let payloadLimit = 1200

    static func encode(_ text: String) -> Packet? {
        var bytes = Data()
        for scalar in text.unicodeScalars {
            let chunk = String(scalar).utf8
            guard bytes.count + chunk.count <= payloadLimit else { break }
            bytes.append(contentsOf: chunk)
        }
        return bytes.isEmpty ? nil : Packet(.caption, bytes)
    }

    static func decode(_ bytes: Data) -> String? {
        guard !bytes.isEmpty, bytes.count <= payloadLimit, let text = String(data: bytes, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}

struct Packet {
    static let maximumPayload = 4_096
    let kind: PacketKind
    let payload: Data

    init(_ kind: PacketKind, _ payload: Data = Data()) {
        self.kind = kind
        self.payload = payload
    }

    func encoded() -> Data {
        precondition(payload.count <= Self.maximumPayload)
        var bytes = Data([kind.rawValue, UInt8(payload.count >> 8), UInt8(payload.count & 255)])
        bytes.append(payload)
        return bytes
    }
}

enum ProtocolError: Error {
    case invalidHeader, invalidMessage, invalidSequence
}

struct PacketCipher {
    private let key: SymmetricKey
    private var sequence: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    private func nonce() throws -> ChaChaPoly.Nonce {
        var bytes = Data(repeating: 0, count: 4)
        var counter = sequence.bigEndian
        withUnsafeBytes(of: &counter) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    mutating func seal(_ packet: Packet) throws -> Packet {
        var payload = Data([packet.kind.rawValue])
        payload.append(packet.payload)
        let box = try ChaChaPoly.seal(payload, using: key, nonce: nonce())
        guard box.combined.count <= Packet.maximumPayload else { throw ProtocolError.invalidHeader }
        sequence += 1
        return Packet(.sealed, box.combined)
    }

    mutating func open(_ packet: Packet) throws -> Packet {
        guard packet.kind == .sealed else { throw ProtocolError.invalidHeader }
        let box = try ChaChaPoly.SealedBox(combined: packet.payload)
        let expected = try nonce()
        guard box.nonce.withUnsafeBytes({ Data($0) }) == expected.withUnsafeBytes({ Data($0) }) else {
            throw ProtocolError.invalidSequence
        }
        let clear = try ChaChaPoly.open(box, using: key)
        guard let first = clear.first, let kind = PacketKind(rawValue: first) else { throw ProtocolError.invalidHeader }
        sequence += 1
        return Packet(kind, Data(clear.dropFirst()))
    }
}

struct PacketDecoder {
    private var buffer = Data()

    mutating func consume(_ bytes: Data) throws -> [Packet] {
        buffer.append(bytes)
        var packets: [Packet] = []
        while buffer.count >= 3 {
            let start = buffer.startIndex
            let length = Int(buffer[start + 1]) * 256 + Int(buffer[start + 2])
            guard let kind = PacketKind(rawValue: buffer[start]), length <= Packet.maximumPayload else {
                throw ProtocolError.invalidHeader
            }
            guard buffer.count >= 3 + length else { break }
            packets.append(Packet(kind, Data(buffer[(start + 3)..<(start + 3 + length)])))
            buffer.removeFirst(3 + length)
        }
        return packets
    }
}

struct ChatEntry: Codable, Identifiable {
    let id: UUID
    let text: String
    let outgoing: Bool
    var delivered: Bool
}

struct ChatLog {
    private let file: URL
    private(set) var entries: [ChatEntry]
    private var ids: Set<UUID>

    init(file: URL) throws {
        self.file = file
        do {
            entries = try JSONDecoder().decode([ChatEntry].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            entries = []
        }
        ids = Set(entries.map(\.id))
    }

    mutating func queue(_ text: String) throws {
        guard Self.isValid(text) else { throw ProtocolError.invalidMessage }
        let entry = ChatEntry(id: UUID(), text: text, outgoing: true, delivered: false)
        try save(entries + [entry])
        ids.insert(entry.id)
    }

    mutating func receive(id: UUID, text: String) throws {
        guard Self.isValid(text) else { throw ProtocolError.invalidMessage }
        guard !ids.contains(id) else { return }
        let entry = ChatEntry(id: id, text: text, outgoing: false, delivered: true)
        try save(entries + [entry])
        ids.insert(id)
    }

    mutating func acknowledge(_ id: UUID) throws {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.outgoing && !$0.delivered }) else { return }
        var updated = entries
        updated[index].delivered = true
        try save(updated)
    }

    private mutating func save(_ updated: [ChatEntry]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        entries = updated
    }

    static func isValid(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 2_000
    }
}

