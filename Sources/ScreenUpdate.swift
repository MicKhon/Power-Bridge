import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ScreenRegion: Equatable, Sendable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    func fits(width canvasWidth: Int, height canvasHeight: Int) -> Bool {
        x >= 0 && y >= 0 && width > 0 && height > 0
            && x + width <= canvasWidth && y + height <= canvasHeight
    }
}

struct ScreenRaster: Sendable {
    static let maximumDimension = 1_920
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bitmapInfo = CGBitmapInfo(rawValue:
        CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)

    let width: Int
    let height: Int
    private var pixels: Data

    var bounds: ScreenRegion { ScreenRegion(x: 0, y: 0, width: width, height: height) }

    init?(image: CGImage) {
        let width = image.width
        let height = image.height
        guard (1...Self.maximumDimension).contains(width), (1...Self.maximumDimension).contains(height) else { return nil }

        var pixels = Data(count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { storage -> Bool in
            guard let context = CGContext(data: storage.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: Self.colorSpace,
                                          bitmapInfo: Self.bitmapInfo.rawValue) else { return false }
            let area = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(area)
            context.draw(image, in: area)
            return true
        }
        guard rendered else { return nil }

        self.width = width
        self.height = height
        self.pixels = pixels
    }

    func difference(from previous: ScreenRaster) -> ScreenRegion? {
        guard previous.width == width, previous.height == height else { return bounds }
        let rowBytes = width * 4
        return pixels.withUnsafeBytes { current in
            previous.pixels.withUnsafeBytes { old in
                let a = current.baseAddress!
                let b = old.baseAddress!
                var left = width
                var right = 0
                var top = height
                var bottom = 0
                for y in 0..<height {
                    let row = y * rowBytes
                    guard memcmp(a + row, b + row, rowBytes) != 0 else { continue }
                    top = min(top, y)
                    bottom = y + 1
                    for x in stride(from: 0, to: width, by: 32) {
                        let end = min(width, x + 32)
                        if x >= left, end <= right { continue }
                        let offset = row + x * 4
                        if memcmp(a + offset, b + offset, (end - x) * 4) != 0 {
                            left = min(left, x)
                            right = max(right, end)
                        }
                    }
                }
                guard top < bottom, left < right else { return nil }
                return ScreenRegion(x: left, y: top, width: right - left, height: bottom - top)
            }
        }
    }

    func image(in region: ScreenRegion? = nil) -> CGImage? {
        let region = region ?? bounds
        guard region.fits(width: width, height: height) else { return nil }
        var data = pixels
        if region != bounds {
            data = Data(capacity: region.width * region.height * 4)
            for row in region.y..<(region.y + region.height) {
                let start = (row * width + region.x) * 4
                data.append(pixels[start..<(start + region.width * 4)])
            }
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: region.width, height: region.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: region.width * 4, space: Self.colorSpace, bitmapInfo: Self.bitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    mutating func apply(_ patch: ScreenRaster, in region: ScreenRegion) -> Bool {
        guard patch.width == region.width, patch.height == region.height,
              region.fits(width: width, height: height) else { return false }
        let patchRowBytes = region.width * 4
        for y in 0..<region.height {
            let start = ((region.y + y) * width + region.x) * 4
            let patchStart = y * patchRowBytes
            pixels.replaceSubrange(start..<(start + patchRowBytes), with: patch.pixels[patchStart..<(patchStart + patchRowBytes)])
        }
        return true
    }
}

struct ScreenReference: Sendable {
    let id: UUID
    let raster: ScreenRaster
}

struct ScreenTransfer {
    static let mediaWindow = 6
    static let displayDeadline: TimeInterval = 7
    private static let minimumBudget = 42 * 1024
    private static let maximumBudget = 192 * 1024
    private(set) var budget = 96 * 1024

    mutating func completed(bytes: Int, elapsed: TimeInterval) {
        // Tiny patches reflect acknowledgement latency more than sustained throughput.
        guard bytes >= 16 * 1024 else { return }
        let estimate = Int(Double(bytes) * 2.0 / max(0.15, elapsed))
        budget = min(Self.maximumBudget, max(Self.minimumBudget, (budget + estimate) / 2))
    }

    mutating func expired() {
        budget = max(Self.minimumBudget, budget * 2 / 3)
    }
}

enum ScreenUpdate {
    static let maximumBytes = 512 * 1024
    static let capability = Data("MacBridge/screen-regions/1".utf8)

    // The header carries the canvas size, changed rectangle and optional base frame ID.
    static func encode(_ raster: ScreenRaster, previous: ScreenReference?, budget: Int = maximumBytes) -> Data? {
        let full = raster.bounds
        var bounds = full
        var base: UUID?
        if let previous, previous.raster.bounds == full {
            guard let changed = raster.difference(from: previous.raster) else { return nil }
            if changed.width * changed.height < full.width * full.height * 3 / 4 {
                bounds = changed
                base = previous.id
            }
        }
        guard let image = raster.image(in: bounds) else { return nil }
        var header = Data([base == nil ? 0 : 1])
        for field in [raster.width, raster.height, bounds.x, bounds.y, bounds.width, bounds.height] {
            header.append(contentsOf: [UInt8(field >> 8), UInt8(field & 255)])
        }
        if let base { header.append(contentsOf: base.uuidString.utf8) }

        let budget = min(budget, maximumBytes) - header.count
        guard budget > 0 else { return nil }
        guard let encoded = compress(image, budget: budget) else { return nil }
        header.append(encoded)
        return header
    }

    static func decode(_ data: Data, previous: ScreenReference?) -> ScreenRaster? {
        guard (14...maximumBytes).contains(data.count), let kind = data.first, kind <= 1 else { return nil }
        let start = data.startIndex
        let fields = (0..<6).map { field in
            let index = start + 1 + field * 2
            return Int(data[index]) * 256 + Int(data[index + 1])
        }
        let width = fields[0]
        let height = fields[1]
        let bounds = ScreenRegion(x: fields[2], y: fields[3], width: fields[4], height: fields[5])
        guard (1...ScreenRaster.maximumDimension).contains(width), (1...ScreenRaster.maximumDimension).contains(height),
              bounds.fits(width: width, height: height) else { return nil }

        var offset = 13
        if kind == 1 {
            guard data.count > offset + 36, let previous, previous.raster.width == width, previous.raster.height == height,
                  Data(data.dropFirst(offset).prefix(36)) == Data(previous.id.uuidString.utf8) else { return nil }
            offset += 36
        } else if bounds != ScreenRegion(x: 0, y: 0, width: width, height: height) {
            return nil
        }
        guard let image = decodeImage(Data(data.dropFirst(offset)), width: bounds.width, height: bounds.height),
              let raster = ScreenRaster(image: image) else { return nil }
        if kind == 0 { return raster }
        guard var combined = previous?.raster, combined.apply(raster, in: bounds) else { return nil }
        return combined
    }

    private static func compress(_ image: CGImage, budget: Int) -> Data? {
        let bestJPEG = encodeImage(image, format: .jpeg, quality: 0.83)
        if let png = encodeImage(image, format: .png),
           png.count <= budget, png.count <= max(32 * 1024, (bestJPEG?.count ?? budget) * 5 / 4) {
            return png
        }
        if let bestJPEG, bestJPEG.count <= budget { return bestJPEG }
        for quality in [0.73, 0.61, 0.49, 0.35, 0.22, 0.14] {
            if let data = encodeImage(image, format: .jpeg, quality: quality), data.count <= budget { return data }
        }
        return nil
    }

    private static func encodeImage(_ image: CGImage, format: UTType, quality: Double? = nil) -> Data? {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, format.identifier as CFString, 1, nil) else { return nil }
        let properties = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] } ?? [:]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? bytes as Data : nil
    }

    static func decodeImage(_ data: Data, width: Int? = nil, height: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let format = CGImageSourceGetType(source) as String?,
              format == UTType.jpeg.identifier || format == UTType.png.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let imageWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let imageHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...ScreenRaster.maximumDimension).contains(imageWidth),
              (1...ScreenRaster.maximumDimension).contains(imageHeight),
              width == nil || width == imageWidth, height == nil || height == imageHeight else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    static func rescale(_ image: CGImage, longestSide: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > longestSide else { return image }
        let width = max(1, image.width * longestSide / longest)
        let height = max(1, image.height * longestSide / longest)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
