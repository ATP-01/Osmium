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
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else {
                throw WalletError.imageDecodeFailed("Data is not a valid decodable PNG image.")
            }
            let size = WalletPixelSize(width: cgImage.width, height: cgImage.height)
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
            let width = Int(mediaBox.width.rounded())
            let height = Int(mediaBox.height.rounded())
            let size = WalletPixelSize(width: width, height: height)
            guard size.isValid else {
                throw WalletError.imageDecodeFailed("PDF page 1 mediaBox has non-positive dimensions.")
            }
            return size
        }
    }

    public func validateSourceImage(_ sourceImageData: Data) throws -> WalletPixelSize {
        guard !sourceImageData.isEmpty else {
            throw WalletError.imageDecodeFailed("Source image data is empty.")
        }
        guard let image = decodeImage(from: sourceImageData) else {
            throw WalletError.imageDecodeFailed("Unsupported or corrupted source image data.")
        }
        let width: Int
        let height: Int
        if let cgImage = image.cgImage {
            width = cgImage.width
            height = cgImage.height
        } else {
            width = Int((image.size.width * image.scale).rounded())
            height = Int((image.size.height * image.scale).rounded())
        }
        let size = WalletPixelSize(width: width, height: height)
        guard size.isValid else {
            throw WalletError.imageDecodeFailed("Source image has invalid dimensions.")
        }
        return size
    }

    public func renderReplacement(
        sourceImageData: Data,
        format: WalletArtworkFormat,
        targetSize: WalletPixelSize
    ) throws -> Data {
        guard targetSize.isValid else {
            throw WalletError.artworkRenderFailed(
                fileName: format.rawValue,
                reason: "Invalid target dimensions \(targetSize.width)x\(targetSize.height)."
            )
        }
        guard let decoded = decodeImage(from: sourceImageData) else {
            throw WalletError.imageDecodeFailed("Could not decode source image for rendering.")
        }
        let normalized = fixedOrientation(decoded)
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
        guard maxDimension > 0, let image = decodeImage(from: artworkData, preferredFormat: format) else {
            return nil
        }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1.0, CGFloat(maxDimension) / max(size.width, size.height))
        let target = CGSize(
            width: max(1, floor(size.width * scale)),
            height: max(1, floor(size.height * scale))
        )
        return aspectFillImage(from: fixedOrientation(image), size: target).pngData()
    }

    // MARK: - Helpers (adapted from Facet/Sources/Core/Skins.swift)

    private func decodeImage(from data: Data, preferredFormat: WalletArtworkFormat? = nil) -> UIImage? {
        if preferredFormat != .pdf, let image = UIImage(data: data) {
            return image
        }
        if let provider = CGDataProvider(data: data as CFData),
           let document = CGPDFDocument(provider),
           let page = document.page(at: 1) {
            let rect = page.getBoxRect(.mediaBox)
            guard rect.width > 0, rect.height > 0 else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            return UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
                let cg = context.cgContext
                cg.setFillColor(UIColor.white.cgColor)
                cg.fill(CGRect(origin: .zero, size: rect.size))
                cg.translateBy(x: 0, y: rect.height)
                cg.scaleBy(x: 1, y: -1)
                cg.drawPDFPage(page)
            }
        }
        if preferredFormat == .pdf, let image = UIImage(data: data) {
            return image
        }
        return nil
    }

    private func fixedOrientation(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        guard image.size.width > 0, image.size.height > 0 else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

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
