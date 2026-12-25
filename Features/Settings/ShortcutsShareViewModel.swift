import Foundation
import Observation

public enum ShortcutsFileAction: String, CaseIterable, Identifiable, Sendable {
    case list
    case get
    case save
    case newFolder
    case copy
    case move
    case rename
    case delete

    public var id: String { rawValue }
    public var titleKey: String { "shortcuts.file_action.\(rawValue)" }

    public var primaryLabelKey: String {
        switch self {
        case .list, .newFolder: return "shortcuts.field.folder"
        case .get, .rename, .delete: return "shortcuts.field.item"
        case .save: return "shortcuts.field.local_file"
        case .copy, .move: return "shortcuts.field.source"
        }
    }

    public var showsSecondaryPath: Bool {
        switch self {
        case .save, .copy, .move: return true
        default: return false
        }
    }

    public var showsName: Bool {
        switch self {
        case .save, .newFolder, .rename: return true
        default: return false
        }
    }

    public var showsReplace: Bool { self == .save }
    public var isDestructive: Bool { self == .delete }
}

@MainActor
@Observable
public final class ShortcutsShareViewModel {
    private let policyStore: any IntentPolicyStore
    private let dispatcher: IntentDispatcher
    private let inboxes: [ImportInbox]
    private let shareQueue: ConnectivityShareQueue
    private let documentsRootURL: URL
    private var attachmentImportTask: Task<Void, Never>?

    public private(set) var storedPolicy = IntentAuthorizationPolicy.defaultRestricted
    public var draftPolicy = IntentAuthorizationPolicy.defaultRestricted {
        didSet { didVerifyLastApply = false }
    }
    public private(set) var isApplying = false
    public private(set) var applyError: String?
    public private(set) var didVerifyLastApply = false

    public private(set) var isRunningAction = false
    public private(set) var actionMessage: String?
    public private(set) var actionError: String?
    public var selectedFileAction = ShortcutsFileAction.list
    public var actionPrimaryPath: String
    public var actionSecondaryPath: String
    public var actionName = ""
    public var replaceExisting = false

    public private(set) var backendAvailability = IntentBackendAvailability(
        appMaintenance: false, badges: false, springBoardRefresh: false
    )

    public private(set) var entries: [ImportInboxEntry] = []
    public private(set) var isRefreshingInbox = false
    public private(set) var inboxMessage: String?
    public private(set) var inboxError: String?

    public init(
        policyStore: any IntentPolicyStore,
        dispatcher: IntentDispatcher,
        inboxes: [ImportInbox],
        documentsRootURL: URL
    ) {
        self.policyStore = policyStore
        self.dispatcher = dispatcher
        self.inboxes = inboxes
        self.shareQueue = ConnectivityShareQueue(inboxes: inboxes)
        self.documentsRootURL = documentsRootURL
        self.actionPrimaryPath = documentsRootURL.path
        self.actionSecondaryPath = documentsRootURL.path
    }

    /// False when no shared container exists: the inbox UI is gated with
    /// an explanation instead of offering actions that always fail.
    public var isInboxAvailable: Bool { !inboxes.isEmpty }

    public var hasModifiedDraft: Bool { draftPolicy != storedPolicy }
    public var canApply: Bool { hasModifiedDraft && !isApplying }
    public var isImportingAttachment: Bool { attachmentImportTask != nil }

    public func load() async {
        backendAvailability = await dispatcher.backendAvailability()
        let current = await policyStore.currentPolicy()
        let shouldRestoreDraft = draftPolicy == storedPolicy
        storedPolicy = current
        if shouldRestoreDraft { draftPolicy = current }
        // Never let the draft authorize a backend that does not exist;
        // the toggles are disabled with an explanation in the view.
        if !backendAvailability.badges { draftPolicy.allowBadgeControl = false }
        if !backendAvailability.springBoardRefresh { draftPolicy.allowSpringBoardRefresh = false }
        applyError = nil
        didVerifyLastApply = false
        await refreshInbox()
    }

    public func discardDraft() {
        guard !isApplying else { return }
        draftPolicy = storedPolicy
        applyError = nil
        didVerifyLastApply = false
    }

