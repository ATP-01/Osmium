// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

// MARK: - Local Grouping Strategies

/// Smart organize is implemented with the layout engine's real `group` action and these
/// local strategies only. No network provider, key, or model control is exposed because the
/// merged engine has no AI request path.
enum HomeLayoutGroupStrategy: String, CaseIterable, Identifiable, Sendable {
    case byInitial
    case byVendor
    case byKeyword

    var id: String { rawValue }

    var titleKey: String { "home_icons.group.strategy.\(rawValue)" }

    private static let keywordCatalog: [(name: String, keys: [String])] = [
        ("Social", ["wechat", "xin", "mqq", "telegram", "instagram", "tweetie", "weibo", "facebook", "whatsapp", "line", "snapchat", "reddit", "discord"]),
        ("Media", ["music", "video", "youtube", "aweme", "musically", "bilibili", "danmaku", "netflix", "spotify", "photos", "slideshow", "camera", "podcast", "cloudmusic", "qqmusic"]),
        ("Finance", ["alipay", "passbook", "wallet", "bank", "pay", "finance", "stock", "fund", "taobao", "jd", "pinduoduo"]),
        ("Travel", ["map", "maps", "amap", "autonavi", "baidu", "uber", "didi", "meituan", "airbnb", "trip", "ctrip"]),
        ("Tools", ["calculator", "clock", "timer", "weather", "notes", "calendar", "reminders", "documents", "shortcuts", "measure", "compass", "translate", "dictionary", "preferences", "safari", "chrome", "firefox", "mail"]),
        ("Apple", ["com.apple."])
    ]

    static func category(for bundleID: String) -> String {
        let lower = bundleID.lowercased()
        for entry in keywordCatalog where entry.keys.contains(where: { lower.contains($0) }) {
            return entry.name
        }
        return "Other"
    }

    func key(for app: HomeScreenApp) -> String {
        switch self {
        case .byInitial:
            let trimmed = app.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = trimmed.first else { return "#" }
            let scalar = String(first).uppercased()
            return scalar.first?.isLetter == true ? scalar : "#"
        case .byVendor:
            let parts = app.bundleID.split(separator: ".")
            return parts.count >= 2 ? String(parts[parts.count - 2]) : app.bundleID
        case .byKeyword:
            return Self.category(for: app.bundleID)
        }
    }
}

/// User-facing arrangement mode. Each case maps onto a real `LayoutActionKind`.
enum HomeLayoutMode: String, CaseIterable, Identifiable, Sendable {
    case sortAscending
    case sortDescending
    case dissolve
    case group

    var id: String { rawValue }

    var titleKey: String { "home_icons.mode.\(rawValue)" }

    var descending: Bool { self == .sortDescending }
}

// MARK: - Layout Draft

struct HomeLayoutDraft: Equatable {
    var selectedPages: Set<Int> = []
    var mode: HomeLayoutMode = .sortAscending
    var dissolveFolders: Bool = false
    var groupStrategy: HomeLayoutGroupStrategy = .byInitial
    var folders: [LayoutFolderPlan] = []
    var remainingLoose: [HomeScreenApp] = []
}

// MARK: - Layout Model

@MainActor
@Observable
final class HomeLayoutModel {
    private let services: AppearanceServices?

    private(set) var pages: [HomePageSummary] = []
    private(set) var snapshots: [LayoutSnapshot] = []
    private(set) var pool: [HomeScreenApp] = []
    private(set) var previewPages: [HomePageSummary] = []
    private(set) var busy = false
    private(set) var loaded = false
    private(set) var failure: String? {
        didSet { if failure != nil { failureToken &+= 1 } }
    }
    private(set) var failureToken = 0
    private(set) var message: String?
    private(set) var lastVerifiedDigest: String?
    /// Whether a pinned original-layout baseline exists. Restore-original
    /// stays disabled (and labelled) until the first layout write pins one.
    private(set) var hasOriginalBaseline = false
    private(set) var baseline = HomeLayoutDraft()
    /// Bumped by every draft edit that changes which apps are in scope, so a background pool
    /// read can never overwrite a newer draft.
    private var poolRequestID = 0

    var draft = HomeLayoutDraft()

    init(services: AppearanceServices?) {
        self.services = services
    }

    var authorized: Bool { services != nil }
    var dirty: Bool { draft != baseline }

