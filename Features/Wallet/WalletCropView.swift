import SwiftUI
import UIKit

/// Pure crop geometry (0.3.10): aspect-fill base scale, pan clamp,
/// visible-region mapping to the 1536x969 output. Kept separate
/// from the view so tests can pin the math.
enum WalletCropMath {
    static let outputSize = CGSize(width: 1536, height: 969)
    static let minZoom: CGFloat = 1
    static let maxZoom: CGFloat = 5

    static func baseScale(image: CGSize, viewport: CGSize) -> CGFloat {
        guard image.width > 0, image.height > 0,
              viewport.width > 0, viewport.height > 0 else { return 1 }
        return max(viewport.width / image.width,
                   viewport.height / image.height)
    }

    static func clampedOffset(
        _ proposed: CGSize, image: CGSize, viewport: CGSize, zoom: CGFloat
    ) -> CGSize {
        let scale = baseScale(image: image, viewport: viewport) * zoom
        let maxX = max(0, (image.width * scale - viewport.width) / 2)
        let maxY = max(0, (image.height * scale - viewport.height) / 2)
        return CGSize(
            width: min(maxX, max(-maxX, proposed.width)),
            height: min(maxY, max(-maxY, proposed.height)))
    }

    /// Offset keeping the image point under `anchor` (relative to
    /// viewport center) fixed while zoom changes old -> new.
    static func anchoredOffset(
        _ offset: CGSize, anchor: CGPoint,
        oldZoom: CGFloat, newZoom: CGFloat
    ) -> CGSize {
        guard oldZoom > 0 else { return offset }
        let ratio = newZoom / oldZoom
        return CGSize(
            width: anchor.x - (anchor.x - offset.width) * ratio,
            height: anchor.y - (anchor.y - offset.height) * ratio)
    }

    /// Source-image rect currently visible in the viewport.
    static func visibleRect(
        image: CGSize, viewport: CGSize, zoom: CGFloat, offset: CGSize
    ) -> CGRect {
        let scale = baseScale(image: image, viewport: viewport) * zoom
        guard scale > 0 else { return CGRect(origin: .zero, size: image) }
        let size = CGSize(width: viewport.width / scale,
                          height: viewport.height / scale)
        let origin = CGPoint(
            x: (image.width - size.width) / 2 - offset.width / scale,
            y: (image.height - size.height) / 2 - offset.height / scale)
        return CGRect(origin: origin, size: size)
    }
}

