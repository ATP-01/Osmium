// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX LaunchArtworkImages.swift (GPL-3.0-only).
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

public enum LaunchArtworkImages {
    public static let maximumPhoto = 32 * 1024 * 1024
    private static let appleKTXMagic: [UInt8] = [0x41, 0x41, 0x50, 0x4C, 0x0D, 0x0A, 0x1A, 0x0A]

    public static func dimensions(_ data: Data) throws -> (width: Int, height: Int) {
        let width: Int
        let height: Int
        let bytes = [UInt8](data.prefix(48))
        if bytes.count >= 48, Array(bytes[0..<8]) == appleKTXMagic {
            func word(_ offset: Int) -> Int {
                Int(bytes[offset])
                    | (Int(bytes[offset + 1]) << 8)
                    | (Int(bytes[offset + 2]) << 16)
                    | (Int(bytes[offset + 3]) << 24)
            }
            guard Array(bytes[12..<16]) == Array("HEAD".utf8), word(16) == 1 else {
                throw MediaCustomizationError.invalidImage("Invalid Apple KTX snapshot header.")
            }
            width = word(40)
            height = word(44)
        } else {
            guard let source = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ),
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                let w = properties[kCGImagePropertyPixelWidth] as? Int,
                let h = properties[kCGImagePropertyPixelHeight] as? Int
            else {
                throw MediaCustomizationError.invalidImage("Unable to read image dimensions.")
            }
            width = w
            height = h
        }
        guard width > 0, height > 0, width <= 4096, height <= 4096 else {
            throw MediaCustomizationError.invalidImage("Image dimensions \(width)x\(height) out of bounds.")
        }
        return (width, height)
    }

    public static func render(_ photo: Data, width: Int, height: Int) throws -> Data {
        guard !photo.isEmpty,
              photo.count <= maximumPhoto,
              width > 0,
              height > 0,
              width <= 4096,
              height <= 4096,
              let source = CGImageSourceCreateWithData(
                  photo as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary
              ),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let sourceWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let sourceHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              sourceWidth > 0,
              sourceHeight > 0,
              sourceWidth <= 15_000,
              sourceHeight <= 15_000,
              sourceWidth * sourceHeight <= 120_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(
                  source,
                  0,
                  [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                      kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary
              ),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            throw MediaCustomizationError.invalidImage("Source photo cannot be rendered to \(width)x\(height).")
        }

        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let scale = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
        let drawWidth = CGFloat(image.width) * scale
        let drawHeight = CGFloat(image.height) * scale
        context.interpolationQuality = .high
        context.draw(
            image,
            in: CGRect(
                x: (CGFloat(width) - drawWidth) / 2,
                y: (CGFloat(height) - drawHeight) / 2,
                width: drawWidth,
                height: drawHeight
            )
        )

        guard let result = context.makeImage() else {
            throw MediaCustomizationError.invalidImage("Failed to finalize rendered image.")
        }
        return try encodePNG(result)
    }

    public static func preview(_ data: Data) -> Data? {
        guard let size = try? dimensions(data) else { return nil }
        #if canImport(UIKit)
        if data.prefix(4) == Data([0x41, 0x41, 0x50, 0x4C]), let image = UIImage(data: data)?.cgImage {
            return try? encodePNG(image)
        }
        #endif
        let ratio = min(1.0, 900.0 / Double(max(size.width, size.height)))
        return try? render(
            data,
            width: max(1, Int(Double(size.width) * ratio)),
            height: max(1, Int(Double(size.height) * ratio))
        )
    }

    public static func exportPNG(_ data: Data) -> Data? {
        guard (try? dimensions(data)) != nil else { return nil }
        #if canImport(UIKit)
        if let image = UIImage(data: data)?.cgImage {
            return try? encodePNG(image)
        }
        #endif
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return nil
        }
        return try? encodePNG(image)
    }

    private static func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw MediaCustomizationError.invalidImage("Unable to create PNG encoder.")
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else {
            throw MediaCustomizationError.invalidImage("Unable to encode PNG output.")
        }
        return data as Data
    }
}
