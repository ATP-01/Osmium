// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from WQ Files (WQShortcuts.m/.swift) and Facet (BadgeIntents.swift / FacetWidgets.swift).

import Darwin
import Foundation

// MARK: - Policy Stores

public actor InMemoryIntentPolicyStore: IntentPolicyStore {
    private var policy: IntentAuthorizationPolicy

    public init(policy: IntentAuthorizationPolicy = .defaultRestricted) {
        self.policy = policy
    }

    public func currentPolicy() -> IntentAuthorizationPolicy {
        policy
    }

    public func updatePolicy(_ policy: IntentAuthorizationPolicy) {
        self.policy = policy
    }
}

public final class UserDefaultsIntentPolicyStore: IntentPolicyStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let keyPrefix: String

    public init(defaults: UserDefaults = .standard, keyPrefix: String = "Osmium.Intents.") {
        self.defaults = defaults
        self.keyPrefix = keyPrefix
    }

    public func currentPolicy() async -> IntentAuthorizationPolicy {
        let maxWait = defaults.object(forKey: keyPrefix + "maxWaitInterval") as? TimeInterval ?? 20.0
        return IntentAuthorizationPolicy(
            allowReadFiles: defaults.bool(forKey: keyPrefix + "allowReadFiles"),
            allowChangeFiles: defaults.bool(forKey: keyPrefix + "allowChangeFiles"),
            allowDeleting: defaults.bool(forKey: keyPrefix + "allowDeleting"),
            allowBadgeControl: defaults.bool(forKey: keyPrefix + "allowBadgeControl"),
            allowSpringBoardRefresh: defaults.bool(forKey: keyPrefix + "allowSpringBoardRefresh"),
            maxWaitInterval: maxWait
        )
    }

    public func updatePolicy(_ policy: IntentAuthorizationPolicy) async {
        defaults.set(policy.allowReadFiles, forKey: keyPrefix + "allowReadFiles")
        defaults.set(policy.allowChangeFiles, forKey: keyPrefix + "allowChangeFiles")
        defaults.set(policy.allowDeleting, forKey: keyPrefix + "allowDeleting")
        defaults.set(policy.allowBadgeControl, forKey: keyPrefix + "allowBadgeControl")
        defaults.set(policy.allowSpringBoardRefresh, forKey: keyPrefix + "allowSpringBoardRefresh")
        defaults.set(policy.maxWaitInterval, forKey: keyPrefix + "maxWaitInterval")
    }
}

// MARK: - Default Local File Backend

public final class LocalIntentFileBackend: IntentFileBackend, @unchecked Sendable {
    private static let exportPrefix = "OsmiumShare-Shortcut-"
    private let temporaryDirectory: URL
    private let exportRetentionSeconds: TimeInterval

    public init(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        exportRetentionSeconds: TimeInterval = 10 * 60
    ) {
        self.temporaryDirectory = temporaryDirectory
        self.exportRetentionSeconds = exportRetentionSeconds
    }

