// SPDX-License-Identifier: GPL-3.0-only
// Real quick-check and probe-matrix engine for E3. Every check re-reads the system
// it is about and reports the observed state; nothing is cached as a success and an
// unavailable backend is reported as unavailable.

import Darwin
import Foundation

// MARK: - Environment seam

/// Everything the diagnostics engine needs from the host, injected so tests can exercise
/// unavailable backends, cancellation and expiry without touching a device.
struct ConnectivityDiagnosticsEnvironment: Sendable {
    let documentsRootURL: URL
    let scratchDirectory: URL
    let storagePaths: StoragePaths
    let versionStore: any VersionStoreProtocol
    let journalStore: any JournalStoreProtocol
    let blobStore: any BlobStoreProtocol
    let console: DeviceConsole
    let sessionLog: ConnectivitySessionLog
    let signatureInspector: @Sendable (URL) -> ConnectivitySignatureReport
    let bridgeStatus: @Sendable () -> [String: String]
    let bridgeAttempt: @Sendable (String, AccessRoute) -> (handle: Int64, actualRoute: Int, error: NSError?)
    let targetAcquisition: @Sendable () async throws -> ConnectivityTargetAccessReport
    let now: @Sendable () -> Date

    init(
        documentsRootURL: URL,
        scratchDirectory: URL,
        storagePaths: StoragePaths,
        versionStore: any VersionStoreProtocol,
        journalStore: any JournalStoreProtocol,
        blobStore: any BlobStoreProtocol,
        console: DeviceConsole = .shared,
        sessionLog: ConnectivitySessionLog,
        signatureInspector: @escaping @Sendable (URL) -> ConnectivitySignatureReport = { ConnectivitySignatureProbe.inspect(bundleURL: $0) },
        bridgeStatus: @escaping @Sendable () -> [String: String] = { SystemAccessDiagnostics.bridgeStatus() },
        bridgeAttempt: @escaping @Sendable (String, AccessRoute) -> (handle: Int64, actualRoute: Int, error: NSError?) = {
            SystemAccessDiagnostics.attempt(path: $0, route: $1)
        },
        targetAcquisition: @escaping @Sendable () async throws -> ConnectivityTargetAccessReport = {
            try await ConnectivityTargetAccessProbe.acquireSystemGroup()
        },
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.documentsRootURL = documentsRootURL
        self.scratchDirectory = scratchDirectory
        self.storagePaths = storagePaths
        self.versionStore = versionStore
        self.journalStore = journalStore
        self.blobStore = blobStore
        self.console = console
        self.sessionLog = sessionLog
        self.signatureInspector = signatureInspector
        self.bridgeStatus = bridgeStatus
        self.bridgeAttempt = bridgeAttempt
        self.targetAcquisition = targetAcquisition
        self.now = now
    }
}

// MARK: - Signature

public struct ConnectivitySignatureReport: Sendable, Equatable, Hashable {
    public let bundleIdentifier: String?
    public let teamIdentifier: String?
    public let isAdHoc: Bool
    public let hasCodeSignature: Bool
    public let detail: String?
    public let isAvailable: Bool

    public init(
        bundleIdentifier: String? = nil,
        teamIdentifier: String? = nil,
        isAdHoc: Bool = false,
        hasCodeSignature: Bool = false,
        detail: String? = nil,
        isAvailable: Bool = true
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.isAdHoc = isAdHoc
        self.hasCodeSignature = hasCodeSignature
        self.detail = detail
        self.isAvailable = isAvailable
    }
}

public enum ConnectivitySignatureProbe {
    /// Largest executable this probe will parse. Larger images are reported as unavailable
    /// instead of being loaded into memory for a diagnostics row.
    public static let maxInspectableBytes = 256 * 1024 * 1024

