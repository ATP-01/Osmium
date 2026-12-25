import Foundation
import Observation

/// One on-screen row of the hex viewer.
public struct HexRow: Identifiable, Sendable, Equatable {
    public let id: UInt64
    public let offset: UInt64
    public let bytes: [UInt8]
    public let originalBytes: [UInt8]

    public init(id: UInt64, offset: UInt64, bytes: [UInt8], originalBytes: [UInt8]) {
        self.id = id
        self.offset = offset
        self.bytes = bytes
        self.originalBytes = originalBytes
    }

    public var changedMask: [Bool] {
        zip(bytes, originalBytes).map { $0 != $1 }
    }

    public var isChanged: Bool {
        bytes != originalBytes
    }

    /// ASCII rendering with non-printable bytes shown as a middle dot.
    public var ascii: String {
        String(bytes.map { byte -> Character in
            (byte >= 0x20 && byte < 0x7F) ? Character(UnicodeScalar(byte)) : "·"
        })
    }
}

/// hex viewer/editor.
///
/// Read-only by default; editing is explicit and stages fixed-length overwrites only.
/// Apply runs `BytePatch`, which writes in place on the same inode, verifies every run by
/// readback and rolls back on failure.
@MainActor
@Observable
public final class HexEditorModel {
    public static let minBytesPerRow = 4
    public static let maxBytesPerRow = 32
    public static let rowPresets = [8, 16]
    public static let rowsPerPage = 32

    public let target: EditorFileTarget

    public private(set) var isLoading = false
    public private(set) var loadFailure: String?
    public private(set) var session: HexDocumentSession?
    public private(set) var fileSize: UInt64 = 0
    public private(set) var rows: [HexRow] = []
    public private(set) var pageIndex: UInt64 = 0
    public private(set) var pendingEditCount = 0
    public private(set) var isEditingEnabled = false

    public var bytesPerRow: Int = 16
    public var searchText = ""
    public var searchIsHex = true
    public private(set) var lastSearchOffset: UInt64?
    public private(set) var searchMessage: String?
    /// Jump feedback lives beside the jump field, not in the search section.
    public private(set) var jumpMessage: String?
    /// A failed page refresh is surfaced instead of silently leaving stale rows.
    public private(set) var refreshFailure: String?
    public private(set) var patchMessage: String?

    public let controller = EditorDraftController()

    private let services: EditorEngineServices

    public init(target: EditorFileTarget, services: EditorEngineServices) {
        self.target = target
        self.services = services
    }

    public var bytesPerPage: UInt64 { UInt64(bytesPerRow * Self.rowsPerPage) }

    public var pageCount: UInt64 {
        guard fileSize > 0 else { return 1 }
        return (fileSize + bytesPerPage - 1) / bytesPerPage
    }

    public var pageStartOffset: UInt64 { pageIndex * bytesPerPage }

    public var isReadOnly: Bool { !isEditingEnabled }

    public func load() async {
        isLoading = true
        loadFailure = nil
        defer { isLoading = false }
        do {
            let created = try HexDocumentSession(url: target.url, patcher: services.bytePatch)
            session = created
            fileSize = await created.fileSize()
            pageIndex = 0
            pendingEditCount = await created.pendingEditCount()
            isEditingEnabled = false
            lastSearchOffset = nil
            searchMessage = nil
            jumpMessage = nil
            refreshFailure = nil
            patchMessage = nil
            controller.reset()
            controller.markBaseline()
            try await refreshPage()
        } catch {
            session = nil
            rows = []
            loadFailure = editorErrorText(error)
        }
    }

    public func setBytesPerRow(_ value: Int) {
        let clamped = min(Self.maxBytesPerRow, max(Self.minBytesPerRow, value))
        guard clamped != bytesPerRow else { return }
        bytesPerRow = clamped
        pageIndex = 0
        Task { [weak self] in await self?.refreshPageSurfacingError() }
    }

    public func goToPage(_ index: UInt64) {
        let clamped = min(max(0, index), max(0, pageCount - 1))
        guard clamped != pageIndex else { return }
        pageIndex = clamped
        Task { [weak self] in await self?.refreshPageSurfacingError() }
    }

    public func jump(toOffset text: String) {
        guard let offset = BytePatch.parseOffset(text) else {
            jumpMessage = String(
                format: NSLocalizedString("editor.hex.jump.invalid", comment: ""),
                text
            )
            return
        }
        guard fileSize > 0, offset < fileSize else {
            jumpMessage = String(
                format: NSLocalizedString("editor.hex.jump.out_of_range", comment: ""),
                offset
            )
            return
        }
        pageIndex = offset / bytesPerPage
        jumpMessage = String(format: NSLocalizedString("editor.hex.jump.done", comment: ""), offset)
        Task { [weak self] in await self?.refreshPageSurfacingError() }
    }

    /// Refresh for fire-and-forget callers: failures land in `refreshFailure`
    /// instead of being swallowed by `try?`.
    func refreshPageSurfacingError() async {
        do {
            try await refreshPage()
        } catch {
            refreshFailure = editorErrorText(error)
        }
    }

