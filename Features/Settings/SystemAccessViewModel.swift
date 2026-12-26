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
        appliedRoute = current
        // A stored route that is unavailable on this device
        // (worse_query / container_manager) is not offered any
        // more; draft the usable backend so Apply can fix it.
        // (The store also migrates such values on load; this
        // covers a route set programmatically after load.)
        draftRoute = Self.offeredRoute(current)
        refreshStatus()
    }

    var dirty: Bool { draftRoute != appliedRoute }

    /// Applied route as stored. Auto's backend is resolved by
    /// the bridge per acquisition, so naming one here would be
    /// a guess that can contradict the real backend.
    var appliedRouteDisplay: String {
        appliedRoute == .auto
            ? NSLocalizedString(
                "system_access.strategy.auto", comment: "")
            : appliedRoute.displayName
    }

    /// Re-read the store: the route may have changed outside
    /// this page while the view model lived on.
    func refreshAppliedRoute() {
        let wasDirty = dirty
        appliedRoute = routes.route
        if !wasDirty { draftRoute = Self.offeredRoute(appliedRoute) }
    }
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

    /// Routes the picker actually offers; anything else drafts
    /// as hotd0g so the picker selection always matches a tag.
    static func offeredRoute(_ route: AccessRoute) -> AccessRoute {
        (route == .auto || route == .hotd0g) ? route : .hotd0g
    }

    func discardRouteChange() {
        // Never draft an unoffered route back into the picker:
        // its selection would match no tag and Apply (dirty-only)
        // could not fix it.
        draftRoute = Self.offeredRoute(appliedRoute)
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