    public func apply() async {
        guard canApply else { return }
        isApplying = true
        applyError = nil
        didVerifyLastApply = false
        defer { isApplying = false }

        let target = draftPolicy
        await policyStore.updatePolicy(target)
        let reread = await policyStore.currentPolicy()
        guard reread == target else {
            storedPolicy = reread
            applyError = NSLocalizedString("shortcuts.error.policy_mismatch", comment: "")
            return
        }
        storedPolicy = reread
        draftPolicy = reread
        didVerifyLastApply = true
    }

    public func runDocumentsReadCheck() async {
        await runIntent(.listFolder(path: documentsRootURL.path))
    }

    public func runSelectedFileAction() async {
        let primary = actionPrimaryPath
        let secondary = actionSecondaryPath
        let name = actionName
        switch selectedFileAction {
        case .list:
            await runIntent(.listFolder(path: primary))
        case .get:
            await runIntent(.getFile(path: primary))
        case .save:
            await runIntent(.saveFile(
                localFilePath: primary,
                folderPath: secondary,
                name: name,
                replace: replaceExisting
            ))
        case .newFolder:
            await runIntent(.newFolder(folderPath: primary, name: name))
        case .copy:
            await runIntent(.copy(sourcePath: primary, destinationFolder: secondary))
        case .move:
            await runIntent(.move(sourcePath: primary, destinationFolder: secondary))
        case .rename:
            await runIntent(.rename(path: primary, newName: name))
        case .delete:
            await runIntent(.delete(path: primary))
        }
    }