/// Interactive card-face crop: 1536:969 viewport, drag to pan
/// (clamped), pinch / slider zoom 1-5x, thirds grid while
/// interacting, reset. No explanatory copy — layout explains.
struct WalletCropView: View {
    let sourceData: Data
    let onDone: (Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var zoom: CGFloat = 1
    @State private var lastZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var viewport: CGSize = .zero
    @State private var interacting = false
    @State private var rendering = false
    @State private var loadFailed = false
    @State private var renderFailed = false
    @State private var pinchAnchor: CGPoint?
    @State private var renderTask: Task<Void, Never>?
    @State private var dragInvalidated = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                GeometryReader { geo in
                    ZStack {
                        Color.secondary.opacity(0.12)
                        if let image {
                            let scale = WalletCropMath.baseScale(
                                image: image.size, viewport: geo.size) * zoom
                            Image(uiImage: image)
                                .resizable()
                                .frame(width: image.size.width * scale,
                                       height: image.size.height * scale)
                                .offset(offset)
                        } else if loadFailed {
                            Label("wallet.error.photo_read_failed",
                                  systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("wallet.crop.failed")
                        } else {
                            ProgressView()
                        }
                        if interacting { grid }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .clipShape(RoundedRectangle(
                        cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
                    .gesture(drag(in: geo.size))
                    .simultaneousGesture(pinch(in: geo.size))
                    .onAppear { viewport = geo.size }
                    .onChange(of: geo.size) { _, size in
                        viewport = size
                        if let image {
                            offset = WalletCropMath.clampedOffset(
                                offset, image: image.size,
                                viewport: size, zoom: zoom)
                            lastOffset = offset
                        }
                    }
                }
                .aspectRatio(
                    WalletCropMath.outputSize.width
                        / WalletCropMath.outputSize.height,
                    contentMode: .fit)
                HStack(spacing: 12) {
                    Image(systemName: "minus.magnifyingglass")
                        .foregroundStyle(.secondary)
                    Slider(value: zoomBinding,
                           in: WalletCropMath.minZoom...WalletCropMath.maxZoom)
                        .accessibilityIdentifier("wallet.crop.zoom")
                    Image(systemName: "plus.magnifyingglass")
                        .foregroundStyle(.secondary)
                    Text(String(format: "%.1f×", zoom))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
                if renderFailed {
                    Label("wallet.error.photo_read_failed",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("wallet.crop.renderFailed")
                }
                if zoom > 1.001 || offset != .zero {
                    Button("wallet.crop.reset") {
                        withAnimation(.easeOut(duration: 0.2)) {
                            zoom = 1; lastZoom = 1
                            offset = .zero; lastOffset = .zero
                        }
                    }
                    .accessibilityIdentifier("wallet.crop.reset")
                }
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("wallet.crop.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") {
                        renderTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("wallet.crop.done") { render() }
                        .fontWeight(.semibold)
                        .disabled(image == nil || rendering || viewport.width <= 0 || viewport.height <= 0)
                        .accessibilityIdentifier("wallet.crop.done")
                }
            }
        }
        .interactiveDismissDisabled(rendering)
        .onDisappear { renderTask?.cancel() }
        .task {
            let data = sourceData
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                // Bounded decode (max 4096) + orientation baked.
                guard let thumb = CoreGraphicsWalletArtworkCodec()
                    .renderThumbnail(
                        artworkData: data, format: .png, maxDimension: 4096)
                else { return nil }
                return UIImage(data: thumb)
            }.value
            image = decoded
            loadFailed = decoded == nil
        }
    }

    private var grid: some View {
        GeometryReader { geo in
            Path { path in
                for i in 1...2 {
                    let x = geo.size.width * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: geo.size.height))
                    let y = geo.size.height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: geo.size.width, y: y))
                }
            }
            .stroke(Color.white.opacity(0.55), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }

    private var zoomBinding: Binding<CGFloat> {
        Binding(
            get: { zoom },
            set: { next in
                zoom = next
                lastZoom = next
                if let image {
                    offset = WalletCropMath.clampedOffset(
                        offset, image: image.size,
                        viewport: viewport, zoom: next)
                    lastOffset = offset
                }
            })
    }

    private func drag(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                interacting = true
                guard let image, pinchAnchor == nil, !dragInvalidated else { return }
                offset = WalletCropMath.clampedOffset(
                    CGSize(width: lastOffset.width + value.translation.width,
                           height: lastOffset.height + value.translation.height),
                    image: image.size, viewport: size, zoom: zoom)
            }
            .onEnded { _ in
                dragInvalidated = false
                guard pinchAnchor == nil else { return }
                lastOffset = offset
                interacting = false
            }
    }

    private func pinch(in size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                interacting = true
                if pinchAnchor == nil {
                    // Rebase from current visible state so a
                    // second finger mid-drag doesn't snap, and
                    // invalidate the in-flight drag translation.
                    lastOffset = offset
                    lastZoom = zoom
                    dragInvalidated = true
                    pinchAnchor = CGPoint(
                        x: (value.startAnchor.x - 0.5) * size.width,
                        y: (value.startAnchor.y - 0.5) * size.height)
                }
                let next = min(WalletCropMath.maxZoom,
                               max(WalletCropMath.minZoom,
                                   lastZoom * value.magnification))
                if let image, let anchor = pinchAnchor {
                    let anchored = WalletCropMath.anchoredOffset(
                        lastOffset, anchor: anchor,
                        oldZoom: lastZoom, newZoom: next)
                    offset = WalletCropMath.clampedOffset(
                        anchored, image: image.size,
                        viewport: size, zoom: next)
                }
                zoom = next
            }
            .onEnded { _ in
                lastZoom = zoom
                lastOffset = offset
                pinchAnchor = nil
                interacting = false
            }
    }

    private func render() {
        guard let image, !rendering,
              viewport.width > 0, viewport.height > 0 else { return }
        rendering = true
        renderFailed = false
        let rect = WalletCropMath.visibleRect(
            image: image.size, viewport: viewport,
            zoom: zoom, offset: offset)
        renderTask = Task { @MainActor in
            let png = await Task.detached(priority: .userInitiated) {
                () -> Data? in
                guard rect.width > 0, rect.height > 0,
                      rect.width.isFinite, rect.height.isFinite
                else { return nil }
                let out = WalletCropMath.outputSize
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                let renderer = UIGraphicsImageRenderer(
                    size: out, format: format)
                let rendered = renderer.image { _ in
                    let scale = out.width / rect.width
                    image.draw(in: CGRect(
                        x: -rect.origin.x * scale,
                        y: -rect.origin.y * scale,
                        width: image.size.width * scale,
                        height: image.size.height * scale))
                }
                return rendered.pngData()
            }.value
            rendering = false
            guard !Task.isCancelled else { return }
            if let png {
                onDone(png)
                dismiss()
            } else {
                renderFailed = true
            }
        }
    }
}
