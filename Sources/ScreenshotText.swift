import CoreGraphics
import Foundation
import Vision

enum ScreenshotText {
    private static let recognitionQueue = DispatchQueue(label: "local.macbridge.screen-text", qos: .userInitiated)

    private static let preferredLanguages: [String] = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        guard let supported = try? request.supportedRecognitionLanguages() else { return [] }
        return ["ru", "en"].compactMap { language in
            supported.first { $0 == language || $0.hasPrefix(language + "-") }
        }
    }()

    static func recognizeInBackground(image: CGImage) async -> Result<String, Error> {
        await withCheckedContinuation { continuation in
            // Vision's synchronous request can wait for work on other queues.
            recognitionQueue.async {
                continuation.resume(returning: Result { try recognize(image: image) })
            }
        }
    }

    static func recognize(image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.minimumTextHeight = min(0.03125, 9 / Float(image.height))
        request.usesLanguageCorrection = false
        if preferredLanguages.isEmpty {
            request.automaticallyDetectsLanguage = true
        } else {
            request.recognitionLanguages = preferredLanguages
        }

        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