    /// Identity of the current read scope, used by the view to refresh the pool non-blockingly.
    var poolScopeKey: String {
        let pages = draft.selectedPages.sorted().map(String.init).joined(separator: ",")
        return "\(pages)|\(draft.mode.rawValue)|\(draft.dissolveFolders)"
    }

    /// Local conservation check over the exact pool the engine will read.
    private var conservationDiff: (missing: [String: Int], extra: [String: Int])? {
        guard draft.mode == .group else { return nil }
        var before: [String: Int] = [:]
        for app in pool { before[app.bundleID, default: 0] += 1 }
        var after: [String: Int] = [:]
        for folder in draft.folders {
            for app in folder.apps { after[app.bundleID, default: 0] += 1 }
        }
        for app in draft.remainingLoose { after[app.bundleID, default: 0] += 1 }
        let diff = IconLayoutEngine.multisetDiff(before: before, after: after)
        guard !diff.missing.isEmpty || !diff.extra.isEmpty else { return nil }
        return diff
    }

    var conservationProblem: String? {
        guard let diff = conservationDiff else { return nil }
        return appearanceString("appearance.error.icon_multiset", diff.missing.count, diff.extra.count)
    }

    var selectionProblem: String? {
        draft.selectedPages.isEmpty ? appearanceString("appearance.error.empty_page_selection") : nil
    }

    var canApply: Bool {
        authorized && loaded && dirty && !busy && selectionProblem == nil && conservationProblem == nil
    }

    // MARK: Reads

    func load() async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        do {
            // Snapshots first: layout UI is gone, a scanPages
            // failure must not hide snapshot restore.
            let snaps = try await services.layout.listSnapshots()
            snapshots = snaps
            pages = (try? await services.layout.scanPages()) ?? pages
            hasOriginalBaseline = await services.layout.hasOriginalBaseline()
            loaded = true
            baseline = HomeLayoutDraft()
            draft = baseline
            invalidatePool()
        } catch {
            if !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }

