import Foundation

@MainActor
final class FrameAssistant: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var busy = false
    @Published private(set) var answer = ""
    @Published private(set) var frameTime: Date?
    @Published private(set) var failure = ""

    private var configuration: CloudConfiguration?
    private var pattern = ""
    private var worker: Task<Void, Never>?
    private var generation = UUID()
    private var gate = FrameScanGate()
    private var previousJPEG: Data?

    func enable(_ configuration: CloudConfiguration, pattern: String) {
        self.configuration = configuration
        self.pattern = pattern
        failure = ""
        gate = FrameScanGate()
        previousJPEG = nil
        enabled = true
    }

    func pause() {
        generation = UUID()
        worker?.cancel()
        busy = false
    }

    func disable() {
        pause()
        enabled = false
        configuration = nil
        previousJPEG = nil
    }

    func reset() {
        disable()
        answer = ""
        frameTime = nil
        failure = ""
    }

    func analyze(_ frame: Session.DisplayFrame) {
        guard enabled, worker == nil, let configuration,
              gate.claim(frame.id, at: ProcessInfo.processInfo.systemUptime) else { return }

        let pixels = frame.pixels
        let timestamp = Date()
        let generation = self.generation
        let pattern = self.pattern
        busy = true
        worker = Task {
            defer {
                worker = nil
                busy = false
            }
            do {
                let jpeg = try await Task.detached(priority: .utility) { try FrameJPEG.encode(pixels) }.value
                try Task.checkCancellation()
                guard jpeg != previousJPEG else { return }
                previousJPEG = jpeg
                let text = try await CloudTools.frameDraft(configuration, pattern: pattern, jpeg: jpeg)
                guard !Task.isCancelled, generation == self.generation else { return }
                answer = text
                frameTime = timestamp
            } catch {
                guard !Task.isCancelled, generation == self.generation else { return }
                failure = error.localizedDescription
                disable()
            }
        }
    }
}
