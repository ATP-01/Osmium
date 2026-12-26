// SPDX-License-Identifier: GPL-3.0-only
//
// WalletArtworkCodec.swift
// Real PNG and PDF artwork inspection, dimension-preserving rendering,
// and thumbnail generation for Wallet passes.
//
// Adapted from Facet (https://github.com/huami1314/Facet,
// commit 9880db5aa71475079dbf92211567cc44ece6e1f0, GPL-3.0-only):
// - Sources/Core/Skins.swift (orientation baking, aspect-fill PNG rendering,
//   PDF generation, PDF page rasterization, thumbnail downsampling)
// - Sources/Core/CardStore.swift (PNG/PDF format & scale rules)

import CoreGraphics
import Foundation
import ImageIO
import UIKit

public struct CoreGraphicsWalletArtworkCodec: WalletArtworkCodecProtocol, Sendable {
    public init() {}

    public func inspectDimensions(data: Data, format: WalletArtworkFormat) throws -> WalletPixelSize {
        guard !data.isEmpty else {
            throw WalletError.imageDecodeFailed("Artwork data is empty.")
        }
        switch format {
        case .png:
            // Header properties only, never a full decode: scan
            // calls this per artwork file, and a small PNG can
            // declare huge pixels (dimension bomb -> jetsam).
            // Same caps as the bounded thumbnail path (stage 10).
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) > 0,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                    as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width <= 16_384, height <= 16_384,
                  width * height <= 64 * 1024 * 1024
            else {
                throw WalletError.imageDecodeFailed("Data is not a valid decodable PNG image.")
            }
            let size = WalletPixelSize(width: width, height: height)
            guard size.isValid else {
                throw WalletError.imageDecodeFailed("Decoded PNG image has non-positive dimensions.")
            }
            return size

        case .pdf:
            guard let provider = CGDataProvider(data: data as CFData),
                  let document = CGPDFDocument(provider),
                  let page = document.page(at: 1)
            else {
                throw WalletError.imageDecodeFailed("Data is not a valid PDF document.")
            }
            let mediaBox = page.getBoxRect(.mediaBox)
            // Guard before Int(): extreme/non-finite mediaBox
            // would trap (stage 10).
            guard mediaBox.width.isFinite, mediaBox.height.isFinite,
                  mediaBox.width > 0, mediaBox.height > 0,
                  mediaBox.width <= 16_384, mediaBox.height <= 16_384
            else {
                throw WalletError.imageDecodeFailed("PDF page 1 mediaBox has invalid dimensions.")
            }
            let width = Int(mediaBox.width.rounded())
            let height = Int(mediaBox.height.rounded())
            let size = WalletPixelSize(width: width, height: height)
            guard size.isValid else {
                throw WalletError.imageDecodeFailed("PDF page 1 mediaBox has non-positive dimensions.")
            }
            return size
        }
    }

    /// Byte cap for a user-picked source image, aligned with the
    /// artwork read cap. Enforced before any decode (stage 13).
    public static let maxSourceBytes = 32 * 1024 * 1024

    public func validateSourceImage(_ sourceImageData: Data) throws -> WalletPixelSize {
        guard !sourceImageData.isEmpty else {
            throw WalletError.imageDecodeFailed("Source image data is empty.")
        }
        guard sourceImageData.count <= Self.maxSourceBytes else {
            throw WalletError.imageDecodeFailed(
                "Source image exceeds \(Self.maxSourceBytes / 1024 / 1024) MB limit.")
        }
        // Header dimensions first, capped like the thumbnail path:
        // a small file declaring huge pixels must never reach a
        // full decode (jetsam instead of the size popup).
        let size: WalletPixelSize
        if let source = CGImageSourceCreateWithData(sourceImageData as CFData, nil),
           CGImageSourceGetCount(source) > 0,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
               as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int {
            guard width > 0, height > 0,
                  width <= 16_384, height <= 16_384,
                  width * height <= 64 * 1024 * 1024
            else {
                throw WalletError.imageDecodeFailed("Source image dimensions exceed limits.")
            }
            size = WalletPixelSize(width: width, height: height)
        } else if let provider = CGDataProvider(data: sourceImageData as CFData),
                  let document = CGPDFDocument(provider),
                  let page = document.page(at: 1) {
            let rect = page.getBoxRect(.mediaBox)
            guard rect.width.isFinite, rect.height.isFinite,
                  rect.width > 0, rect.height > 0,
                  rect.width <= 16_384, rect.height <= 16_384,
                  rect.width * rect.height <= 64 * 1024 * 1024
            else {
                throw WalletError.imageDecodeFailed("Source PDF dimensions exceed limits.")
            }
            size = WalletPixelSize(
                width: Int(rect.width.rounded()), height: Int(rect.height.rounded()))
        } else {
            throw WalletError.imageDecodeFailed("Unsupported or corrupted source image data.")
        }
        guard size.isValid else {
            throw WalletError.imageDecodeFailed("Source image has invalid dimensions.")
        }
        // Bounded decode probe: header-readable but truncated data
        // must fail here, not at apply time.
        guard renderThumbnail(artworkData: sourceImageData, format: .png, maxDimension: 128) != nil
        else {
            throw WalletError.imageDecodeFailed("Unsupported or corrupted source image data.")
        }
        return size
    }

    public func renderReplacement(
        sourceImageData: Data,
        format: WalletArtworkFormat,
        targetSize: WalletPixelSize
    ) throws -> Data {
        // Card-face bound: a corrupt pass declaring huge artwork
        // dimensions must error, not allocate a 64 Mpx renderer
        // bitmap (stage 15).
        guard targetSize.isValid,
              targetSize.width <= 4096, targetSize.height <= 4096,
              targetSize.width * targetSize.height <= 16 * 1024 * 1024
        else {
            throw WalletError.artworkRenderFailed(
                fileName: format.rawValue,
                reason: "Invalid target dimensions \(targetSize.width)x\(targetSize.height)."
            )
        }
        // Bounded decode at 2x target (orientation baked by
        // ImageIO transform): never materialize native size.
        let decodeCap = min(4096, max(targetSize.width, targetSize.height) * 2)
        guard let thumbData = renderThumbnail(
                  artworkData: sourceImageData, format: .png, maxDimension: decodeCap),
              let decoded = UIImage(data: thumbData)
        else {
            throw WalletError.imageDecodeFailed("Could not decode source image for rendering.")
        }
        let normalized = decoded
        let cgTarget = CGSize(width: CGFloat(targetSize.width), height: CGFloat(targetSize.height))

        switch format {
        case .png:
            let rendered = aspectFillImage(from: normalized, size: cgTarget)
            guard let pngData = rendered.pngData(), !pngData.isEmpty else {
                throw WalletError.artworkRenderFailed(
                    fileName: "png",
                    reason: "Failed to encode PNG output."
                )
            }
            return pngData

        case .pdf:
            let aspectFilled = aspectFillImage(from: normalized, size: cgTarget)
            let pdfFormat = UIGraphicsPDFRendererFormat()
            let renderer = UIGraphicsPDFRenderer(
                bounds: CGRect(origin: .zero, size: cgTarget),
                format: pdfFormat
            )
            let pdfData = renderer.pdfData { context in
                context.beginPage()
                aspectFilled.draw(in: CGRect(origin: .zero, size: cgTarget))
            }
            guard !pdfData.isEmpty else {
                throw WalletError.artworkRenderFailed(
                    fileName: "pdf",
                    reason: "Failed to encode PDF output."
                )
            }
            return pdfData
        }
    }

    public func renderThumbnail(
        artworkData: Data,
        format: WalletArtworkFormat,
        maxDimension: Int = 480
    ) -> Data? {
        guard maxDimension > 0, !artworkData.isEmpty else { return nil }
        let maxDimension = min(maxDimension, 4096)
        // Bounded decode: the batch path runs automatically for
        // every card, so a small file with huge pixel dimensions
        // must never allocate a full-size bitmap. ImageIO
        // downsamples during decode; PDF rasterizes at the scaled
        // size directly. Neither path materializes native size.
        if format != .pdf, let thumbnail = boundedImageThumbnail(
            data: artworkData, maxDimension: maxDimension
        ) {
            return thumbnail
        }
        if let thumbnail = boundedPDFThumbnail(
            data: artworkData, maxDimension: maxDimension
        ) {
            return thumbnail
        }
        if format == .pdf {
            return boundedImageThumbnail(data: artworkData, maxDimension: maxDimension)
        }
        return nil
    }

    private func boundedImageThumbnail(data: Data, maxDimension: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0
        else { return nil }
        // Dimension bomb guard before thumbnail decode (batch path
        // runs automatically per card).
        // Missing properties must not bypass the dimension guard.
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              width <= 16_384, height <= 16_384,
              width * height <= 64 * 1024 * 1024
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary
        ), cgImage.width > 0, cgImage.height > 0,
           cgImage.width <= maxDimension, cgImage.height <= maxDimension
        else { return nil }
        return UIImage(cgImage: cgImage).pngData()
    }

    private func boundedPDFThumbnail(data: Data, maxDimension: Int) -> Data? {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider),
              let page = document.page(at: 1)
        else { return nil }
        let rect = page.getBoxRect(.mediaBox)
        guard rect.width > 0, rect.height > 0,
              rect.width.isFinite, rect.height.isFinite
        else { return nil }
        let scale = min(1.0, CGFloat(maxDimension) / max(rect.width, rect.height))
        let target = CGSize(
            width: max(1, floor(rect.width * scale)),
            height: max(1, floor(rect.height * scale))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: target, format: format).image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(CGRect(origin: .zero, size: target))
            cg.translateBy(x: 0, y: target.height)
            cg.scaleBy(x: scale, y: -scale)
            cg.translateBy(x: -rect.origin.x, y: -rect.origin.y)
            cg.drawPDFPage(page)
        }
        return image.pngData()
    }

    // MARK: - Helpers (adapted from Facet/Sources/Core/Skins.swift)

    private func aspectFillImage(from image: UIImage, size: CGSize) -> UIImage {
        guard image.size.width > 0, image.size.height > 0,
              size.width > 0, size.height > 0
        else {
            return image
        }
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let scaled = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let origin = CGPoint(
            x: (size.width - scaled.width) / 2,
            y: (size.height - scaled.height) / 2
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: origin, size: scaled))
        }
    }
}