    /// Re-reads the apps in scope from the device under the page's busy flag.
    func refreshPool() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        _ = await reloadPool()
    }

    /// Non-blocking refresh used by the view's `.task(id:)`. It never sets `busy`, so it can
    /// never make a real action silently skip, and it discards its result when the draft
    /// changed while the read was in flight.
    func refreshPoolQuietly() async {
        let token = poolRequestID
        guard let services else { return }
        let pages = draft.selectedPages.sorted()
        guard !pages.isEmpty else {
            if poolRequestID == token { pool = [] }
            return
        }
        let includeFolders = draft.mode == .dissolve || draft.dissolveFolders
        guard let apps = try? await services.layout.collectApps(on: pages, includeFolders: includeFolders) else {
            return
        }
        if poolRequestID == token { pool = apps }
    }

    /// Reads the exact app pool the engine will use. Returns `false` when the read failed so
    /// callers abort instead of planning against an empty scope.
    @discardableResult
    private func reloadPool() async -> Bool {
        guard let services else { return false }
        let pages = draft.selectedPages.sorted()
        guard !pages.isEmpty else {
            pool = []
            return true
        }
        let includeFolders = draft.mode == .dissolve || draft.dissolveFolders
        do {
            pool = try await services.layout.collectApps(on: pages, includeFolders: includeFolders)
            return true
        } catch {
            pool = []
            if !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
            return false
        }
    }

    /// Bumped by every draft edit that changes which apps are in scope.
    private func invalidatePool() {
        poolRequestID &+= 1
        pool = []
        previewPages = []
    }

    func generateGrouping() async {
        guard !busy else { return }
        guard services != nil else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        // Clear first so an identical repeat failure re-alerts
        // instead of coalescing into the previous value.
        failure = nil
        guard await reloadPool() else { return }
        guard selectionProblem == nil else {
            failure = selectionProblem
            return
        }
        var groups: [String: [HomeScreenApp]] = [:]
        var order: [String] = []
        for app in pool {
            let key = draft.groupStrategy.key(for: app)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(app)
        }
        previewPages = []
        draft.folders = order.sorted().map { key in
            LayoutFolderPlan(
                name: String(key.prefix(IconLayoutEngine.folderNameLimit)),
                apps: groups[key] ?? []
            )
        }
        draft.remainingLoose = []
        failure = nil
        message = appearanceString("home_icons.group.generated", draft.folders.count)
    }

    /// Non-mutating preview. Never writes the device, versions, or journals.
    func preview() async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        guard await reloadPool() else { return }
        if let problem = selectionProblem ?? conservationProblem {
            previewPages = []
            failure = problem
            return
        }
        do {
            let plan = try makePlan()
            previewPages = try await services.layout.previewPlan(plan)
            failure = nil
        } catch {
            previewPages = []
            if !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }

    // MARK: Draft Editing

    func togglePage(_ index: Int) {
        guard !busy else { return }
        message = nil
        if draft.selectedPages.contains(index) {
            draft.selectedPages.remove(index)
        } else {
            draft.selectedPages.insert(index)
        }
        draft.folders = []
        draft.remainingLoose = []
        invalidatePool()
    }

    /// Changing the arrangement mode changes which apps the engine will read, so the pool is
    /// re-read from the device before any plan is built.
    func setMode(_ mode: HomeLayoutMode) {
        guard !busy else { return }
        message = nil
        guard draft.mode != mode else { return }
        draft.mode = mode
        draft.folders = []
        draft.remainingLoose = []
        invalidatePool()
    }

    func setDissolveFolders(_ value: Bool) {
        guard !busy else { return }
        message = nil
        guard draft.dissolveFolders != value else { return }
        draft.dissolveFolders = value
        draft.folders = []
        draft.remainingLoose = []
        invalidatePool()
    }

    /// Changing the grouping strategy invalidates any folders generated
    /// under the old strategy and any preview built from them.
    func setGroupStrategy(_ strategy: HomeLayoutGroupStrategy) {
        guard !busy else { return }
        message = nil
        guard draft.groupStrategy != strategy else { return }
        draft.groupStrategy = strategy
        draft.folders = []
        draft.remainingLoose = []
        previewPages = []
    }

    func addFolder(name: String) {
        guard !busy else { return }
        message = nil
        previewPages = []
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(IconLayoutEngine.folderNameLimit))
        draft.folders.append(LayoutFolderPlan(name: trimmed.isEmpty ? "Folder" : trimmed, apps: []))
    }

    func removeFolder(_ id: UUID) {
        guard !busy else { return }
        message = nil
        guard let index = draft.folders.firstIndex(where: { $0.id == id }) else { return }
        draft.remainingLoose.append(contentsOf: draft.folders[index].apps)
        draft.folders.remove(at: index)
        previewPages = []
    }

    func moveAppToLoose(folderID: UUID, appID: String) {
        guard !busy else { return }
        message = nil
        guard let index = draft.folders.firstIndex(where: { $0.id == folderID }),
              let appIndex = draft.folders[index].apps.firstIndex(where: { $0.bundleID == appID }) else { return }
        let app = draft.folders[index].apps.remove(at: appIndex)
        draft.remainingLoose.append(app)
        previewPages = []
    }

    func moveLooseApp(_ app: HomeScreenApp, toFolder folderID: UUID) {
        guard !busy else { return }
        message = nil
        guard let looseIndex = draft.remainingLoose.firstIndex(where: { $0.bundleID == app.bundleID }),
              let folderIndex = draft.folders.firstIndex(where: { $0.id == folderID }) else { return }
        draft.remainingLoose.remove(at: looseIndex)
        draft.folders[folderIndex].apps.append(app)
        previewPages = []
    }

    func discard() {
        guard !busy else { return }
        draft = baseline
        invalidatePool()
        failure = nil
        message = nil
    }

    // MARK: Device Writes

    func apply() async {
        guard !busy, dirty else { return }
        guard let services else {
        
            failure = appearanceString("appearance.authorization.required")
            return
        }

        guard canApply else {
            if let problem = selectionProblem ?? conservationProblem { failure = problem }
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        guard await reloadPool() else { return }
        if let problem = selectionProblem ?? conservationProblem {
            failure = problem
            return
        }
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            let plan = try makePlan()
            let receipt = try await services.layout.applyPlan(plan)
            let reread = try await services.rereadSpringBoardIconStateDigest()
            guard reread == receipt.verifiedIconStateSHA256 else {
                throw AppearanceVerifyFailure.layoutDigestMismatch
            }
            lastVerifiedDigest = reread
            baseline = HomeLayoutDraft()
            draft = baseline
            pendingMessage = appearanceString(
                "home_icons.applied",
                receipt.pageCount,
                receipt.appCount,
                receipt.widgetCount
            )
        } catch is CancellationError {
            // The draft is intentionally left untouched so the user can retry or discard it.
            wasCancelled = true
        } catch {
            // The draft is intentionally left untouched so the user can retry or discard it.
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            invalidatePool()
            message = pendingMessage
        }
    }

    func saveSnapshot(name: String) async {
        guard !busy, let services else { return }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            let snapshot = try await services.layout.saveSnapshot(name: name)
            let list = try await services.layout.listSnapshots()
            guard list.contains(where: { $0.id == snapshot.id }) else {
                throw AppearanceVerifyFailure.snapshotMissing
            }
            pendingMessage = appearanceString("home_icons.snapshot.saved", snapshot.name)
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    func restoreSnapshot(_ id: UUID) async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            let receipt = try await services.layout.restoreSnapshot(id)
            let reread = try await services.rereadSpringBoardIconStateDigest()
            guard reread == receipt.verifiedIconStateSHA256 else {
                throw AppearanceVerifyFailure.layoutDigestMismatch
            }
            lastVerifiedDigest = reread
            baseline = HomeLayoutDraft()
            draft = baseline
            pendingMessage = appearanceString("home_icons.snapshot.restored")
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            invalidatePool()
            message = pendingMessage
        }
    }

    func deleteSnapshot(_ id: UUID) async {
        guard !busy, let services else { return }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            try await services.layout.deleteSnapshot(id)
            let list = try await services.layout.listSnapshots()
            guard !list.contains(where: { $0.id == id }) else {
                throw AppearanceVerifyFailure.snapshotStillPresent
            }
            pendingMessage = appearanceString("home_icons.snapshot.deleted")
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            message = pendingMessage
        }
    }

    func restoreOriginal() async {
        guard !busy else { return }
        guard let services else {
            failure = appearanceString("appearance.authorization.required")
            return
        }
        busy = true
        defer { busy = false }
        failure = nil
        message = nil
        var pendingMessage: String?
        var pendingFailure: String?
        // Cancellation is neither failure nor success: it must not
        // alert, and must not run the success branch either.
        var wasCancelled = false
        do {
            let receipt = try await services.layout.restoreOriginal()
            let reread = try await services.rereadSpringBoardIconStateDigest()
            guard reread == receipt.verifiedIconStateSHA256 else {
                throw AppearanceVerifyFailure.layoutDigestMismatch
            }
            lastVerifiedDigest = reread
            baseline = HomeLayoutDraft()
            draft = baseline
            pendingMessage = appearanceString("home_icons.restored_original")
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            pendingFailure = appearanceErrorText(error)
        }
        await reloadAfterWrite(suppressFailure: wasCancelled || pendingFailure != nil)
        if let pendingFailure {
            failure = pendingFailure
            message = nil
        } else if !wasCancelled {
            invalidatePool()
            message = pendingMessage
        }
    }

    /// Re-reads the live pages and snapshot index. A reload failure never hides the outcome of
    /// the device write that preceded it.
    private func reloadAfterWrite(suppressFailure: Bool = false) async {
        guard let services else { return }
        do {
            snapshots = try await services.layout.listSnapshots()
            pages = (try? await services.layout.scanPages()) ?? pages
            hasOriginalBaseline = await services.layout.hasOriginalBaseline()
            loaded = true
        } catch {
            if !suppressFailure, failure == nil, !(error is CancellationError) {
                failure = appearanceErrorText(error)
            }
        }
    }

    // MARK: Plan Construction

    private func makePlan() throws -> LayoutPlan {
        let pages = draft.selectedPages.sorted()
        guard !pages.isEmpty else { throw AppearanceError.emptyPageSelection }
        if let diff = conservationDiff {
            throw AppearanceError.iconMultisetMismatch(missing: diff.missing, extra: diff.extra)
        }
        switch draft.mode {
        case .sortAscending, .sortDescending:
            return LayoutPlan(
                action: .sort,
                descending: draft.mode.descending,
                dissolveFolders: draft.dissolveFolders,
                selectedPages: pages,
                remainingLoose: pool,
                summaryText: draft.mode.descending ? "Sort apps (Z -> A)" : "Sort apps (A -> Z)"
            )
        case .dissolve:
            return LayoutPlan(
                action: .dissolve,
                dissolveFolders: true,
                selectedPages: pages,
                remainingLoose: pool,
                summaryText: "Dissolve all folders on selected pages"
            )
        case .group:
            return LayoutPlan(
                action: .group,
                dissolveFolders: draft.dissolveFolders,
                selectedPages: pages,
                folders: draft.folders,
                remainingLoose: draft.remainingLoose,
                summaryText: "Group apps into folders"
            )
        }
    }
}
