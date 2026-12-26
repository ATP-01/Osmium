// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet (Sources/Core/CPBitmapTemplate.swift & Sources/Access/CCBitmapWriter.m),
// originally ported from CarCanvas (leminlimez/CarCanvas).
import CoreGraphics
import Foundation
import ImageIO
import ObjectiveC.runtime
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Validated single-image, raw 32-bit CPBitmap template parser and renderer.
public struct CPBitmapTemplate: Sendable {
    public static let magic: UInt32 = 0xDCB543A2
    public static let maxDimension: Int = 16_384
    public static let maxFileBytes: Int = 256 * 1024 * 1024
    public static let maxPixelBytes: Int = 128 * 1024 * 1024

    public let width: Int
    public let height: Int
    public let alignedWidth: Int
    public let trailerLength: Int
    public let originalData: Data
    public let format: UInt32

    public var pixelRegionLength: Int { alignedWidth * height * 4 }

    public static func hasCPBitmapSignature(_ data: Data) -> Bool {
        guard data.count >= 28, data.count <= maxFileBytes else { return false }
        return data.withUnsafeBytes { raw in
            func word(_ distance: Int) -> UInt32 {
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: data.count - distance, as: UInt32.self))
            }
            let width = Int(word(20))
            let height = Int(word(16))
            return word(4) == magic &&
                word(8) == 1 &&
                width > 0 && width <= maxDimension &&
                height > 0 && height <= maxDimension &&
                // Product cap (stage 19): a forged header claiming
                // 16384x16384 must not drive a ~1GB bitmap alloc in
                // apply/decode paths that only consult pixelSize.
                width * height <= maxPixelBytes / 4
        }
    }

    public static func pixelSize(_ data: Data) -> CGSize? {
        guard hasCPBitmapSignature(data) else { return nil }
        return data.withUnsafeBytes { raw in
            let width = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: data.count - 20, as: UInt32.self))
            let height = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: data.count - 16, as: UInt32.self))
            return CGSize(width: CGFloat(width), height: CGFloat(height))
        }
    }

    public static func parse(_ data: Data) throws -> CPBitmapTemplate {
        guard hasCPBitmapSignature(data) else {
            throw AppearanceError.unrecognizedCPBitmap(data.count)
        }
        func word(_ distanceFromEnd: Int) -> UInt32 {
            data.withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: data.count - distanceFromEnd, as: UInt32.self))
            }
        }
        let width = Int(word(20))
        let height = Int(word(16))
        let format = word(12)
        let metadataLength = Int(word(24))

        guard word(4) == magic,
              word(8) == 1,
              format <= 1,
              width > 0, height > 0,
              width <= maxDimension, height <= maxDimension,
              metadataLength <= data.count - 28 else {
            throw AppearanceError.unrecognizedCPBitmap(data.count)
        }

        let trailer = 28 + metadataLength
        let pixelLength = data.count - trailer
        guard pixelLength > 0, pixelLength <= maxPixelBytes else {
            throw AppearanceError.unrecognizedCPBitmap(data.count)
        }

        if metadataLength > 0 {
            let metadata = data.subdata(in: pixelLength..<(data.count - 28))
            guard metadata.starts(with: Data("bplist00".utf8)),
                  (try? PropertyListSerialization.propertyList(from: metadata, options: [], format: nil)) != nil else {
                throw AppearanceError.unrecognizedCPBitmap(data.count)
            }
        }

        let strides = Set([16, 8, 4, 1].map { ((width + $0 - 1) / $0) * $0 })
            .filter { $0 * height * 4 == pixelLength }
        guard strides.count == 1, let aligned = strides.first else {
            throw AppearanceError.unrecognizedCPBitmap(data.count)
        }

        return CPBitmapTemplate(
            width: width,
            height: height,
            alignedWidth: aligned,
            trailerLength: trailer,
            originalData: data,
            format: format
        )
    }

    public static func aspectFillRect(imageSize: CGSize, targetSize: CGSize, center: CGPoint) -> CGRect {
        let scale = max(targetSize.width / imageSize.width, targetSize.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        let x = min(0, max(targetSize.width - width, targetSize.width / 2 - center.x * width))
        let y = min(0, max(targetSize.height - height, targetSize.height / 2 - (1 - center.y) * height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    public func render(image: CGImage, order: CarPlayChannelOrder) throws -> Data {
        var pixels = Data(count: pixelRegionLength)
        let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: alignedWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: bitmapInfo(order: order).rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .high
            let rect = Self.aspectFillRect(
                imageSize: CGSize(width: CGFloat(image.width), height: CGFloat(image.height)),
                targetSize: CGSize(width: CGFloat(width), height: CGFloat(height)),
                center: CGPoint(x: 0.5, y: 0.5)
            )
            context.draw(image, in: rect)
            return true
        }
        guard drew else {
            throw AppearanceError.cpBitmapRenderFailed
        }
        pixels.append(originalData.suffix(trailerLength))
        return pixels
    }

    public func previewImage(order: CarPlayChannelOrder = .bgra) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(originalData.prefix(pixelRegionLength)) as CFData) else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: alignedWidth * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo(order: order),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    public static func encodePNG(from image: CGImage) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw AppearanceError.cpBitmapRenderFailed
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw AppearanceError.cpBitmapRenderFailed
        }
        return out as Data
    }

    /// Synthesizes a spec-compliant raw 32-bit CPBitmap buffer with optional binary plist metadata.
    public static func makeBuffer(
        width: Int,
        height: Int,
        alignment: Int = 16,
        format: UInt32 = 1,
        metadata: [String: Any]? = nil,
        fillBytePattern: (UInt8, UInt8, UInt8, UInt8) = (0x20, 0x40, 0x80, 0xFF)
    ) throws -> Data {
        guard width > 0, height > 0, width <= maxDimension, height <= maxDimension else {
            throw AppearanceError.cpBitmapRenderFailed
        }
        let aligned = ((width + alignment - 1) / alignment) * alignment
        let pixelCount = aligned * height
        var data = Data(capacity: pixelCount * 4 + 64)
        var pixelBytes = [UInt8](repeating: 0, count: pixelCount * 4)
        for idx in 0..<pixelCount {
            let base = idx * 4
            pixelBytes[base] = fillBytePattern.0
            pixelBytes[base + 1] = fillBytePattern.1
            pixelBytes[base + 2] = fillBytePattern.2
            pixelBytes[base + 3] = fillBytePattern.3
        }
        data.append(contentsOf: pixelBytes)

        let metaData: Data
        if let metadata {
            metaData = try PropertyListSerialization.data(fromPropertyList: metadata, format: .binary, options: 0)
        } else {
            metaData = Data()
        }
        data.append(metaData)

        // 28-byte CPBitmap trailer (7 little-endian UInt32 words, read from end):
        // -28: reserved/zero, -24: metadataLength, -20: width, -16: height, -12: format, -8: version(1), -4: magic
        let trailerWords: [UInt32] = [
            0,
            UInt32(metaData.count),
            UInt32(width),
            UInt32(height),
            format,
            1,
            magic
        ]
        for word in trailerWords {
            var le = word.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func bitmapInfo(order: CarPlayChannelOrder) -> CGBitmapInfo {
        let alpha: CGImageAlphaInfo
        if format == 0 {
            alpha = order == .bgra ? .noneSkipFirst : .noneSkipLast
        } else {
            alpha = order == .bgra ? .premultipliedFirst : .premultipliedLast
        }
        return CGBitmapInfo(rawValue: alpha.rawValue)
            .union(order == .bgra ? .byteOrder32Little : .byteOrder32Big)
    }
}

/// Pure-Swift port of Facet `CCBitmapWriter.m`: dynamically resolves UIKit's CPBitmap category
/// methods with strict Objective-C ABI signature validation (no bridging header required).
public enum SystemCPBitmapCodec {
    private static func methodHasValidSignature(_ method: Method?, isReader: Bool) -> Bool {
        guard let method, method_getNumberOfArguments(method) == 4 else { return false }
        let retPtr = method_copyReturnType(method)
        let pathPtr = method_copyArgumentType(method, 2)
        let flagsPtr = method_copyArgumentType(method, 3)
        defer {
            free(retPtr)
            free(pathPtr)
            free(flagsPtr)
        }
        let retStr = String(cString: retPtr)
        guard let pathPtr, let flagsPtr else { return false }
        let pathStr = String(cString: pathPtr)
        let flagsStr = String(cString: flagsPtr)
        guard pathStr.first == "@", flagsStr == "i" else { return false }
        if isReader {
            return retStr.first == "@"
        }
        return retStr == "B" || retStr == "c"
    }

    public static func isAvailable() -> Bool {
        #if canImport(UIKit)
        let selector = NSSelectorFromString("writeToCPBitmapFile:flags:")
        let method = class_getInstanceMethod(UIImage.self, selector)
        return methodHasValidSignature(method, isReader: false)
        #else
        return false
        #endif
    }

    public static func write(image: CGImage, to url: URL) -> Bool {
        #if canImport(UIKit)
        guard url.isFileURL, !url.path.isEmpty else { return false }
        let selector = NSSelectorFromString("writeToCPBitmapFile:flags:")
        guard let method = class_getInstanceMethod(UIImage.self, selector),
              methodHasValidSignature(method, isReader: false) else {
            return false
        }
        typealias WriteFn = @convention(c) (AnyObject, Selector, NSString, Int32) -> ObjCBool
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: WriteFn.self)
        let uiImage = UIImage(cgImage: image)
        return fn(uiImage, selector, url.path as NSString, 1).boolValue
        #else
        return false
        #endif
    }

    public static func readImage(from url: URL) -> CGImage? {
        #if canImport(UIKit)
        guard url.isFileURL, !url.path.isEmpty else { return nil }
        let selector = NSSelectorFromString("imageWithContentsOfCPBitmapFile:flags:")
        guard let method = class_getClassMethod(UIImage.self, selector),
              methodHasValidSignature(method, isReader: true) else {
            return nil
        }
        typealias ReadFn = @convention(c) (AnyClass, Selector, NSString, Int32) -> AnyObject?
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: ReadFn.self)
        guard let decoded = fn(UIImage.self, selector, url.path as NSString, 0) as? UIImage else {
            return nil
        }
        return decoded.cgImage
        #else
        return nil
        #endif
    }
}
