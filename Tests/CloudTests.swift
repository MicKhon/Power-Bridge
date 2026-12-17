import Foundation
import CoreGraphics
import ImageIO

func testCloudRequests() async throws {
    require(CloudConfiguration(endpoint: "http://example.invalid", key: "test", model: "m") == nil, "Invalid API URL accepted")
    require(CloudConfiguration(endpoint: "https://example.invalid", key: "test\nkey", model: "m") == nil, "Invalid API key accepted")
    let config = CloudConfiguration(endpoint: "https://example.invalid/v1", key: "test", model: "m")!
    let rules = URLSessionConfiguration.ephemeral
    rules.protocolClasses = [CloudFixture.self]
    let session = URLSession(configuration: rules)
    defer { session.invalidateAndCancel() }
    let draft = try await CloudTools.draft(config, pattern: "pattern", prompt: "prompt", session: session)
    require(draft == "Черновик", "Wrong draft")
    let sample = screenshot(lines: ["POWER BRIDGE"], width: 1920, height: 1080)
    let jpeg = try FrameJPEG.encode(sample)
    let source = CGImageSourceCreateWithData(jpeg as CFData, nil)!
    let scaled = CGImageSourceCreateImageAtIndex(source, 0, nil)!
    require(scaled.width == 1600 && scaled.height == 900, "Incorrect dimensions for the AI frame")
    require(try await CloudTools.frameDraft(config, pattern: "pattern", jpeg: jpeg, session: session) == "Черновик кадра",
            "Wrong frame draft")
    let proposed = try await CloudTools.layoutDraft(config, brief: "Чат сверху", sketch: jpeg, session: session)
    require(try WorkspaceGrid.proposal(proposed).tiles.first?.block == .chat, "Sketch layout did not reach the editor contract")
    let textOnly = try await CloudTools.layoutDraft(config, brief: "Чат сверху", sketch: nil, session: session)
    require(try WorkspaceGrid.proposal(textOnly).tiles.first?.block == .chat, "Text-only layout did not reach the editor contract")
    var gate = FrameScanGate()
    let first = UUID(), latest = UUID()
    require(gate.claim(first, at: 0), "Initial frame must start immediately")
    require(!gate.claim(latest, at: 4.9), "New frames must wait for the rate limit")
    require(!gate.claim(first, at: 5), "Unchanged frame must be skipped")
    require(gate.claim(latest, at: 5), "Latest frame must be eligible after the interval")
    let speech = try await CloudTools.transcribe(Data("synthetic WAV".utf8), configuration: config, speakers: true, session: session)
    require(speech.segments?.map(\.speaker) == ["A", "B"], "Speaker labels were lost")
    let caption = CaptionWire.encode(String(repeating: "👋", count: 301))
    require(caption?.payload.count == 1200 && caption.flatMap { CaptionWire.decode($0.payload) } != nil, "Caption was cut inside a Unicode scalar")
    require(CaptionWire.decode(Data([255])) == nil, "Invalid caption was accepted")
}

private final class CloudFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = request.url!
            require(url.host == "example.invalid" && request.httpMethod == "POST", "Unexpected request destination")
            require(request.value(forHTTPHeaderField: "Authorization") == "Bearer test", "Missing test authorization")
            let payload = try body()
            let json: String
            if url.path == "/v1/chat/completions" {
                let body = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
                let messages = body?["messages"] as? [[String: Any]] ?? []
                require(messages.count == 2, "Unexpected context sent to the provider")
                if messages[0]["content"] as? String == WorkspaceGrid.instructions {
                    let input = messages[1]["content"]
                    if let parts = input as? [[String: Any]] {
                        let image = parts.last?["image_url"] as? [String: String]
                        require(parts.first?["text"] as? String == "Чат сверху" && image?["url"]?.hasPrefix("data:image/jpeg;base64,") == true,
                                "Unexpected context in sketch proposal")
                    } else { require(input as? String == "Чат сверху", "Wrong text-only layout brief") }
                    let layout = #"{"columns":6,"rows":6,"scale":110,"tiles":[{"block":"chat","column":0,"row":0,"width":2,"height":2}]}"#
                    let encoded = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": layout]]]])
                    json = String(decoding: encoded, as: UTF8.self)
                } else if let parts = messages[1]["content"] as? [[String: Any]] {
                    let image = parts.last?["image_url"] as? [String: String]
                    let url = image?["url"] ?? ""
                    let prefix = "data:image/jpeg;base64,"
                    let decoded = Data(base64Encoded: String(url.dropFirst(prefix.count)))
                    require(parts.count == 2 && url.hasPrefix(prefix) && decoded?.prefix(2) == Data([255, 216]),
                            "Expected inline JPEG with no extra context")
                    json = #"{"choices":[{"message":{"content":"Черновик кадра"}}]}"#
                } else {
                    require(messages.map { $0["content"] as? String } == ["pattern", "prompt"], "Wrong text context")
                    json = #"{"choices":[{"message":{"content":"Черновик"}}]}"#
                }
            } else {
                let words = String(decoding: payload, as: UTF8.self)
                require(url.path == "/v1/audio/transcriptions" && words.contains("diarized_json")
                        && words.contains("chunking_strategy") && words.contains("synthetic WAV"), "Incorrect audio request")
                json = #"{"segments":[{"speaker":"A","text":"Привет"},{"speaker":"B","text":"Ответ"}]}"#
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private func body() throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 1024)
        while true {
            let length = stream.read(&bytes, maxLength: bytes.count)
            if length < 0 { throw stream.streamError ?? CloudError.response }
            if length == 0 { return data }
            data.append(contentsOf: bytes.prefix(length))
        }
    }
}