    public func listFolder(at path: String) async throws -> [String] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            throw IntentDispatchError.notFound(path)
        }
        let names = try fm.contentsOfDirectory(atPath: path)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return names.map { (path as NSString).appendingPathComponent($0) }
    }

    public func exportFile(at path: String) async throws -> String {
        let fm = FileManager.default
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else {
            throw IntentDispatchError.notFound(path)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw IntentDispatchError.executionFailed("Only regular files can be exported: \(path)")
        }

        sweepStaleExports()
        let dir = temporaryDirectory.appendingPathComponent(Self.exportPrefix + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent((path as NSString).lastPathComponent)
        do {
            try fm.copyItem(at: URL(fileURLWithPath: path), to: dest)
        } catch {
            try? fm.removeItem(at: dir)
            throw IntentDispatchError.executionFailed(error.localizedDescription)
        }
        return dest.path
    }

    public func saveFile(localFilePath: String, into folderPath: String, name: String, replace: Bool) async throws -> String {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folderPath, isDirectory: &isDir), isDir.boolValue else {
            throw IntentDispatchError.notFound(folderPath)
        }
        guard fm.fileExists(atPath: localFilePath) else {
            throw IntentDispatchError.notFound(localFilePath)
        }

        let wantedPath = (folderPath as NSString).appendingPathComponent(name)
        var existingStat = stat()
        if replace, Darwin.lstat(wantedPath, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFREG else {
                throw IntentDispatchError.executionFailed("Cannot replace non-regular item at \(wantedPath)")
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: localFilePath))
            try AtomicFileIO.writeAtomically(data, to: URL(fileURLWithPath: wantedPath))
            return wantedPath
        }

        guard let freeName = Self.freeName(in: folderPath, preferred: name) else {
            throw IntentDispatchError.executionFailed("No available filename in \(folderPath)")
        }
        let destination = (folderPath as NSString).appendingPathComponent(freeName)
        try fm.copyItem(atPath: localFilePath, toPath: destination)
        return destination
    }

    public func copyItem(from sourcePath: String, into destinationFolder: String) async throws -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcePath) else {
            throw IntentDispatchError.notFound(sourcePath)
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: destinationFolder, isDirectory: &isDir), isDir.boolValue else {
            throw IntentDispatchError.notFound(destinationFolder)
        }
        let leaf = (sourcePath as NSString).lastPathComponent
        guard let freeName = Self.freeName(in: destinationFolder, preferred: leaf) else {
            throw IntentDispatchError.executionFailed("No available filename in \(destinationFolder)")
        }
        let destination = (destinationFolder as NSString).appendingPathComponent(freeName)
        try fm.copyItem(atPath: sourcePath, toPath: destination)
        return destination
    }

    public func moveItem(from sourcePath: String, into destinationFolder: String) async throws -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourcePath) else {
            throw IntentDispatchError.notFound(sourcePath)
        }
        let destination = (destinationFolder as NSString).appendingPathComponent((sourcePath as NSString).lastPathComponent)
        if fm.fileExists(atPath: destination) {
            throw IntentDispatchError.itemAlreadyExists(destination)
        }
        try fm.moveItem(atPath: sourcePath, toPath: destination)
        return destination
    }

    public func renameItem(at path: String, to newName: String) async throws -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            throw IntentDispatchError.notFound(path)
        }
        let parent = (path as NSString).deletingLastPathComponent
        let destination = (parent as NSString).appendingPathComponent(newName)
        if fm.fileExists(atPath: destination) {
            throw IntentDispatchError.itemAlreadyExists(destination)
        }
        try fm.moveItem(atPath: path, toPath: destination)
        return destination
    }

    public func createFolder(named name: String, in folderPath: String) async throws -> String {
        let fm = FileManager.default
        let destination = (folderPath as NSString).appendingPathComponent(name)
        if fm.fileExists(atPath: destination) {
            throw IntentDispatchError.itemAlreadyExists(destination)
        }
        try fm.createDirectory(atPath: destination, withIntermediateDirectories: false)
        return destination
    }

    public func deleteItem(at path: String) async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            throw IntentDispatchError.notFound(path)
        }
        try fm.removeItem(atPath: path)
    }

    private func sweepStaleExports() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-exportRetentionSeconds)
        guard let names = try? fm.contentsOfDirectory(atPath: temporaryDirectory.path) else { return }
        for name in names where name.hasPrefix(Self.exportPrefix) {
            let full = temporaryDirectory.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: full.path),
               let created = attrs[.creationDate] as? Date,
               created < cutoff
            {
                try? fm.removeItem(at: full)
            }
        }
    }

    private static func freeName(in folder: String, preferred: String) -> String? {
        let ns = preferred as NSString
        let rawExt = ns.pathExtension
        let rawStem = ns.deletingPathExtension
        let stem = rawStem.isEmpty ? preferred : rawStem
        let ext = rawStem.isEmpty ? "" : rawExt
        var st = stat()
        for n in 1..<10_000 {
            let candidate: String
            if n == 1 {
                candidate = preferred
            } else if ext.isEmpty {
                candidate = "\(stem) \(n)"
            } else {
                candidate = "\(stem) \(n).\(ext)"
            }
            let path = (folder as NSString).appendingPathComponent(candidate)
            if Darwin.lstat(path, &st) != 0 {
                return candidate
            }
        }
        return nil
    }
}

// MARK: - Respring Pending Signal Bridge (Adapted from Facet BadgeIntents.swift)

public final class RespringSignalBridge: @unchecked Sendable {
    public static let notificationName = Notification.Name("Osmium.Connectivity.triggerRespring")

    private let lock = NSLock()
    private var pending = false

    public init() {}

    public func request() {
        lock.lock()
        pending = true
        lock.unlock()
        NotificationCenter.default.post(name: Self.notificationName, object: nil)
    }

    public func consumePending() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasPending = pending
        pending = false
        return wasPending
    }
}

// MARK: - Serialized Authorized IntentDispatcher

