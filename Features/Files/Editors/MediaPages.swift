import AVFoundation
import AVKit
import Combine
import ImageIO
import Observation
import QuickLook
import SwiftUI
import UIKit

/// Relays a background media-loader failure back to the page. The loader's failure handler
/// is `@Sendable`, so only this box crosses the boundary; the page installs its own
/// main-actor callback and `MediaStreamLoader` delivers on the main queue.
final class MediaFailureRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@MainActor (String) -> Void)?

    func install(_ handler: (@MainActor (String) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    /// Invoked on the main queue by `MediaStreamLoader.reportFailureOnce`.
    func deliver(_ reason: String) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        MainActor.assumeIsolated { handler?(reason) }
    }
}

/// image page: the real file decoded through ImageIO, with zoom.
public struct ImageViewerPage: View {
    private let url: URL

    @State private var image: UIImage?
    @State private var failureMessage: String?
    @State private var zoom: CGFloat = 1
    @State private var isLoading = false

    public init(url: URL) {
        self.url = url
    }

    public var body: some View {
        VStack(spacing: 12) {
            if isLoading {
                ProgressView()
            } else if let image {
                ScrollView([.horizontal, .vertical]) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(
                            width: image.size.width * zoom,
                            height: image.size.height * zoom
                        )
                        .accessibilityIdentifier("files.editor.image")
                }

                HStack(spacing: 16) {
                    Button {
                        zoom = max(0.25, zoom / 2)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .accessibilityIdentifier("files.editor.imageZoomOut")

                    Text(String(format: "%.0f%%", zoom * 100))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Button {
                        zoom = min(8, zoom * 2)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .accessibilityIdentifier("files.editor.imageZoomIn")

                    Button("common.default") { zoom = 1 }
                        .font(.caption)
                }
                .padding(.bottom, 8)
            } else if let failureMessage {
                Text(failureMessage)
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .padding()
                    .accessibilityIdentifier("files.editor.loadError")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) { await load() }
    }

    private func load() async {
        isLoading = true
        failureMessage = nil
        defer { isLoading = false }

        // Only the file bytes cross the isolation boundary; decoding stays on the main actor.
        let target = url
        let outcome = await Task.detached(priority: .userInitiated) { () -> Result<Data, EditorError> in
            do {
                return .success(try POSIXFileIO.readRegularFileWithGeneration(at: target).data)
            } catch let error as EditorError {
                return .failure(error)
            } catch {
                return .failure(.invalidInput(error.localizedDescription))
            }
        }.value

        switch outcome {
        case .success(let data):
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else {
                image = nil
                failureMessage = editorErrorText(
                    EditorError.unsupportedFormat("The file could not be decoded as an image.")
                )
                return
            }
            image = UIImage(cgImage: cgImage)
            zoom = 1
        case .failure(let error):
            image = nil
            failureMessage = editorErrorText(error)
        }
    }
}

/// audio/video page: streams the real file through `MediaReader` + `AVPlayer`
/// (512 KiB chunks over the custom resource loader), so playback works across containers
/// without copying the whole file.
public struct MediaPlayerPage: View {
    private let url: URL
    private let services: EditorEngineServices

    @State private var player: AVPlayer?
    @State private var failureMessage: String?
    @State private var isLoading = false
    @State private var isPlaying = false
    @State private var didPlayToEnd = false
    @State private var reader: MediaFileReader?
    @State private var relay = MediaFailureRelay()

    public init(url: URL, services: EditorEngineServices) {
        self.url = url
        self.services = services
    }

    public var body: some View {
        VStack(spacing: 16) {
            if isLoading {
                ProgressView()
            } else if let player {
                VideoPlayer(player: player)
                    .frame(minHeight: 220)
                    .accessibilityIdentifier("files.editor.mediaPlayer")

                HStack(spacing: 20) {
                    Button {
                        if isPlaying {
                            player.pause()
                        } else if didPlayToEnd {
                            restart(player)
                        } else {
                            player.play()
                        }
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3)
                    }
                    .accessibilityIdentifier("files.editor.mediaPlayPause")

                    Button {
                        restart(player)
                    } label: {
                        Image(systemName: "backward.end.fill")
                    }
                    .accessibilityIdentifier("files.editor.mediaRestart")
                }
                .padding(.bottom, 12)
                // The VideoPlayer's own controls can start/stop playback too;
                // mirror the player's real state instead of assuming taps here
                // are the only source of truth.
                .onReceive(player.publisher(for: \.timeControlStatus)) { status in
                    isPlaying = status != .paused
                    if status == .playing {
                        didPlayToEnd = false
                    }
                }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: AVPlayerItem.didPlayToEndTimeNotification,
                        object: player.currentItem
                    )
                ) { _ in
                    isPlaying = false
                    didPlayToEnd = true
                }
            } else if let failureMessage {
                Text(failureMessage)
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .padding()
                    .accessibilityIdentifier("files.editor.loadError")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) { await prepare() }
        .onAppear { relay.install { reason in failureMessage = reason } }
        .onDisappear {
            relay.install(nil)
            teardown()
        }
    }

    private func prepare() async {
        isLoading = true
        failureMessage = nil
        defer { isLoading = false }
        do {
            let made = try services.mediaReader.makeStreamingPlayerItem(
                at: url,
                onFailure: { [relay] reason in relay.deliver(reason) }
            )
            reader = made.reader
            player = AVPlayer(playerItem: made.item)
            isPlaying = false
            didPlayToEnd = false
        } catch {
            failureMessage = editorErrorText(error)
        }
    }

    private func restart(_ player: AVPlayer) {
        didPlayToEnd = false
        player.seek(to: .zero)
        player.play()
    }

    private func teardown() {
        player?.pause()
        player = nil
        isPlaying = false
        didPlayToEnd = false
        reader?.close()
        reader = nil
    }
}

/// Quick Look page: previews the real file. A regular file on disk is handed to Quick
/// Look directly, so no temporary copy is created or left behind.
public struct QuickLookPage: UIViewControllerRepresentable {
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    public func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    public func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        context.coordinator.url = url
        uiViewController.reloadData()
    }

    public final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) {
            self.url = url
        }

        public func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        public func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
