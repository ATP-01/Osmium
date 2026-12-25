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
            guard scan.instances.contains(where: { $0.bundleID == bundleID && !$0.isGroupContainer }) else {
                throw IntentDispatchError.notFound(bundleID)
            }
            let matching = scan.report.entries.filter { $0.bundleID == bundleID }
            let entries = matching.filter { !$0.excluded && !$0.limited }
            if entries.isEmpty {
                // Nothing cleanable: only a real zero when the app has no
                // cache entries at all. Limited/excluded entries are a
                // partial result, not a fake 0-byte success.
                if matching.isEmpty { return 0 }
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
            return outcome.result.deletedAllocatedBytes
        }
    }

    public func cleanAllAppCaches() async throws -> UInt64 {
        let service = self.service
        return try await service.withAuthorizedSession { session in
            let request = AppCacheScanRequest()
            let scan = try await service.scanCaches(session: session, request: request)
            let entries = scan.report.entries.filter { !$0.excluded && !$0.limited }
            if entries.isEmpty {
                if scan.report.entries.isEmpty { return 0 }
                throw IntentDispatchError.executionFailed(
                    "Cache clean was partial: \(scan.report.entries.count) entries could not be cleaned (limited or excluded)."
                )
            }
            let outcome = try await service.cleanCaches(
                session: session,
                request: AppCacheCleanRequest(entries: entries, scannedAt: scan.report.scannedAt),
                rescan: request
            )
            try Self.requireFullyCleaned(outcome)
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
        return try await service.withAuthorizedSession { session in
            let target = try await Self.uniqueInstance(
                service: service,
                session: session,
                identifier: descriptor.bundleID,
                group: AppPathSafety.isGroupID(descriptor.bundleID)
            )
            let plan = try await service.planRestore(
                session: session,
                request: AppRestorePlanRequest(
                    backupURL: URL(fileURLWithPath: backupPath),
                    descriptorIndex: 0,
                    target: target,
                    mergeSemantics: descriptor.defaultMergeSemantics
                )
            )
            let receipt = try await service.executeRestore(session: session, plan: plan)
            guard receipt.isFullyVerified else {
                throw IntentDispatchError.executionFailed(
                    "Restore finished without full verification (verified: "
                        + receipt.verifiedParts.joined(separator: ", ")
                        + "; mismatched: "
                        + receipt.mismatchedParts.joined(separator: ", ")
                        + ")."
                )
            }
            return target.dataContainerPath
        }
    }

    private static func requireFullyCleaned(_ outcome: AppCacheCleanOutcome) throws {
        guard outcome.isFullyCleaned else {
            let reasons = outcome.result.failures.map(\.reason)
            throw IntentDispatchError.executionFailed(
                "Cache clean was partial: freed \(outcome.result.deletedAllocatedBytes) bytes, "
                    + "\(outcome.result.failures.count) failure(s), "
                    + "\(outcome.result.skippedInvalidIDs.count) skipped. "
                    + reasons.joined(separator: "; ")
            )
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
            $0.bundleID == identifier && $0.isGroupContainer == group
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
        guard known.contains(where: { $0.bundleID == bundleID }) else {
            throw IntentDispatchError.notFound(bundleID)
        }
        _ = try await repository.setBadge("", for: bundleID)
    }

    public func clearAllBadges() async throws {
        _ = try await repository.clearAllBadges()
    }
}