/// Unified, serialized intent dispatcher enforcing:
/// - Default-off authorization checks before AND after queue wait (re-checked on turn)
/// - 20-second request expiry (expired actions are refused and never replayed)
/// - Path/name/private-container validation matching WQ Files (`WQShortcuts.m`)
/// - Unified dispatch across file shortcuts, app maintenance shortcuts, badge actions, and SpringBoard refresh
public actor IntentDispatcher {
    private let policyStore: IntentPolicyStore
    private let fileBackend: IntentFileBackend?
    private let appBackend: IntentAppMaintenanceBackend?
    private let badgeBackend: IntentBadgeBackend?
    private let springBoardBackend: IntentSpringBoardBackend?
    private let appHomeDirectory: String
    private let clock: @Sendable () -> Date

    // Non-reentrant FIFO serialization across `await` suspension points.
    private var isExecuting = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        policyStore: IntentPolicyStore = UserDefaultsIntentPolicyStore(),
        fileBackend: IntentFileBackend? = LocalIntentFileBackend(),
        appBackend: IntentAppMaintenanceBackend? = nil,
        badgeBackend: IntentBadgeBackend? = nil,
        springBoardBackend: IntentSpringBoardBackend? = nil,
        appHomeDirectory: String = NSHomeDirectory(),
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.policyStore = policyStore
        self.fileBackend = fileBackend
        self.appBackend = appBackend
        self.badgeBackend = badgeBackend
        self.springBoardBackend = springBoardBackend
        self.appHomeDirectory = appHomeDirectory
        self.clock = clock
    }

    public func dispatch(_ request: IntentRequest) async throws -> IntentDispatchResult {
        // Fast pre-flight policy & argument validation before entering queue.
        let initialPolicy = await policyStore.currentPolicy()
        try checkAuthorization(for: request.action, policy: initialPolicy)
        let validated = try validateArguments(for: request.action)

        // Acquire non-reentrant FIFO execution slot.
        await acquireSerialSlot()
        defer { releaseSerialSlot() }

        // Re-check authorization and request expiry once it is actually our turn.
        let activePolicy = await policyStore.currentPolicy()
        try checkAuthorization(for: request.action, policy: activePolicy)

        let limit = request.maxWaitIntervalOverride ?? activePolicy.maxWaitInterval
        let waited = clock().timeIntervalSince(request.enqueuedAt)
        if waited > limit {
            throw IntentDispatchError.expired(waitedSeconds: waited, limitSeconds: limit)
        }

        return try await execute(validated)
    }

    public func dispatch(action: IntentAction, enqueuedAt: Date? = nil, maxWaitIntervalOverride: TimeInterval? = nil) async throws -> IntentDispatchResult {
        let request = IntentRequest(
            action: action,
            enqueuedAt: enqueuedAt ?? clock(),
            maxWaitIntervalOverride: maxWaitIntervalOverride
        )
        return try await dispatch(request)
    }

    public func listBadgeApps() async throws -> [BadgeAppDescriptor] {
        guard let badgeBackend else {
            throw IntentDispatchError.backendUnavailable("Badge backend is not configured.")
        }
        return try await badgeBackend.listBadgeApps()
    }

    // MARK: - FIFO Serialization

    private func acquireSerialSlot() async {
        if !isExecuting {
            isExecuting = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func releaseSerialSlot() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            isExecuting = false
        }
    }

    // MARK: - Policy Evaluation

    private func checkAuthorization(for action: IntentAction, policy: IntentAuthorizationPolicy) throws {
        switch action.requiredGate {
        case .read:
            guard policy.allowReadFiles else { throw IntentDispatchError.readNotAllowed }
        case .change:
            guard policy.allowChangeFiles else { throw IntentDispatchError.changeNotAllowed }
        case .readAndChange:
            guard policy.allowChangeFiles else { throw IntentDispatchError.changeNotAllowed }
            guard policy.allowReadFiles else { throw IntentDispatchError.readNotAllowed }
        case .delete:
            guard policy.allowChangeFiles else { throw IntentDispatchError.changeNotAllowed }
            guard policy.allowDeleting else { throw IntentDispatchError.deleteNotAllowed }
        case .badge:
            guard policy.allowBadgeControl else { throw IntentDispatchError.badgeNotAllowed }
        case .springBoardRefresh:
            if action.requiresBadgeAuthorization {
                guard policy.allowBadgeControl else { throw IntentDispatchError.badgeNotAllowed }
            }
            guard policy.allowSpringBoardRefresh else { throw IntentDispatchError.springBoardRefreshNotAllowed }
        }
    }

    // MARK: - Argument Validation

    private func validatePath(_ raw: String) throws -> String {
        guard let normalized = IntentPathValidator.normalizedAbsolutePath(raw) else {
            throw IntentDispatchError.invalidPath(raw)
        }
        // Operate on the symlink-resolved path so the checked location
        // and the touched location are the same file.
        let resolved = IntentPathValidator.resolvedPath(normalized)
        if IntentPathValidator.isForbiddenPrivateContainerPath(resolved, appHomeDirectory: appHomeDirectory) {
            throw IntentDispatchError.privateContainerForbidden(normalized)
        }
        return resolved
    }

    private func validateArguments(for action: IntentAction) throws -> IntentAction {
        switch action {
        case .listFolder(let path):
            return .listFolder(path: try validatePath(path))
        case .getFile(let path):
            return .getFile(path: try validatePath(path))
        case .saveFile(let localFilePath, let folderPath, let name, let replace):
            // The source is validated like every other path: an
            // unvalidated source could read the private container
            // through a symlink and save it somewhere readable.
            let cleanSource = try validatePath(localFilePath)
            let cleanFolder = try validatePath(folderPath)
            guard IntentPathValidator.isValidName(name) else { throw IntentDispatchError.invalidName(name) }
            return .saveFile(localFilePath: cleanSource, folderPath: cleanFolder, name: name, replace: replace)
        case .copy(let sourcePath, let destinationFolder):
            return .copy(sourcePath: try validatePath(sourcePath), destinationFolder: try validatePath(destinationFolder))
        case .move(let sourcePath, let destinationFolder):
            return .move(sourcePath: try validatePath(sourcePath), destinationFolder: try validatePath(destinationFolder))
        case .rename(let path, let newName):
            let cleanPath = try validatePath(path)
            guard IntentPathValidator.isValidName(newName) else { throw IntentDispatchError.invalidName(newName) }
            return .rename(path: cleanPath, newName: newName)
        case .newFolder(let folderPath, let name):
            let cleanFolder = try validatePath(folderPath)
            guard IntentPathValidator.isValidName(name) else { throw IntentDispatchError.invalidName(name) }
            return .newFolder(folderPath: cleanFolder, name: name)
        case .delete(let path):
            return .delete(path: try validatePath(path))
        case .cleanAppCaches(let bundleID):
            guard !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw IntentDispatchError.invalidName(bundleID)
            }
            return .cleanAppCaches(bundleID: bundleID)
        case .cleanAllAppCaches:
            return .cleanAllAppCaches
        case .backupApp(let bundleID):
            guard !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw IntentDispatchError.invalidName(bundleID)
            }
            return .backupApp(bundleID: bundleID)
        case .backupAppGroup(let groupID):
            guard !groupID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw IntentDispatchError.invalidName(groupID)
            }
            return .backupAppGroup(groupID: groupID)
        case .listBackups(let identifier):
            guard !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw IntentDispatchError.invalidName(identifier)
            }
            return .listBackups(identifier: identifier)
        case .restoreBackup(let backupPath):
            return .restoreBackup(backupPath: try validatePath(backupPath))
        case .clearAppBadge(let bundleID):
            guard !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw IntentDispatchError.invalidName(bundleID)
            }
            return .clearAppBadge(bundleID: bundleID)
        case .clearAllBadges, .clearBadgesAndRespring, .refreshSpringBoard:
            return action
        }
    }

    // MARK: - Execution

    private func execute(_ action: IntentAction) async throws -> IntentDispatchResult {
        switch action {
        case .listFolder(let path):
            guard let fileBackend else { throw IntentDispatchError.backendUnavailable("File backend is not configured.") }
            let paths = try await fileBackend.listFolder(at: path)
            return IntentDispatchResult(path: path, paths: paths)

        case .getFile(let path):
            guard let fileBackend else { throw IntentDispatchError.backendUnavailable("File backend is not configured.") }
            let exported = try await fileBackend.exportFile(at: path)
            return IntentDispatchResult(path: exported)

        case .saveFile(let localFilePath, let folderPath, let name, let replace):
            guard let fileBackend else { throw IntentDispatchError.backendUnavailable("File backend is not configured.") }
            let saved = try await fileBackend.saveFile(localFilePath: localFilePath, into: folderPath, name: name, replace: replace)
            return IntentDispatchResult(path: saved)

        case .copy(let sourcePath, let destinationFolder):
            guard let fileBackend else { throw IntentDispatchError.backendUnavailable("File backend is not configured.") }
            let dest = try await fileBackend.copyItem(from: sourcePath, into: destinationFolder)
            return IntentDispatchResult(path: dest)

        case .move(let sourcePath, let destinationFolder):
            guard let fileBackend else { throw IntentDispatchError.backendUnavailable("File backend is not configured.") }
            let dest = try await fileBackend.moveItem(from: sourcePath, into: destinationFolder)
            return IntentDispatchResult(path: dest)

        case .rename(let path, let newName):
            guard let fileBackend else { throw IntentDispatchError.backendUnavailable("File backend is not configured.") }
            let dest = try await fileBackend.renameItem(at: path, to: newName)
            return IntentDispatchResult(path: dest)

        case .newFolder(let folderPath, let name):
            guard let fileBackend else { throw IntentDispatchError.backendUnavailable("File backend is not configured.") }
            let created = try await fileBackend.createFolder(named: name, in: folderPath)
            return IntentDispatchResult(path: created)

        case .delete(let path):
            guard let fileBackend else { throw IntentDispatchError.backendUnavailable("File backend is not configured.") }
            try await fileBackend.deleteItem(at: path)
            return IntentDispatchResult(path: path)

        case .cleanAppCaches(let bundleID):
            guard let appBackend else { throw IntentDispatchError.backendUnavailable("App maintenance backend is not configured.") }
            let freed = try await appBackend.cleanAppCaches(bundleID: bundleID)
            return IntentDispatchResult(bytesFreed: freed)

        case .cleanAllAppCaches:
            guard let appBackend else { throw IntentDispatchError.backendUnavailable("App maintenance backend is not configured.") }
            let freed = try await appBackend.cleanAllAppCaches()
            return IntentDispatchResult(bytesFreed: freed)

        case .backupApp(let bundleID):
            guard let appBackend else { throw IntentDispatchError.backendUnavailable("App maintenance backend is not configured.") }
            let backupPath = try await appBackend.backupApp(bundleID: bundleID)
            return IntentDispatchResult(path: backupPath)

        case .backupAppGroup(let groupID):
            guard let appBackend else { throw IntentDispatchError.backendUnavailable("App maintenance backend is not configured.") }
            let backupPath = try await appBackend.backupAppGroup(groupID: groupID)
            return IntentDispatchResult(path: backupPath)

        case .listBackups(let identifier):
            guard let appBackend else { throw IntentDispatchError.backendUnavailable("App maintenance backend is not configured.") }
            let paths = try await appBackend.listBackups(identifier: identifier)
            return IntentDispatchResult(paths: paths)

        case .restoreBackup(let backupPath):
            guard let appBackend else { throw IntentDispatchError.backendUnavailable("App maintenance backend is not configured.") }
            let restoredPath = try await appBackend.restoreBackup(backupPath: backupPath)
            return IntentDispatchResult(path: restoredPath)

        case .clearAppBadge(let bundleID):
            guard let badgeBackend else { throw IntentDispatchError.backendUnavailable("Badge backend is not configured.") }
            try await badgeBackend.clearBadge(for: bundleID)
            return IntentDispatchResult(message: "Badge cleared for \(bundleID).")

        case .clearAllBadges:
            guard let badgeBackend else { throw IntentDispatchError.backendUnavailable("Badge backend is not configured.") }
            try await badgeBackend.clearAllBadges()
            return IntentDispatchResult(message: "All badges cleared.")

        case .clearBadgesAndRespring(let bundleID):
            guard let badgeBackend else { throw IntentDispatchError.backendUnavailable("Badge backend is not configured.") }
            guard let springBoardBackend else { throw IntentDispatchError.backendUnavailable("SpringBoard backend is not configured.") }
            if let bundleID, !bundleID.isEmpty {
                try await badgeBackend.clearBadge(for: bundleID)
            } else {
                try await badgeBackend.clearAllBadges()
            }
            try await springBoardBackend.requestSpringBoardRefresh()
            return IntentDispatchResult(message: "Badges cleared and SpringBoard refresh requested.", respringRequested: true)

        case .refreshSpringBoard:
            guard let springBoardBackend else { throw IntentDispatchError.backendUnavailable("SpringBoard backend is not configured.") }
            try await springBoardBackend.requestSpringBoardRefresh()
            return IntentDispatchResult(message: "SpringBoard refresh requested.", respringRequested: true)
        }
    }
}

