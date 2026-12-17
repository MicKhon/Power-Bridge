import CoreImage
import CoreMedia
import ScreenCaptureKit

private final class LatestFrame: NSObject, SCStreamOutput {
    private let lock = NSLock()
    private var current: (UUID, CVPixelBuffer)?

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen, let buffer = sampleBuffer.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue else { return }
        lock.withLock { current = (UUID(), buffer) }
    }

    func read(after previous: UUID?) -> (UUID, CVPixelBuffer)? {
        lock.withLock {
            guard let current, current.0 != previous else { return nil }
            return current
        }
    }
}

@MainActor
final class CaptureSource: NSObject {
    var onStarted: (() -> Void)?
    var onStopped: ((String?) -> Void)?

    private let picker = SCContentSharingPicker.shared
    private let samples = DispatchQueue(label: "local.macbridge.capture")
    private let encoder = DispatchQueue(label: "local.macbridge.screen-encoder", qos: .userInitiated)
    private let context = CIContext()
    private var choosing = false
    private var active = false
    private var stream: SCStream?
    private var frame: LatestFrame?

    func present() {
        guard !active else { return }
        active = true
        choosing = true
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow, .singleDisplay]
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        picker.maximumStreamCount = 1
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func stop() {
        guard active else { return }
        active = false
        choosing = false
        picker.remove(self)
        picker.isActive = false
        let oldStream = stream
        stream = nil
        frame = nil
        oldStream?.stopCapture { _ in }
    }

    func encode<Output: Sendable>(
        after previous: UUID?, using encode: @escaping @Sendable (CGImage) -> Output?
    ) async -> (UUID, Output?)? {
        guard let (id, buffer) = frame?.read(after: previous) else { return nil }
        let ciImage = CIImage(cvPixelBuffer: buffer)
        let context = self.context
        return await withCheckedContinuation { continuation in
            encoder.async {
                let data = context.createCGImage(ciImage, from: ciImage.extent).flatMap(encode)
                continuation.resume(returning: (id, data))
            }
        }
    }

    private func start(_ filter: SCContentFilter) {
        guard choosing, stream == nil else { return }
        choosing = false

        let size = filter.contentRect.size
        let longest = max(size.width, size.height)
        guard longest > 0, longest.isFinite else {
            finish("Область захвата недоступна")
            return
        }
        let scale = min(CGFloat(filter.pointPixelScale), CGFloat(ScreenRaster.maximumDimension) / longest)
        let settings = SCStreamConfiguration()
        settings.width = max(2, Int(size.width * scale) / 2 * 2)
        settings.height = max(2, Int(size.height * scale) / 2 * 2)
        settings.minimumFrameInterval = CMTime(value: 1, timescale: 5)
        settings.queueDepth = 3
        settings.pixelFormat = kCVPixelFormatType_32BGRA
        settings.showsCursor = true

        let output = LatestFrame()
        let stream = SCStream(filter: filter, configuration: settings, delegate: self)
        do {
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: samples)
        } catch {
            finish("Не удалось открыть захват экрана. " + error.localizedDescription)
            return
        }

        self.stream = stream
        frame = output
        Task {
            do {
                try await stream.startCapture()
                if self.stream === stream {
                    onStarted?()
                } else {
                    try? await stream.stopCapture()
                }
            } catch {
                guard self.stream === stream else { return }
                finish("Не удалось начать захват. " + error.localizedDescription)
            }
        }
    }

    private func finish(_ message: String?) {
        stop()
        onStopped?(message)
    }
}

extension CaptureSource: SCContentSharingPickerObserver, SCStreamDelegate {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            if choosing && stream == nil { finish(nil) }
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                          for stream: SCStream?) {
        Task { @MainActor in
            if stream == nil { start(filter) }
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            if choosing { finish("Не удалось открыть выбор экрана. " + error.localizedDescription) }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            if self.stream === stream { finish("Показ завершён. " + error.localizedDescription) }
        }
    }
}