    private func runIntent(_ action: IntentAction) async {
        guard !isRunningAction else { return }
        isRunningAction = true
        defer { isRunningAction = false }
        actionMessage = nil
        actionError = nil
        do {
            let result = try await dispatcher.dispatch(action: action)
            try await verifyIntent(action, result: result)
            if case .listFolder = action {
                actionMessage = String(
                    format: NSLocalizedString("shortcuts.action.read_verified", comment: ""),
                    result.paths.count
                )
            } else if let path = result.path {
                actionMessage = String(
                    format: NSLocalizedString("shortcuts.action.completed_with_path", comment: ""),
                    path
                )
            } else {
                actionMessage = NSLocalizedString("shortcuts.action.completed", comment: "")
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func verifyIntent(_ action: IntentAction, result: IntentDispatchResult) async throws {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            func requirePath(_ path: String?, exists expected: Bool, directory: Bool? = nil) throws {
                guard let path else {
                    throw IntentDispatchError.executionFailed(
                        NSLocalizedString("shortcuts.error.verification_path_missing", comment: "")
                    )
                }
                var isDirectory: ObjCBool = false
                let found = fm.fileExists(atPath: path, isDirectory: &isDirectory)
                var valid = found == expected
                if expected, let directory {
                    valid = valid && isDirectory.boolValue == directory
                }
                guard valid else {
                    throw IntentDispatchError.executionFailed(String(
                        format: NSLocalizedString("shortcuts.error.verification_failed", comment: ""),
                        path
                    ))
                }
            }
            func requireSameContents(_ expected: String, _ actual: String?) throws {
                guard let actual, fm.contentsEqual(atPath: expected, andPath: actual) else {
                    throw IntentDispatchError.executionFailed(String(
                        format: NSLocalizedString("shortcuts.error.verification_failed", comment: ""),
                        actual ?? expected
                    ))
                }
            }
            switch action {
            case .listFolder:
                return
            case .getFile(let sourcePath):
                try requirePath(result.path, exists: true, directory: false)
                try requireSameContents(sourcePath, result.path)
            case .saveFile(let localFilePath, _, _, _):
                try requirePath(result.path, exists: true, directory: false)
                try requireSameContents(localFilePath, result.path)
            case .copy(let sourcePath, _):
                try requirePath(result.path, exists: true)
                try requireSameContents(sourcePath, result.path)
            case .move(let sourcePath, _):
                try requirePath(result.path, exists: true)
                try requirePath(sourcePath, exists: false)
            case .rename(let path, _):
                try requirePath(result.path, exists: true)
                try requirePath(path, exists: false)
            case .newFolder:
                try requirePath(result.path, exists: true, directory: true)
            case .delete(let path):
                try requirePath(path, exists: false)
            default:
                return
            }
        }.value
    }

    public func startAttachmentImport(from url: URL) {
        guard attachmentImportTask == nil else { return }
        attachmentImportTask = Task { @MainActor in
            await self.importAttachment(from: url)
            self.attachmentImportTask = nil
        }
    }

    public func cancelAttachmentImport() {
        attachmentImportTask?.cancel()
    }

    public func noteInboxImportError(_ error: Error) {
        inboxMessage = nil
        inboxError = error.localizedDescription
    }

    public func importAttachment(from url: URL) async {
        guard !isRunningAction && !isRefreshingInbox else { return }
        isRunningAction = true
        defer { isRunningAction = false }
        inboxMessage = nil
        inboxError = nil
        do {
            let result = try await shareQueue.enqueue(fileURL: url)
            guard await refreshInbox() else { return }
            inboxMessage = String(
                format: NSLocalizedString(
                    result.isDuplicate ? "shortcuts.inbox.duplicate" : "shortcuts.inbox.enqueued",
                    comment: ""
                ),
                result.item.entry.name
            )
        } catch {
            inboxError = error.localizedDescription
        }
    }

    @discardableResult
    public func refreshInbox() async -> Bool {
        guard !isRefreshingInbox else { return false }
        isRefreshingInbox = true
        defer { isRefreshingInbox = false }
        inboxMessage = nil
        inboxError = nil
        var loaded: [ImportInboxEntry] = []
        var failures: [String] = []
        if inboxes.isEmpty {
            failures.append(ImportInboxError.noAccessibleContainer.localizedDescription)
        }
        for inbox in inboxes {
            do {
                let found = try await Task.detached(priority: .userInitiated) {
                    try inbox.entries()
                }.value
                loaded.append(contentsOf: found)
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        entries = loaded.sorted { $0.created > $1.created }
        if !failures.isEmpty {
            inboxError = failures.joined(separator: "\n")
        }
        return failures.isEmpty
    }

    public func verify(_ entry: ImportInboxEntry) async {
        guard !isRunningAction else { return }
        isRunningAction = true
        defer { isRunningAction = false }
        inboxMessage = nil
        inboxError = nil
        do {
            let inbox = try inbox(for: entry.kind)
            switch entry.kind {
            case .wallpaperArchive, .inspectorArchive:
                try await Task.detached(priority: .userInitiated) {
                    let directory = FileManager.default.temporaryDirectory
                        .appendingPathComponent("OsmiumInboxVerify-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: directory) }
                    try inbox.stageArchive(entry, to: directory.appendingPathComponent("payload.zip"))
                }.value
            case .mobileGestaltPlist, .theme, .configMigration:
                _ = try await Task.detached(priority: .userInitiated) {
                    try inbox.read(entry)
                }.value
            }
            inboxMessage = String(
                format: NSLocalizedString("shortcuts.inbox.verified", comment: ""),
                entry.name
            )
        } catch {
            inboxError = error.localizedDescription
        }
    }

    public func remove(_ entry: ImportInboxEntry) async {
        guard !isRunningAction && !isRefreshingInbox else { return }
        isRunningAction = true
        defer { isRunningAction = false }
        inboxMessage = nil
        inboxError = nil
        do {
            let inbox = try inbox(for: entry.kind)
            try await Task.detached(priority: .userInitiated) {
                try inbox.acknowledge(entry)
            }.value
            guard await refreshInbox() else { return }
            inboxMessage = String(
                format: NSLocalizedString("shortcuts.inbox.removed", comment: ""),
                entry.name
            )
        } catch {
            inboxError = error.localizedDescription
        }
    }

    private func inbox(for kind: ImportAttachmentKind) throws -> ImportInbox {
        guard let match = inboxes.first(where: { $0.kind == kind }) else {
            throw ImportInboxError.noAccessibleContainer
        }
        return match
    }
}