// MARK: - Backend Adapters Over Existing Engines

/// Which optional intent backends are actually wired, so Settings can
/// disable policy toggles that would otherwise authorize dead actions.
public struct IntentBackendAvailability: Sendable, Equatable {
    public let appMaintenance: Bool
    public let badges: Bool
    public let springBoardRefresh: Bool

    public init(appMaintenance: Bool, badges: Bool, springBoardRefresh: Bool) {
        self.appMaintenance = appMaintenance
        self.badges = badges
        self.springBoardRefresh = springBoardRefresh
    }
}

extension IntentDispatcher {
    public func backendAvailability() -> IntentBackendAvailability {
        IntentBackendAvailability(
            appMaintenance: appBackend != nil,
            badges: badgeBackend != nil,
            springBoardRefresh: springBoardBackend != nil
        )
    }
}

/// App-maintenance intents over the real `AppToolboxService` engines.
/// Every operation acquires a fresh authorized session; without a root
/// access provider the service's authorization error is surfaced as-is.
public struct AppToolboxIntentBackend: IntentAppMaintenanceBackend {
    private let service: AppToolboxService

    public init(service: AppToolboxService) {
        self.service = service
    }

    public func cleanAppCaches(bundleID: String) async throws -> UInt64 {
        let service = self.service
        return try await service.withAuthorizedSession { session in
            let request = AppCacheScanRequest()
            let scan = try await service.scanCaches(session: session, request: request)
            if scan.report.cancelled {
                // A cancelled scan's entries/instances are partial
                // by definition; deleting from them (or calling
                // the app clean, or not-found) after cancellation
                // is never a verdict (stage 22: check before the
                // instance guard, whose partial list may simply
                // not have reached this bundle yet).
                throw IntentDispatchError.executionFailed(
                    "Cache clean was partial: the scan for \(bundleID) was cancelled before it completed."
                )
            }
            // Containers no entry row names (identity unreadable,
            // or a dead lease stopped the walk before them) may
            // belong to this bundle: neither not-found nor a
            // fully-cleaned verdict is provable while they exist
            // (stage 23; limitedContainers counts them, limited
            // entry rows are the rest).
            let hiddenLimitedCount = Self.hiddenLimitedCount(
                in: scan.report)
            guard scan.instances.contains(where: { $0.bundleID.lowercased() == bundleID.lowercased() && !$0.isGroupContainer }) else {
                if hiddenLimitedCount > 0 {
                    throw IntentDispatchError.executionFailed(
                        "Cache clean was partial: \(hiddenLimitedCount) container(s) could not be identified or checked, so \(bundleID) may not have been found."
                    )
                }
                // Not-found is a verdict about the whole root:
                // an incomplete scan (denied App Data root with
                // only App Groups granted, a walk that stopped
                // early) never enumerated every container, so
                // absence from its partial instance list is not
                // proof the bundle is not installed (stage 24;
                // the matching-empty branch below already
                // required a completed scan for its zero).
                if !scan.report.completed {
                    throw IntentDispatchError.executionFailed(
                        "Cache clean was partial: the scan did not complete, so \(bundleID) may not have been found."
                    )
                }
                throw IntentDispatchError.notFound(bundleID)
            }
            let matching = scan.report.entries.filter { $0.bundleID?.lowercased() == bundleID.lowercased() }
            let entries = matching.filter {
                !$0.excluded && !$0.limited && $0.identityVerified
            }
            if entries.isEmpty {
                // Nothing cleanable: only a real zero when the app has no
                // cache entries at all in a completed scan. A scan
                // that stopped early (dead lease, unreadable
                // identities) may never have reached this app —
                // its absence is not proof of a clean cache
                // (stage 21, same rule cleanAll already had).
                // Limited/excluded entries are a partial result,
                // not a fake 0-byte success.
                if matching.isEmpty, scan.report.completed { return 0 }
                if matching.isEmpty {
                    throw IntentDispatchError.executionFailed(
                        "Cache clean was partial: the scan did not complete, so \(bundleID) may not have been checked."
                    )
                }
                throw IntentDispatchError.executionFailed(
                    "Cache clean was partial: \(matching.count) entr\(matching.count == 1 ? "y" : "ies") for \(bundleID) could not be cleaned (limited or excluded)."
                )
            }
            let outcome = try await service.cleanCaches(
                session: session,
                request: AppCacheCleanRequest(entries: entries, scannedAt: scan.report.scannedAt),
                rescan: request
            )
            try Self.requireFullyCleaned(outcome)
            // A second container for the same bundle that was
            // limited/excluded was not cleaned: partial, not a
            // fake full success (stage 19).
            if matching.count != entries.count {
                throw IntentDispatchError.executionFailed(
                    "Cache clean was partial: freed \(outcome.result.deletedAllocatedBytes) bytes, "
                        + "\(matching.count - entries.count) entr\(matching.count - entries.count == 1 ? "y" : "ies") for \(bundleID) could not be cleaned (limited or excluded)."
                )
            }
            if hiddenLimitedCount > 0 {
                throw IntentDispatchError.executionFailed(
                    "Cache clean was partial: freed \(outcome.result.deletedAllocatedBytes) bytes, "
                        + "\(hiddenLimitedCount) container(s) could not be identified or checked and may belong to \(bundleID)."
                )
            }
            return outcome.result.deletedAllocatedBytes
        }
    }

