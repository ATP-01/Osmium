// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Localization

func appearanceString(_ key: String, _ arguments: CVarArg...) -> String {
    let format = NSLocalizedString(key, comment: "")
    guard !arguments.isEmpty else { return format }
    return String(format: format, locale: Locale.current, arguments: arguments)
}

/// Every Appearance failure keeps the engine's own reason; nothing is rounded down to a
/// generic "failed" message and no local draft is ever presented as a device write.
func appearanceErrorText(_ error: Error) -> String {
    guard let issue = error as? AppearanceError else {
        return appearanceString("appearance.error.generic", error.localizedDescription)
    }
    switch issue {
    case .authorizationFailed(let detail):
        return appearanceString("appearance.error.authorization", detail)
    case .emptyPageSelection:
        return appearanceString("appearance.error.empty_page_selection")
    case .iconMultisetMismatch(let missing, let extra):
        return appearanceString("appearance.error.icon_multiset", missing.count, extra.count)
    case .widgetCountMismatch(let expected, let actual):
        return appearanceString("appearance.error.widget_count", expected, actual)
    case .invalidLayoutStructure(let reason):
        return appearanceString("appearance.error.invalid_layout", reason)
    case .snapshotNotFound(let id):
        return appearanceString("appearance.error.snapshot_not_found", id.uuidString)
    case .originalBackupMissing:
        return appearanceString("appearance.error.original_backup_missing")
    case .invalidBundleID(let id):
        return appearanceString("appearance.error.invalid_bundle_id", id)
    case .invalidIconTitle(let title):
        return appearanceString("appearance.error.invalid_icon_title", title)
    case .invalidIconImage:
        return appearanceString("appearance.error.invalid_icon_image")
    case .iconThemeRecordNotFound(let id):
        return appearanceString("appearance.error.icon_record_not_found", id.uuidString)
    case .emptyBatch:
        return appearanceString("appearance.error.empty_batch")
    case .unsafePath(let path):
        return appearanceString("appearance.error.unsafe_path", path)
    case .archiveInvalid(let detail):
        return appearanceString("appearance.error.archive_invalid", detail)
    case .sizeLimitExceeded(let limit, let actual):
        return appearanceString("appearance.error.size_limit", actual, limit)
    case .externalModificationDetected(let target):
        return appearanceString("appearance.error.external_modification", target)
    case .deviceMismatch(let expected, let actual):
        return appearanceString("appearance.error.device_mismatch", expected, actual)
    case .noCompatibleWallpaperDescriptors:
        return appearanceString("appearance.error.no_descriptors")
    case .posterBoardStoreNotFound:
        return appearanceString("appearance.error.posterboard_store")
    case .wallpaperPackNotFound(let id):
        return appearanceString("appearance.error.pack_not_found", id.uuidString)
    case .nothingToRestore:
        return appearanceString("appearance.error.nothing_to_restore")
    case .videoUnreadable(let detail):
        return appearanceString("appearance.error.video_unreadable", detail)
    case .videoDurationOutOfBounds(let duration, let limit):
        return appearanceString("appearance.error.video_duration", duration, limit)
    case .videoCountLimitExceeded(let limit, let actual):
        return appearanceString("appearance.error.video_count", actual, limit)
    case .videoFrameCountLimitExceeded(let limit, let actual):
        return appearanceString("appearance.error.video_frames", actual, limit)
    case .videoTemplateMissing:
        return appearanceString("appearance.error.video_template")
    case .carPlayCacheNotFound:
        return appearanceString("appearance.error.carplay_cache")
    case .unrecognizedCPBitmap(let bytes):
        return appearanceString("appearance.error.cpbitmap", bytes)
    case .cpBitmapRenderFailed:
        return appearanceString("appearance.error.cpbitmap_render")
    case .cpBitmapVerificationFailed(let fileName):
        return appearanceString("appearance.error.cpbitmap_verification", fileName)
    case .carPlayBackupMissing(let fileName):
        return appearanceString("appearance.error.carplay_backup", fileName)
    case .slotRollbackFailed(let slot, let originalError, let rollbackError):
        return appearanceString("appearance.error.slot_rollback", slot, originalError, rollbackError)
    case .corruptFile(let detail):
        return appearanceString("appearance.error.corrupt_file", detail)
    case .ioFailed(let detail):
        return appearanceString("appearance.error.io", detail)
    }
}

/// Failure raised by the page layer when a committed write cannot be independently reread.
enum AppearanceVerifyFailure: LocalizedError, Sendable {
    case layoutDigestMismatch
    case iconDigestMismatch
    case snapshotMissing
    case snapshotStillPresent
    case recordStillPresent
    case installedFileMissing(String)
    case slotDigestMismatch(String)
    case slotBackupStillPresent(String)

    var errorDescription: String? {
        switch self {
        case .layoutDigestMismatch:
            return appearanceString("appearance.error.verify_layout")
        case .iconDigestMismatch:
            return appearanceString("appearance.error.verify_icon")
        case .snapshotMissing:
            return appearanceString("appearance.error.verify_snapshot_missing")
        case .snapshotStillPresent:
            return appearanceString("appearance.error.verify_snapshot_present")
        case .recordStillPresent:
            return appearanceString("appearance.error.verify_record_present")
        case .installedFileMissing(let relative):
            return appearanceString("appearance.error.verify_installed", relative)
        case .slotDigestMismatch(let fileName):
            return appearanceString("appearance.error.verify_slot", fileName)
        case .slotBackupStillPresent(let fileName):
            return appearanceString("appearance.error.verify_slot_backup", fileName)
        }
    }
}