    /// Reads the running bundle's own signature metadata. Nothing is written and no
    /// device path is opened; an unreadable bundle reports `isAvailable == false`.
    public static func inspect(bundleURL: URL) -> ConnectivitySignatureReport {
        guard let bundle = Bundle(url: bundleURL) else {
            return ConnectivitySignatureReport(detail: "Bundle could not be opened.", isAvailable: false)
        }
        let identifier = bundle.bundleIdentifier
        let executableName = bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String ?? ""
        let binaryURL = bundle.bundleURL.appendingPathComponent(executableName, isDirectory: false)

        var team: String?
        var adhoc = false
        var signed = false
        var detail: String?

        guard let data = try? Data(contentsOf: binaryURL, options: .mappedIfSafe), data.count >= 8 else {
            return ConnectivitySignatureReport(
                bundleIdentifier: identifier,
                detail: "Bundle executable could not be read.",
                isAvailable: false
            )
        }
        guard data.count <= maxInspectableBytes else {
            return ConnectivitySignatureReport(
                bundleIdentifier: identifier,
                detail: "Bundle executable is larger than \(maxInspectableBytes) bytes.",
                isAvailable: false
            )
        }

        let inspector = BinaryInspector()
        if inspector.isMachO(data.prefix(4096)) {
            signed = true
            if let report = try? inspector.parseMachO(data), let slice = report.slices.first {
                team = slice.signature?.teamID
                adhoc = slice.signature?.adhoc ?? false
                if slice.signature == nil {
                    detail = "Mach-O slice carries no embedded signature."
                    signed = false
                }
            } else {
                detail = "Mach-O signature could not be parsed."
                signed = false
            }
        } else {
            detail = "Bundle executable is not a Mach-O image."
        }

        return ConnectivitySignatureReport(
            bundleIdentifier: identifier,
            teamIdentifier: team,
            isAdHoc: adhoc,
            hasCodeSignature: signed,
            detail: detail,
            isAvailable: true
        )
    }
}

// MARK: - Target access

public struct ConnectivityTargetAccessReport: Sendable, Equatable, Hashable {
    public let route: String
    public let targetPath: String
    public let listedNames: [String]
    public let detail: String?

    public init(route: String, targetPath: String, listedNames: [String], detail: String? = nil) {
        self.route = route
        self.targetPath = targetPath
        self.listedNames = listedNames
        self.detail = detail
    }
}

public enum ConnectivityTargetAccessProbe {
    /// Acquires the real MobileGestalt System Group lease and lists it once. The lease
    /// is released before returning; a failure carries the route and code from the bridge.
    public static func acquireSystemGroup() async throws -> ConnectivityTargetAccessReport {
        let access = AuthorizedSystemAccess()
        // Probe through the route the user actually applied, not a
        // hardcoded auto route that could succeed or fail differently.
        let lease = try await access.acquire(
            .systemGroup("systemgroup.com.apple.mobilegestaltcache"),
            actions: [.list],
            route: SystemAccessRouteStore.shared.route
        )
        do {
            let entries = try await lease.list()
            let report = ConnectivityTargetAccessReport(
                route: lease.route.displayName,
                targetPath: ConnectivityLogRedactor.redactPath(lease.workspaceRootURL.path),
                listedNames: entries.map(\.file.relativePath).sorted()
            )
            await access.release(lease)
            return report
        } catch {
            // The lease is released on every path, including cancellation and read failures.
            await access.release(lease)
            throw error
        }
    }
}

// MARK: - Engine