    public func cleanAllAppCaches() async throws -> UInt64 {
        let service = self.service
        return try await service.withAuthorizedSession { session in
            let request = AppCacheScanRequest()
            let scan = try await service.scanCaches(session: session, request: request)
            if scan.report.cancelled {
                // Stage 22: same rule cleanAppCaches got in stage
                // 21. A cancelled scan's entries are a partial
                // subset; deleting from them after cancellation
                // and only then reporting partial (via the
                // !completed check below) still deleted what the
                // user had just cancelled.
                throw IntentDispatchError.executionFailed(
                    "Cache clean was partial: the scan was cancelled before it completed."
                )
            }
            let entries = scan.report.entries.filter {
                !$0.excluded && !$0.limited && $0.identityVerified
            }
            // Excluded rows are designed skips, not partial
            // results, even when also limited (stage 20).
            let limitedCount = scan.report.entries
                .filter {
                    $0.limited && !$0.excluded && $0.identityVerified
                }.count
            // Limited containers with no entry row (identity
            // unreadable / walk stopped early): partial too,
            // and named as such instead of "0 limited entries"
            // (stage 23).
            let hiddenLimitedCount = Self.hiddenLimitedCount(
                in: scan.report)
            if entries.isEmpty {
                // Zero is only real when the scan completed and
                // nothing limited was left behind; an incomplete
                // scan (denied root, unreadable identities) with
                // no entries is not proof there was nothing to
                // clean (stage 19). Excluded rows alone (own
                // container) are a designed skip, not partial.
                if limitedCount == 0, scan.report.completed {
                    return 0
                }
                throw IntentDispatchError.executionFailed(
                    "Cache clean was partial: \(scan.report.entries.count) entries could not be cleaned (limited or excluded), "
                        + "\(hiddenLimitedCount) container(s) could not be identified or checked."
                )
            }
            let outcome = try await service.cleanCaches(
                session: session,
                request: AppCacheCleanRequest(entries: entries, scannedAt: scan.report.scannedAt),
                rescan: request
            )
            try Self.requireFullyCleaned(outcome)
            if limitedCount > 0 || !scan.report.completed {
                throw IntentDispatchError.executionFailed(
                    "Cache clean was partial: freed \(outcome.result.deletedAllocatedBytes) bytes, "
                        + "\(limitedCount) limited entr\(limitedCount == 1 ? "y" : "ies") could not be cleaned, "
                        + "\(hiddenLimitedCount) container(s) could not be identified or checked."
                )
            }
            return outcome.result.deletedAllocatedBytes
        }
    }

