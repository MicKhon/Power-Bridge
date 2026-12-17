import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct FrameScanGate {
    private var previous: UUID?
    private var next = 0.0

    mutating func claim(_ id: UUID, at now: TimeInterval) -> Bool {
        guard previous != id, now >= next else { return false }
        previous = id
        next = now + 5
        return true
    }
}

enum FrameJPEG {
    static func encode(_ pixels: CGImage) throws -> Data {
        let scale = min(1, 1600 / Double(max(pixels.width, pixels.height)))
        let width = max(1, Int(Double(pixels.width) * scale))
        let height = max(1, Int(Double(pixels.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw CloudError.response }
        context.interpolationQuality = .high
        context.draw(pixels, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw CloudError.response }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CloudError.response }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CloudError.response }
        return data as Data
    }
}

