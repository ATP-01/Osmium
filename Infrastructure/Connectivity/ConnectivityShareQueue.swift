// SPDX-License-Identifier: GPL-3.0-only
// Real share / open queue for E4. Files enter through the sealed cross-process inbox,
// so size limits, format validation and SHA-256 deduplication are enforced by the same
// engine the share extension uses. Nothing is written to a device target from here.

import Foundation

public enum ConnectivityShareError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedKind(String)
    case noInboxForKind(ImportAttachmentKind)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .unsupportedKind(let name):
            return "No share inbox accepts \"\(name)\". Supported: plist, tendies, zip, wqtheme, json."
        case .noInboxForKind(let kind):
            return "No accessible shared container inbox is configured for \(kind.rawValue)."
        case .cancelled:
            return "The share import was cancelled."
        }
    }
}

public actor ConnectivityShareQueue {
    public struct Item: Sendable, Hashable, Identifiable {
        public let inbox: ImportInbox
        public let entry: ImportInboxEntry

        public var id: UUID { entry.id }

        /// Human-readable origin: inbox namespace plus its directory leaf, never a full path.
        public var source: String {
            "\(inbox.namespace) · \((inbox.directory.path as NSString).lastPathComponent)"
        }

        public init(inbox: ImportInbox, entry: ImportInboxEntry) {
            self.inbox = inbox
            self.entry = entry
        }
    }

    public struct EnqueueResult: Sendable, Hashable {
        public let item: Item
        public let isDuplicate: Bool

        public init(item: Item, isDuplicate: Bool) {
            self.item = item
            self.isDuplicate = isDuplicate
        }
    }

    public struct VerifiedPayload: Sendable, Hashable {
        public let byteCount: Int
        public let sha256: String
        public let stagedArchivePath: String?

        public init(byteCount: Int, sha256: String, stagedArchivePath: String? = nil) {
            self.byteCount = byteCount
            self.sha256 = sha256
            self.stagedArchivePath = stagedArchivePath
        }
    }

    private let inboxes: [ImportInbox]

    public init(inboxes: [ImportInbox]) {
        self.inboxes = inboxes
    }

    public var isAvailable: Bool { !inboxes.isEmpty }

    public func inbox(for kind: ImportAttachmentKind) throws -> ImportInbox {
        guard let match = inboxes.first(where: { $0.kind == kind }) else {
            throw ConnectivityShareError.noInboxForKind(kind)
        }
        return match
    }

    /// Sealed, deduplicated snapshot across every configured container.
    public func snapshot() async throws -> [Item] {
        guard !inboxes.isEmpty else {
            throw ImportInboxError.noAccessibleContainer
        }
        let items = try await Task.detached(priority: .userInitiated) { [inboxes] in
            try ImportQueue.snapshot(in: inboxes)
        }.value
        return items.map { Item(inbox: $0.inbox, entry: $0.entry) }
    }

    /// Validates, seals and publishes one picked file. Cancellation is honoured before
    /// and during the transfer; a duplicate payload returns the existing sealed entry.
    public func enqueue(fileURL: URL, name: String? = nil) async throws -> EnqueueResult {
        try Task.checkCancellation()
        let displayName = name ?? fileURL.lastPathComponent
        guard let kind = ImportAttachmentKind.inferKind(forFilename: displayName) else {
            throw ConnectivityShareError.unsupportedKind(displayName)
        }
        let target = try inbox(for: kind)

        let existingIDs = Set(
            (try? await runCancellable { try target.entries() })?.map(\.id) ?? []
        )

        let entry: ImportInboxEntry
        if kind == .wallpaperArchive || kind == .inspectorArchive {
            entry = try await runCancellable {
                try target.enqueueArchive(at: fileURL, name: displayName)
            }
        } else {
            let data = try await runCancellable {
                try ImportInbox.readDocument(at: fileURL, kind: kind)
            }
            try Task.checkCancellation()
            entry = try await runCancellable {
                try target.enqueue(data, name: displayName)
            }
        }

        return EnqueueResult(
            item: Item(inbox: target, entry: entry),
            isDuplicate: existingIDs.contains(entry.id)
        )
    }

    /// Reads and re-verifies a sealed entry: byte count, format and SHA-256.
    public func verify(_ item: Item) async throws -> VerifiedPayload {
        let entry = item.entry
        switch entry.kind {
        case .wallpaperArchive, .inspectorArchive:
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("OsmiumInboxVerify-\(UUID().uuidString)", isDirectory: true)
            return try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let destination = directory.appendingPathComponent("payload.archive", isDirectory: false)
                try item.inbox.stageArchive(entry, to: destination)
                let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? entry.byteCount
                return VerifiedPayload(
                    byteCount: size,
                    sha256: entry.sha256,
                    stagedArchivePath: destination.path
                )
            }.value
        case .mobileGestaltPlist, .theme, .configMigration:
            let data = try await Task.detached(priority: .userInitiated) {
                try item.inbox.read(entry)
            }.value
            return VerifiedPayload(
                byteCount: data.count,
                sha256: ImportInbox.sha256Hex(data)
            )
        }
    }

    /// Removes a sealed entry after a successful import or an explicit discard.
    public func acknowledge(_ item: Item) async throws {
        try await Task.detached(priority: .userInitiated) {
            try item.inbox.acknowledge(item.entry)
        }.value
    }

    /// Quarantines a permanently invalid entry; retryable failures keep the entry in place.
    @discardableResult
    public func quarantine(_ item: Item, after error: Error) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            item.inbox.reject(item.entry, after: error)
        }.value
    }

    public func quarantine(_ item: Item) async {
        await Task.detached(priority: .userInitiated) {
            item.inbox.reject(item.entry)
        }.value
    }

    private func runCancellable<Value: Sendable>(
        _ operation: @Sendable @escaping () throws -> Value
    ) async throws -> Value {
        let task = Task.detached(priority: .userInitiated) {
            try operation()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