    public func backupApp(bundleID: String) async throws -> String {
        let service = self.service
        return try await service.withAuthorizedSession { session in
            let instance = try await Self.uniqueInstance(
                service: service, session: session, identifier: bundleID, group: false
            )
            let receipt = try await service.createBackup(
                session: session,
                instance: instance,
                reason: "Shortcuts",
                note: nil,
                tolerateChangingSource: false
            )
            // Stage 66: a backup that omitted live
            // specials is partial; Shortcuts must not
            // read it as a verified complete backup.
            if let skipped = receipt.manifest
                .skippedSpecialFiles, skipped > 0 {
                throw IntentDispatchError.executionFailed(
                    "Backup created at \(receipt.backupURL.path) but \(skipped) special file(s) could not be backed up.")
            }
            return receipt.backupURL.path
        }
    }

    public func backupAppGroup(groupID: String) async throws -> String {
        let service = self.service
        return try await service.withAuthorizedSession { session in
            let instance = try await Self.uniqueInstance(
                service: service, session: session, identifier: groupID, group: true
            )
            let receipt = try await service.createBackup(
                session: session,
                instance: instance,
                reason: "Shortcuts",
                note: nil,
                tolerateChangingSource: false
            )
            // Stage 66: a backup that omitted live
            // specials is partial; Shortcuts must not
            // read it as a verified complete backup.
            if let skipped = receipt.manifest
                .skippedSpecialFiles, skipped > 0 {
                throw IntentDispatchError.executionFailed(
                    "Backup created at \(receipt.backupURL.path) but \(skipped) special file(s) could not be backed up.")
            }
            return receipt.backupURL.path
        }
    }