actor ConnectivityDiagnosticsEngine {
    private let environment: ConnectivityDiagnosticsEnvironment

    init(environment: ConnectivityDiagnosticsEnvironment) {
        self.environment = environment
    }

    var sessionLog: ConnectivitySessionLog { environment.sessionLog }

    // MARK: Quick checks

    func runCheck(_ id: ConnectivityCheckID) async -> ConnectivityCheckItem {
        let started = environment.now()
        var item = ConnectivityCheckItem(id: id, state: .running, startedAt: started)
        let evidence: ConnectivityCheckEvidence
        do {
            evidence = try await performCheck(id)
        } catch is CancellationError {
            item.state = .cancelled
            item.phaseKey = "diagnostics.phase.cancelled"
            item.finishedAt = environment.now()
            item.message = NSLocalizedString("diagnostics.cancelled", comment: "")
            item.adviceKey = id.adviceKey
            return item
        } catch {
            evidence = ConnectivityCheckEvidence(
                outcome: .failed,
                phaseKey: "diagnostics.phase.failed",
                errorCode: String(describing: type(of: error)),
                message: error.localizedDescription
            )
        }

        switch evidence.outcome {
        case .passed: item.state = .passed
        case .failed: item.state = .failed
        case .unavailable: item.state = .unavailable
        }
        item.phaseKey = evidence.phaseKey
        item.phaseDetail = evidence.phaseDetail
        item.errorCode = evidence.errorCode
        item.message = evidence.message
        item.evidence = evidence.evidence
        item.target = evidence.target
        item.cleanup = evidence.cleanup
        item.adviceKey = id.adviceKey
        item.finishedAt = environment.now()

        await environment.sessionLog.append(
            "\(id.rawValue): \(item.state.rawValue)" + (item.message.map { " — \($0)" } ?? ""),
            category: "check",
            level: item.state == .passed ? .info : .failure
        )
        if item.state == .failed {
            await environment.sessionLog.recordAnomaly(.probeFailure, detail: "\(id.rawValue): \(item.message ?? "")")
        }
        return item
    }

    private func performCheck(_ id: ConnectivityCheckID) async throws -> ConnectivityCheckEvidence {
        switch id {
        case .signature:
            return signatureCheck()
        case .xpc:
            return xpcCheck()
        case .targetAccess:
            return try await targetAccessCheck()
        case .backupReadability:
            return try await backupReadabilityCheck()
        case .space:
            return spaceCheck()
        }
    }

    private func signatureCheck() -> ConnectivityCheckEvidence {
        let report = environment.signatureInspector(Bundle.main.bundleURL)
        guard report.isAvailable else {
            return .unavailable(
                report.detail ?? "Signature metadata is not readable in this build.",
                errorCode: "signature_unavailable",
                target: ConnectivityLogRedactor.redactPath(Bundle.main.bundleURL.path)
            )
        }
        var evidence: [String] = []
        if let bundleIdentifier = report.bundleIdentifier { evidence.append("bundle=\(bundleIdentifier)") }
        if let team = report.teamIdentifier { evidence.append("team=\(team)") }
        evidence.append("adhoc=\(report.isAdHoc)")
        evidence.append("signed=\(report.hasCodeSignature)")
        guard report.hasCodeSignature else {
            return ConnectivityCheckEvidence(
                outcome: .failed,
                phaseKey: "diagnostics.phase.signature",
                errorCode: "unsigned",
                message: report.detail ?? "The running bundle carries no readable code signature.",
                evidence: evidence,
                target: ConnectivityLogRedactor.redactPath(Bundle.main.bundleURL.path)
            )
        }
        return ConnectivityCheckEvidence(
            outcome: .passed,
            phaseKey: "diagnostics.phase.signature",
            phaseDetail: report.detail,
            evidence: evidence,
            target: ConnectivityLogRedactor.redactPath(Bundle.main.bundleURL.path)
        )
    }

    private func xpcCheck() -> ConnectivityCheckEvidence {
        let status = environment.bridgeStatus()
        let attempt = environment.bridgeAttempt("", .auto)
        guard attempt.handle < 0, let error = attempt.error else {
            return ConnectivityCheckEvidence(
                outcome: .failed,
                phaseKey: "diagnostics.phase.xpc",
                errorCode: "unexpected_handle",
                message: "The bridge accepted an empty request; expected a documented rejection."
            )
        }

        var evidence: [String] = []
        for key in ["osVersion", "hotd0gSupported", "containerManagerEntitled", "worseQueryGroups", "mobileGestaltNeedsRace"] {
            if let value = status[key] { evidence.append("\(key)=\(value)") }
        }
        evidence.append("bridgeErrorCode=\(error.code)")
        evidence.append("bridgeErrorDomain=\(error.domain)")

        let transportLinked = ConnectivitySymbolProbe.isPresent("xpc_connection_create_mach_service")
        evidence.append("xpcTransportLinked=\(transportLinked)")
        guard transportLinked else {
            return ConnectivityCheckEvidence(
                outcome: .unavailable,
                phaseKey: "diagnostics.phase.xpc",
                errorCode: "no_transport",
                message: "No XPC transport symbol is available in this process.",
                evidence: evidence
            )
        }
        // A bridge that answers an empty request with its own documented rejection proves
        // the transport path; it says nothing about any device service being reachable.
        return ConnectivityCheckEvidence(
            outcome: .passed,
            phaseKey: "diagnostics.phase.xpc",
            phaseDetail: "Bridge rejected an invalid request with its documented error.",
            evidence: evidence
        )
    }

    private func targetAccessCheck() async throws -> ConnectivityCheckEvidence {
        do {
            let report = try await environment.targetAcquisition()
            return ConnectivityCheckEvidence(
                outcome: .passed,
                phaseKey: "diagnostics.phase.target_access",
                phaseDetail: report.detail,
                evidence: ["route=\(report.route)", "entries=\(report.listedNames.count)"],
                target: report.targetPath,
                cleanup: .completed("lease released")
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ConnectivityCheckEvidence(
                outcome: .failed,
                phaseKey: "diagnostics.phase.target_access",
                errorCode: Self.targetAccessErrorCode(error),
                message: error.localizedDescription,
                target: ConnectivityLogRedactor.redactPath(AuthorizedSystemAccess.systemGroupRoot)
            )
        }
    }

    static func targetAccessErrorCode(_ error: Error) -> String {
        guard let systemError = error as? SystemAccessError else {
            return String(describing: type(of: error))
        }
        switch systemError {
        case .backendUnavailable(let route): return "backend_unavailable:\(route.rawValue)"
        case .acquisitionFailed(_, let code, _): return "acquisition_failed:\(code)"
        case .groupUnavailable: return "group_unavailable"
        case .permissionDenied: return "permission_denied"
        case .invalidPath: return "invalid_path"
        case .expired: return "expired"
        case .closed: return "closed"
        case .timedOut: return "timed_out"
        case .missing: return "missing"
        case .alreadyExists: return "already_exists"
        case .noSpace: return "no_space"
        case .posix(let code): return "posix:\(code)"
        }
    }

    private func backupReadabilityCheck() async throws -> ConnectivityCheckEvidence {
        let versions = try await environment.versionStore.allVersions()
        let blocked = try await environment.journalStore.blockedJournals()

        var verified = 0
        var mismatched: [String] = []
        for record in versions.prefix(8) {
            guard record.existed, let digest = record.contentDigest else { continue }
            if try await environment.blobStore.verify(digest: digest) {
                verified += 1
            } else {
                mismatched.append(String(record.id.uuidString.prefix(8)))
            }
        }
        let withoutDigest = versions.filter { $0.existed && $0.contentDigest == nil }.count

        var evidence = [
            "versions=\(versions.count)",
            "blockedJournals=\(blocked.count)",
            "verifiedBlobs=\(verified)"
        ]
        if !mismatched.isEmpty { evidence.append("mismatched=\(mismatched.joined(separator: ","))") }
        if withoutDigest > 0 { evidence.append("recordsWithoutDigest=\(withoutDigest)") }

        guard mismatched.isEmpty, blocked.isEmpty else {
            return ConnectivityCheckEvidence(
                outcome: .failed,
                phaseKey: "diagnostics.phase.backup",
                errorCode: blocked.isEmpty ? "blob_mismatch" : "blocked_journal",
                message: blocked.isEmpty
                    ? "Backup content failed SHA-256 verification for \(mismatched.count) version(s)."
                    : "\(blocked.count) transaction(s) are blocked for manual recovery.",
                evidence: evidence,
                target: ConnectivityLogRedactor.redactPath(environment.storagePaths.objectsDirectory.path)
            )
        }
        return ConnectivityCheckEvidence(
            outcome: .passed,
            phaseKey: "diagnostics.phase.backup",
            phaseDetail: versions.isEmpty ? "No versions recorded yet." : "Verified \(verified) blob(s) by reread.",
            evidence: evidence,
            target: ConnectivityLogRedactor.redactPath(environment.storagePaths.objectsDirectory.path)
        )
    }

    private func spaceCheck() -> ConnectivityCheckEvidence {
        var info = statfs()
        let path = environment.documentsRootURL.path
        // Unqualified on purpose: `Darwin.statfs` is the struct, this is the function.
        guard statfs(path, &info) == 0 else {
            return .unavailable(
                "Free space could not be read for the Documents volume.",
                errorCode: "statfs_failed",
                target: ConnectivityLogRedactor.redactPath(path)
            )
        }
        let blockSize = UInt64(info.f_bsize)
        let available = UInt64(info.f_bavail) * blockSize
        let total = UInt64(info.f_blocks) * blockSize
        let reserve = LANShareSupport.uploadFreeSpaceReserveBytes
        let evidence = [
            "available=\(ByteFormatter.format(Int64(clamping: available)))",
            "total=\(ByteFormatter.format(Int64(clamping: total)))",
            "reserve=\(ByteFormatter.format(Int64(clamping: reserve)))"
        ]
        guard available > reserve else {
            return ConnectivityCheckEvidence(
                outcome: .failed,
                phaseKey: "diagnostics.phase.space",
                errorCode: "insufficient_space",
                message: "Available space is below the 256 MB reserve.",
                evidence: evidence,
                target: ConnectivityLogRedactor.redactPath(path)
            )
        }
        return ConnectivityCheckEvidence(
            outcome: .passed,
            phaseKey: "diagnostics.phase.space",
            phaseDetail: "Reserve satisfied.",
            evidence: evidence,
            target: ConnectivityLogRedactor.redactPath(path)
        )
    }

    // MARK: Card probe

    /// Independent card probe: writes a test key into Osmium-owned storage, rereads it,
    /// restores the original state and records the cleanup. It never touches a real card.
    func runCardProbe() async -> ConnectivityProbeOutcome {
        let id = "card.probe"
        let started = environment.now()
        let directory = environment.scratchDirectory
        let url = directory.appendingPathComponent("card-probe.plist", isDirectory: false)
        let key = "OsmiumCardProbe"
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let original = try? Data(contentsOf: url)
            var root = (try? PropertyListSerialization.propertyList(
                from: original ?? Data(),
                options: [],
                format: nil
            ) as? [String: Any]) ?? [:]
            root[key] = "probe-\(UUID().uuidString)"
            let payload = try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
            try payload.write(to: url, options: .atomic)

            let reread = try Data(contentsOf: url, options: .uncached)
            guard let rereadRoot = try PropertyListSerialization.propertyList(
                from: reread,
                options: [],
                format: nil
            ) as? [String: Any],
                  rereadRoot[key] != nil
            else {
                return ConnectivityProbeOutcome(
                    id: id,
                    state: .unreachable,
                    startedAt: started,
                    finishedAt: environment.now(),
                    detail: "The probe key was not present after an independent reread.",
                    errorCode: "reread_mismatch",
                    cleanup: .failed("probe file left in place")
                )
            }

            if let original {
                try original.write(to: url, options: .atomic)
            } else {
                try fm.removeItem(at: url)
            }
            let cleaned = original != nil
                ? ((try? Data(contentsOf: url, options: .uncached)) == original)
                : !fm.fileExists(atPath: url.path)
            return ConnectivityProbeOutcome(
                id: id,
                state: .reached,
                startedAt: started,
                finishedAt: environment.now(),
                detail: "Test key written, reread and removed.",
                cleanup: cleaned
                    ? .completed("original state restored")
                    : .failed("original state could not be restored")
            )
        } catch {
            return ConnectivityProbeOutcome(
                id: id,
                state: .unreachable,
                startedAt: started,
                finishedAt: environment.now(),
                detail: error.localizedDescription,
                errorCode: "io_failed",
                cleanup: .failed("probe file could not be cleaned up")
            )
        }
    }

    // MARK: Probe matrix

    func runProbe(
        descriptor: ConnectivityProbeDescriptor,
        configuration: ConnectivityProbeConfiguration
    ) async -> ConnectivityProbeOutcome {
        let started = environment.now()
        let raw = await ConnectivityProbeCatalog.run(
            descriptor: descriptor,
            configuration: configuration,
            scratchDirectory: environment.scratchDirectory
        )
        let outcome = ConnectivityProbeOutcome(
            id: descriptor.id,
            state: raw.state,
            startedAt: started,
            finishedAt: environment.now(),
            detail: raw.detail,
            errorCode: raw.errorCode,
            cleanup: raw.cleanup
        )
        await environment.sessionLog.append(
            "\(descriptor.id): \(raw.state.rawValue)" + (raw.detail.map { " — \($0)" } ?? ""),
            category: "probe",
            level: raw.state == .reached ? .info : .warning
        )
        if raw.state == .unreachable {
            await environment.sessionLog.recordAnomaly(.probeFailure, detail: "\(descriptor.id): \(raw.detail ?? "")")
        }
        return outcome
    }
}