    public func refreshPage() async throws {
        guard let session else { return }
        let start = pageStartOffset
        let end = min(fileSize, start + bytesPerPage)
        var built: [HexRow] = []

        if end > start {
            let length = Int(end - start)
            let window = try await session.readWindow(offset: start, length: length)
            var rowOffset = start
            while rowOffset < end {
                let count = Int(min(UInt64(bytesPerRow), end - rowOffset))
                let delta = Int(rowOffset - start)
                guard delta >= 0, delta + count <= window.effective.count else { break }
                built.append(
                    HexRow(
                        id: rowOffset,
                        offset: rowOffset,
                        bytes: Array(window.effective[delta..<(delta + count)]),
                        originalBytes: Array(window.original[delta..<(delta + count)])
                    )
                )
                rowOffset += UInt64(count)
            }
        }

        rows = built
        refreshFailure = nil
        pendingEditCount = await session.pendingEditCount()
        controller.updateExternalDirty(pendingEditCount > 0)
    }

    /// Stages an equal-length overwrite. `hexInput` must contain exactly `byteCount` bytes;
    /// anything else is rejected before it reaches the session.
    public func stageOverwrite(offset: UInt64, hexInput: String, byteCount: Int) async -> String? {
        guard !controller.isApplying else {
            return NSLocalizedString("editor.commit.in_progress", comment: "")
        }
        guard isEditingEnabled else {
            return NSLocalizedString("editor.hex.readonly", comment: "")
        }
        guard let session else { return NSLocalizedString("editor.hex.not_loaded", comment: "") }
        do {
            try await session.stageByteOverwrite(at: offset, hexInput: hexInput, byteCount: byteCount)
            patchMessage = nil
            try await refreshPage()
            return nil
        } catch {
            let message = editorErrorText(error)
            patchMessage = message
            return message
        }
    }

    public func enableEditing() {
        guard session != nil, !controller.isApplying else { return }
        isEditingEnabled = true
    }

    public func disableEditing() async {
        guard let session, !controller.isApplying, !controller.isDirty else { return }
        await session.discardEdits()
        isEditingEnabled = false
        controller.failureMessage = nil
        controller.successMessage = nil
        controller.markBaseline()
        await refreshPageSurfacingError()
    }

    public func discard() async {
        guard let session, !controller.isApplying else { return }
        await session.discardEdits()
        controller.failureMessage = nil
        controller.successMessage = nil
        controller.markBaseline()
        await refreshPageSurfacingError()
    }

    public func apply() async {
        guard controller.canApply, let session else { return }
        let expectedSize = fileSize

        await controller.commit({
            let receipt = try await PrivilegedDirectoryAccess.withAncestorLease(
                forFileAt: target.url,
                isInsideDocuments: target.isInsideDocuments
            ) {
                try await session.save(
                    context: target.writeContext(note: "Hex fixed-length byte patch"),
                    journalBridge: services.journalBridge
                )
            }
            return receipt.commitReceipt
        }, reopen: { [weak self] in
            guard let self else { return }
            // Reopen from disk and confirm the committed file kept its length.
            let reopened = try HexDocumentSession(url: target.url, patcher: services.bytePatch)
            let verifiedSize = await reopened.fileSize()
            guard verifiedSize == expectedSize else {
                throw EditorError.verificationFailed("The patched file changed size on reopen.")
            }
            self.session = reopened
            self.fileSize = verifiedSize
            try await self.refreshPage()
        })
    }

    /// Without an explicit offset a search run starts from the beginning;
    /// "next" passes `lastSearchOffset + 1` explicitly.
    public func search(from offset: UInt64? = nil) async {
        guard let session else { return }
        let start = offset ?? 0
        let needle: Data
        if searchIsHex {
            guard let parsed = BytePatch.parseHex(searchText), !parsed.isEmpty else {
                searchMessage = NSLocalizedString("editor.hex.search.invalid_hex", comment: "")
                return
            }
            needle = parsed
        } else {
            let data = Data(searchText.utf8)
            guard !data.isEmpty else {
                searchMessage = NSLocalizedString("editor.hex.search.empty", comment: "")
                return
            }
            needle = data
        }
        do {
            let result = try await session.search(needle: needle, from: start)
            if let found = result.foundOffset {
                lastSearchOffset = found
                searchMessage = String(format: NSLocalizedString("editor.hex.search.found", comment: ""), found)
                pageIndex = found / bytesPerPage
                try await refreshPage()
            } else {
                searchMessage = NSLocalizedString("editor.hex.search.none", comment: "")
            }
        } catch {
            searchMessage = editorErrorText(error)
        }
    }

    public func resetSearch() {
        lastSearchOffset = nil
        searchMessage = nil
    }

    /// Changed ranges that Apply would write, from the real staged plan.
    public func pendingPlan() async -> BytePatchPlan? {
        guard let session else { return nil }
        let plan = await session.buildPatchPlan()
        return plan.runs.isEmpty ? nil : plan
    }

    public func close() async {
        await session?.discardEdits()
        session = nil
    }
}

public extension EditorDraftController {
    /// Lets an engine that stages edits outside the controller (the hex session) drive the
    /// dirty state without pretending a commit happened.
    func updateExternalDirty(_ dirty: Bool) {
        if dirty {
            markDraftChanged()
        } else if isDirty {
            markBaseline()
        }
    }
}