    public func listBackups(identifier: String) async throws -> [String] {
        let service = self.service
        return try await service.withAuthorizedSession { session in
            let instance = try await Self.uniqueInstance(
                service: service,
                session: session,
                identifier: identifier,
                group: AppPathSafety.isGroupID(identifier)
            )
            return try service.backupHistory(session: session, instance: instance)
                .records.map { $0.url.path }
        }
    }

    public func restoreBackup(backupPath: String) async throws -> String {
        let service = self.service
        let descriptors = try service.inspectBackup(at: URL(fileURLWithPath: backupPath))
        guard let descriptor = descriptors.first else {
            throw IntentDispatchError.notFound(backupPath)
        }
        // Stage 55: a source carrying several backups
        // (IconTweak folder timestamps) has no unambiguous
        // descriptor; restoring the first (newest) silently
        // guessed which backup the Shortcut meant, while
        // the UI makes the user pick. Refuse and name the
        // count instead of reporting a verified restore of
        // an unchosen backup.
        guard descriptors.count == 1 else {
            throw IntentDispatchError.executionFailed(
                "Backup source contains \(descriptors.count) backups; refusing to guess which one to restore from Shortcuts.")
        }
        let restoredPath: String = try await service
            .withAuthorizedSession { session in
                let target: AppInstance = try await Self.uniqueInstance(
                    service: service,
                    session: session,
                    identifier: descriptor.bundleID,
                    group: AppPathSafety.isGroupID(descriptor.bundleID)
                )
                let request = AppRestorePlanRequest(
                    backupURL: URL(fileURLWithPath: backupPath),
                    descriptorIndex: 0,
                    target: target,
                    mergeSemantics: descriptor.defaultMergeSemantics
                )
                let plan: AppRestorePlan = try await service.planRestore(
                    session: session,
                    request: request
                )
                let receipt: AppRestoreExecutionReceipt =
                    try await service.executeRestore(
                        session: session, plan: plan)
                guard receipt.isFullyVerified else {
                    let verified: String = receipt.verifiedParts
                        .joined(separator: ", ")
                    let mismatched: String = receipt.mismatchedParts
                        .joined(separator: ", ")
                    let mismatchedGroups: String = receipt
                        .mismatchedGroups.joined(separator: ", ")
                    let warnings: String = receipt.result.warnings
                        .joined(separator: "; ")
                    var message: String =
                        "Restore finished without full verification (verified: "
                    message += verified
                    message += "; mismatched: "
                    message += mismatched
                    message += "; mismatched groups: "
                    message += mismatchedGroups
                    message += "; warnings: "
                    message += warnings
                    message += ")."
                    throw IntentDispatchError.executionFailed(message)
                }
                return target.dataContainerPath
            }
        return restoredPath
    }

    /// Limited containers that no entry row names: identity
    /// unreadable during enumeration, or a dead lease stopped
    /// the scan walk before them. Every limited container the
    /// scan actually reached produces a limited entry row, so
    /// the excess of `limitedContainers` over limited
    /// non-excluded rows is exactly the unnamed remainder.
    // Internal for regression tests (audit R2).
    static func hiddenLimitedCount(
        in report: CacheScanReport
    ) -> Int {
        // Unknown (.directoryName) containers count in
        // limitedContainers even when excluded (exclusion by
        // UUID must not launder them), and they may belong to
        // any bundle exactly like the unnamed remainder
        // (audit A2). Deducting only verified named limited
        // rows and taking the max avoids double-counting an
        // excluded unknown row (audit R2).
        let verifiedNamedLimited = report.entries
            .filter {
                $0.limited && !$0.excluded && $0.identityVerified
            }.count
        // One unknown container can carry several rows (app
        // cache + custom targets, same instance/container),
        // and the scanners count each limited row in
        // limitedContainers — dedupe by container so the
        // intent error names containers, not rows (gate
        // stage 3). The duplicate limited rows are also
        // backed out of the limitedContainers term, or that
        // term would reintroduce the double count.
        func containerKey(_ entry: CacheScanEntry) -> String {
            if let instanceID = entry.instanceID,
                !instanceID.isEmpty
            {
                return "instance:" + instanceID.lowercased()
            }
            if let containerPath = entry.containerPath,
                !containerPath.isEmpty
            {
                return "path:" + containerPath.lowercased()
            }
            return "row:" + entry.id.lowercased()
        }
        let unknownRows = report.entries
            .filter { !$0.identityVerified }
        let unknownContainers = Set(
            unknownRows.map(containerKey)).count
        let limitedUnknownRows = unknownRows.filter(\.limited)
        let duplicateLimitedUnknownRows =
            limitedUnknownRows.count
            - Set(limitedUnknownRows.map(containerKey)).count
        return max(
            unknownContainers,
            report.limitedContainers - verifiedNamedLimited
                - duplicateLimitedUnknownRows)
    }