// MARK: - Shared Chrome

struct AppearanceAuthorizationRow: View {
    /// Module-specific identifier so UI tests (and VoiceOver users) can
    /// tell which module is unavailable without privileged access.
    var identifier: String = "appearance.authorization"

    var body: some View {
        Section {
            Label(appearanceString("appearance.authorization.required"), systemImage: "lock.fill")
                .foregroundStyle(StatusTone.warning.foregroundColor)
                .accessibilityIdentifier(identifier)
            Text(appearanceString("appearance.authorization.instructions"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

/// Page chrome shared by every appearance page: draft-only editing, a single top-right "Apply"
/// that appears only while the draft is dirty, re-entrancy protection while writing, and a
/// feedback bar that reports the real engine outcome.
struct AppearanceChromeModifier: ViewModifier {
    let busy: Bool
    let dirty: Bool
    let canApply: Bool
    let failure: String?
    let message: String?
    /// A failure alert is pending/presented on the host page:
    /// toolbar is hosted outside the content subtree the alert
    /// modifier blocks, so Discard/Apply/Reload must gate here —
    /// acting inside the presentation window would clear the
    /// failure or succeed, then the stale alert still pops.
    var alertPending: Bool = false
    let applyTitle: String
    let onApply: () -> Void
    let onDiscard: () -> Void
    let onReload: () -> Void

    func body(content: Content) -> some View {
        content
            .disabled(busy)
            .safeAreaInset(edge: .bottom) {
                if let text = failure ?? message {
                    Text(text)
                        .font(.callout)
                        .foregroundStyle((failure == nil ? StatusTone.positive : StatusTone.critical).foregroundColor)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(.regularMaterial)
                        .accessibilityIdentifier("appearance.feedback")
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if busy {
                        ProgressView()
                    } else if dirty {
                        Button(appearanceString("appearance.action.discard")) { onDiscard() }
                            .disabled(alertPending)
                            .accessibilityIdentifier("appearance.discard")
                        Button(applyTitle) { onApply() }
                            .disabled(!canApply || alertPending)
                            .accessibilityIdentifier("appearance.apply")
                    } else {
                        Button(appearanceString("appearance.action.reload"), systemImage: "arrow.clockwise") { onReload() }
                            .disabled(alertPending)
                            .accessibilityIdentifier("appearance.reload")
                    }
                }
            }
    }
}

extension View {
    func appearanceChrome(
        busy: Bool,
        dirty: Bool,
        canApply: Bool,
        failure: String?,
        message: String?,
        alertPending: Bool = false,
        applyTitle: String = appearanceString("appearance.action.apply"),
        onApply: @escaping () -> Void,
        onDiscard: @escaping () -> Void,
        onReload: @escaping () -> Void
    ) -> some View {
        modifier(
            AppearanceChromeModifier(
                busy: busy,
                dirty: dirty,
                canApply: canApply,
                failure: failure,
                message: message,
                alertPending: alertPending,
                applyTitle: applyTitle,
                onApply: onApply,
                onDiscard: onDiscard,
                onReload: onReload
            )
        )
    }
}

/// Renders engine-provided PNG bytes as a thumbnail without any placeholder substitution.
struct AppearanceThumbnail: View {
    let data: Data?
    var size: CGFloat = 56

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.quaternary))
        .accessibilityHidden(true)
    }
}

// MARK: - Import Helpers

/// Copies a picked file into a caller-owned directory so the security-scoped URL can be
/// released before the engine reads it. Rejects files above `limit` before copying.
func appearanceCopyPickedFile(
    _ result: Result<URL, Error>,
    into directory: URL,
    limit: Int
) throws -> URL {
    let source = try result.get()
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
    let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true else {
        throw AppearanceError.corruptFile(source.lastPathComponent)
    }
    let size = values.fileSize ?? 0
    guard size <= limit else {
        throw AppearanceError.sizeLimitExceeded(limit: limit, actual: size)
    }
    let fm = FileManager()
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let name = source.lastPathComponent.replacingOccurrences(of: "/", with: "-")
    let destination = directory.appendingPathComponent("\(UUID().uuidString)-\(name)")
    try fm.copyItem(at: source, to: destination)
    return destination
}

func appearanceCopyPickedFiles(
    _ result: Result<[URL], Error>,
    into directory: URL,
    limit: Int
) throws -> [URL] {
    let urls = try result.get()
    var copied: [URL] = []
    for url in urls {
        copied.append(try appearanceCopyPickedFile(.success(url), into: directory, limit: limit))
    }
    return copied
}

/// Reads a picked image file into memory under an explicit byte limit.
func appearanceReadPickedData(_ result: Result<URL, Error>, limit: Int) throws -> (name: String, data: Data) {
    let url = try result.get()
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: limit + 1) ?? Data()
    guard data.count <= limit else {
        throw AppearanceError.sizeLimitExceeded(limit: limit, actual: data.count)
    }
    return (url.lastPathComponent, data)
}
