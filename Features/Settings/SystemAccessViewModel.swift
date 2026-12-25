import Foundation
import Observation

enum SystemAccessProbeTarget: String, CaseIterable, Identifiable, Sendable {
    case systemGroup
    case wallet

    var id: String { rawValue }
}

struct SystemAccessProbeResult: Sendable, Identifiable {
    let target: SystemAccessProbeTarget
    let date: Date
    let route: AccessRoute?
    let entryCount: Int
    let capabilities: [AccessAction: AccessCapability]
    let errorMessage: String?

    var id: SystemAccessProbeTarget { target }
    var succeeded: Bool { errorMessage == nil }
}

@MainActor
@Observable
final class SystemAccessViewModel {
    private let access: any SystemAccess
    private let routes: SystemAccessRouteStore
    private let hasActiveTasks: () -> Bool

    var draftRoute: AccessRoute
    private(set) var appliedRoute: AccessRoute
    private(set) var status: [String: String] = [:]
    private(set) var results: [SystemAccessProbeTarget: SystemAccessProbeResult] = [:]
    private(set) var isProbing = false
    private(set) var activeProbe: SystemAccessProbeTarget?
    private(set) var errorMessage: String?
    private(set) var message: String?

    init(
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared,
        hasActiveTasks: @escaping () -> Bool = { false }
    ) {
        self.access = access
        self.routes = routes
        self.hasActiveTasks = hasActiveTasks
        let current = routes.route
        draftRoute = current
        appliedRoute = current
        refreshStatus()
    }

    var dirty: Bool { draftRoute != appliedRoute }
    var canApply: Bool { dirty && !isProbing }

    func applyRoute() {
        guard canApply else { return }
        errorMessage = nil
        message = nil
        guard !hasActiveTasks() else {
            errorMessage = NSLocalizedString("system_access.error.tasks_running", comment: "")
            return
        }
        routes.set(draftRoute)
        appliedRoute = routes.route
        draftRoute = appliedRoute
        results = [:]
        refreshStatus()
        message = NSLocalizedString("system_access.route_saved", comment: "")
    }

    func discardRouteChange() {
        draftRoute = appliedRoute
        errorMessage = nil
        message = nil
    }

    func refreshStatus() {
        status = SystemAccessDiagnostics.bridgeStatus()
    }

    func probe(_ target: SystemAccessProbeTarget) async {
        switch target {
        case .systemGroup:
            await probe(.systemGroup("systemgroup.com.apple.mobilegestaltcache"), for: target)
        case .wallet:
            await probe(.passes, for: target)
        }
    }

    func probe(_ accessTarget: AccessTarget, for target: SystemAccessProbeTarget) async {
        guard !isProbing else { return }
        isProbing = true
        activeProbe = target
        errorMessage = nil
        message = nil
        defer {
            activeProbe = nil
            isProbing = false
            refreshStatus()
        }

        do {
            let lease = try await access.acquire(
                accessTarget,
                directory: [],
                actions: [.list, .read],
                route: appliedRoute,
                timeout: .seconds(12),
                lifetime: .seconds(60)
            )
            do {
                let entries = try await lease.list()
                let capabilities = await lease.capabilities
                let actualRoute = lease.route
                await lease.close()
                results[target] = SystemAccessProbeResult(
                    target: target,
                    date: Date(),
                    route: actualRoute,
                    entryCount: entries.count,
                    capabilities: capabilities,
                    errorMessage: nil
                )
            } catch {
                await lease.close()
                throw error
            }
        } catch {
            results[target] = SystemAccessProbeResult(
                target: target,
                date: Date(),
                route: nil,
                entryCount: 0,
                capabilities: [:],
                errorMessage: error.localizedDescription
            )
        }
    }
}