    static func requireFullyCleaned(_ outcome: AppCacheCleanOutcome) throws {
        guard outcome.isFullyCleaned else {
            var reasons = outcome.result.failures.map(\.reason)
            // Stage 53: an incomplete (not failed) rescan —
            // identity-unreadable containers, unchecked
            // guests, denied roots — made the outcome
            // partial while its notes were dropped, so the
            // Shortcuts error read "0 failure(s), 0 skipped"
            // with no named cause. The UI shows these notes
            // in the merged report; the intent error is the
            // only surface here, so it names them too.
            for note in outcome.rescan.notes
            where !reasons.contains(note) {
                reasons.append(note)
            }
            // One entry can carry several failures and also sit
            // in a skipped list (invalid entries record both),
            // and excluded skips are not completed either: count
            // the unique-ID union, as the cleaner UI does,
            // instead of summing records and dropping excluded.
            let failedCount = Set(
                outcome.result.failures.map {
                    $0.entryID.lowercased()
                })
                .union(outcome.result.skippedInvalidIDs.map {
                    $0.lowercased()
                })
                .union(outcome.result.skippedExcludedIDs.map {
                    $0.lowercased()
                })
                .count
            // Rescan-only partial (failedCount == 0): every
            // entry cleaned, but the rescan failed, was
            // cancelled, or did not complete, so nothing
            // confirmed the result. Align with the cleaner
            // UI: freed bytes plus the rescan note — never
            // "0 entries could not be completed". With no
            // note to name, say which confirmation is
            // missing instead of trailing off.
            if failedCount == 0, reasons.isEmpty {
                if outcome.result.cancelled {
                    reasons.append(
                        "the clean was cancelled before it completed")
                } else if outcome.rescanFailed {
                    reasons.append(
                        "the post-clean rescan failed, so the result was not confirmed")
                } else if outcome.rescan.cancelled {
                    reasons.append(
                        "the post-clean rescan was cancelled, so the result was not confirmed")
                } else {
                    reasons.append(
                        "the post-clean rescan did not complete, so the result was not confirmed")
                }
            }
            var message =
                "Cache clean was partial: freed \(outcome.result.deletedAllocatedBytes) bytes"
            if failedCount > 0 {
                message +=
                    ", \(failedCount) entr\(failedCount == 1 ? "y" : "ies") could not be completed"
            }
            message += "."
            if !reasons.isEmpty {
                message += " " + reasons.joined(separator: "; ")
            }
            throw IntentDispatchError.executionFailed(message)
        }
    }

    private static func uniqueInstance(
        service: AppToolboxService,
        session: AppAuthorizedSession,
        identifier: String,
        group: Bool
    ) async throws -> AppInstance {
        let snapshot = try await service.loadCatalog(
            session: session,
            discover: true,
            measureSizes: false,
            includeExtensions: false,
            includeGroups: true,
            force: true
        )
        let matches = snapshot.entries.map(\.instance).filter {
            // Case-insensitive like cleanAppCaches (stage 37):
            // a case-variant Shortcuts identifier is the same
            // app/group, not a not-found.
            $0.bundleID.lowercased() == identifier.lowercased()
                && $0.isGroupContainer == group
        }
        // Stage 39: an incomplete catalog (identity-unreadable
        // containers, unchecked guests, truncation) proves
        // neither absence nor uniqueness — an unchecked
        // container may be this bundle, or a second container
        // for it. Partial, never not-found / pick-one, the
        // same rule the cleaner intents already follow.
        guard snapshot.complete else {
            throw IntentDispatchError.executionFailed(
                "App catalog was partial: some containers could not be identified or checked, so \(identifier) cannot be resolved uniquely."
            )
        }
        guard let first = matches.first else {
            throw IntentDispatchError.notFound(identifier)
        }
        guard matches.count == 1 else {
            throw IntentDispatchError.executionFailed(
                "\(matches.count) containers match \(identifier); refusing to pick one from Shortcuts."
            )
        }
        return first
    }
}

/// Badge intents over the real FrontBoard `BadgeRepository`. Writes are
/// verified by the repository itself before it returns.
public struct BadgeRepositoryIntentBackend: IntentBadgeBackend {
    private let repository: any BadgeRepositoryProtocol

    public init(repository: any BadgeRepositoryProtocol) {
        self.repository = repository
    }

    public func listBadgeApps() async throws -> [BadgeAppDescriptor] {
        try await repository.loadBadges(displayNameMap: [:]).map {
            BadgeAppDescriptor(id: $0.bundleID, displayName: $0.displayName)
        }
    }

    public func clearBadge(for bundleID: String) async throws {
        // Refuse unknown identifiers instead of reporting a no-op delete
        // of a badge row that never existed as success.
        let known = try await repository.loadBadges(displayNameMap: [:])
        // Case-insensitive like every other Shortcuts
        // identifier (stage 38), and write under the stored
        // spelling: the badge DB keys rows exactly, so a
        // case-variant write would clear a phantom row and
        // verify against it while the real badge stayed.
        // Stage 55: case-variant rows are one app identity
        // with several stored rows; clearing only the first
        // left the other row's badge standing behind a
        // success. Clear every folded match (each write is
        // verified by the repository).
        let stored = known.filter {
            $0.bundleID.lowercased() == bundleID.lowercased()
        }
        guard !stored.isEmpty else {
            throw IntentDispatchError.notFound(bundleID)
        }
        for row in stored {
            _ = try await repository.setBadge("", for: row.bundleID)
        }
    }

    public func clearAllBadges() async throws {
        _ = try await repository.clearAllBadges()
    }
}
