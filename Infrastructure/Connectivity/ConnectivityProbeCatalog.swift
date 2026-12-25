// SPDX-License-Identifier: GPL-3.0-only
// Advanced diagnostics matrix: control group, TCP, Unix and Mach probes. Each descriptor
// names a real target; probes that need an implementation this build does not link are
// recorded as "no result" and unavailable targets as "unavailable".

import Darwin
import Foundation

public struct ConnectivityProbeMatrix: Sendable, Equatable {
    public let descriptors: [ConnectivityProbeDescriptor]

    public init(descriptors: [ConnectivityProbeDescriptor]) {
        self.descriptors = descriptors
    }

    public func descriptor(id: String) -> ConnectivityProbeDescriptor? {
        descriptors.first { $0.id == id }
    }

    public func descriptors(in category: ConnectivityProbeCategory) -> [ConnectivityProbeDescriptor] {
        descriptors.filter { $0.category == category }
    }

    /// The probes that can actually be attempted for the current configuration. Everything
    /// else stays visible in the matrix but is reported as unavailable with a reason.
    public func runnableIDs(configuration: ConnectivityProbeConfiguration) -> Set<String> {
        var ids: Set<String> = []
        for descriptor in descriptors {
            switch descriptor.id {
            case "control.selftest.unix",
                 "tcp.loopback.rsd",
                 "tcp.loopback.lockdown",
                 "tcp.direct.lockdown",
                 "unix.lockdown",
                 "unix.usbmuxd",
                 "unix.coredevice":
                ids.insert(descriptor.id)
            // Mach probes are deliberately absent: no Mach/XPC transport is
            // linked, so they are unavailable and excluded from Run All
            // instead of always reporting noResult.
            case "tcp.custom":
                if configuration.hasCustomTCPTarget { ids.insert(descriptor.id) }
            case "tcp.gateway.natpmp", "tcp.gateway.upnp":
                if configuration.hasGateway { ids.insert(descriptor.id) }
            case "tcp.local.socks5":
                if configuration.hasLocalSocks { ids.insert(descriptor.id) }
            case "tcp.local.http":
                if configuration.hasLocalHTTPProxy { ids.insert(descriptor.id) }
            default:
                break
            }
        }
        return ids
    }
}

public enum ConnectivityProbeCatalog {
    public static let unixSelfTestTimeout: TimeInterval = 2.0
    public static let localProbeTimeout: TimeInterval = 1.2
    public static let natPMPTimeout: TimeInterval = 10.0
    public static let upnpTimeout: TimeInterval = 12.0

    public static func matrix(configuration: ConnectivityProbeConfiguration) -> ConnectivityProbeMatrix {
        var descriptors: [ConnectivityProbeDescriptor] = []

        // Control group: a self-contained round trip that proves the probe path itself.
        descriptors.append(
            ConnectivityProbeDescriptor(
                id: "control.selftest.unix",
                category: .control,
                titleKey: "diagnostics.probe.control.selftest_unix",
                target: "AF_UNIX",
                timeoutSeconds: unixSelfTestTimeout,
                noteKey: "diagnostics.probe.note.control"
            )
        )

        // TCP: loopback VPN candidates (never 127.0.0.1), direct mapped hosts, custom and gateway variants.
        descriptors.append(
            ConnectivityProbeDescriptor(
                id: "tcp.loopback.rsd",
                category: .tcp,
                titleKey: "diagnostics.probe.tcp.loopback_rsd",
                target: "10.7.0.1:\(LoopbackRoute.rsdPort)",
                timeoutSeconds: localProbeTimeout,
                noteKey: "diagnostics.probe.note.loopback"
            )
        )
        descriptors.append(
            ConnectivityProbeDescriptor(
                id: "tcp.loopback.lockdown",
                category: .tcp,
                titleKey: "diagnostics.probe.tcp.loopback_lockdown",
                target: "10.7.0.1:\(LoopbackRoute.lockdownPort)",
                timeoutSeconds: localProbeTimeout,
                noteKey: "diagnostics.probe.note.loopback"
            )
        )
        descriptors.append(
            ConnectivityProbeDescriptor(
                id: "tcp.direct.lockdown",
                category: .tcp,
                titleKey: "diagnostics.probe.tcp.direct_lockdown",
                target: "device:\(LoopbackRoute.lockdownPort)",
                timeoutSeconds: localProbeTimeout,
                noteKey: "diagnostics.probe.note.direct"
            )
        )
        descriptors.append(
            ConnectivityProbeDescriptor(
                id: "tcp.custom",
                category: .tcp,
                titleKey: "diagnostics.probe.tcp.custom",
                target: configuration.hasCustomTCPTarget
                    ? "\(configuration.trimmedCustomTCPHost):\(configuration.customTCPPort)"
                    : "—",
                timeoutSeconds: localProbeTimeout,
                noteKey: "diagnostics.probe.note.custom"
            )
        )
        descriptors.append(
            ConnectivityProbeDescriptor(
                id: "tcp.local.socks5",
                category: .tcp,
                titleKey: "diagnostics.probe.tcp.local_socks",
                target: configuration.hasLocalSocks ? "127.0.0.1:\(configuration.localSocksPort)" : "—",
                timeoutSeconds: localProbeTimeout,
                noteKey: "diagnostics.probe.note.local_proxy"
            )
        )
        descriptors.append(
            ConnectivityProbeDescriptor(
                id: "tcp.local.http",
                category: .tcp,
                titleKey: "diagnostics.probe.tcp.local_http",
                target: configuration.hasLocalHTTPProxy ? "127.0.0.1:\(configuration.localHTTPProxyPort)" : "—",
                timeoutSeconds: localProbeTimeout,
                noteKey: "diagnostics.probe.note.local_proxy"
            )
        )
        descriptors.append(
            ConnectivityProbeDescriptor(
                id: "tcp.gateway.natpmp",
                category: .tcp,
                titleKey: "diagnostics.probe.tcp.natpmp",
                target: configuration.hasGateway ? "\(configuration.trimmedGatewayHost):5351" : "—",
                timeoutSeconds: natPMPTimeout,
                noteKey: "diagnostics.probe.note.gateway"
            )
        )
        descriptors.append(
            ConnectivityProbeDescriptor(
                id: "tcp.gateway.upnp",
                category: .tcp,
                titleKey: "diagnostics.probe.tcp.upnp",
                target: configuration.hasGateway ? "\(configuration.trimmedGatewayHost):1900" : "—",
                timeoutSeconds: upnpTimeout,
                noteKey: "diagnostics.probe.note.gateway"
            )
        )

        // Unix domain sockets actually used by the pairing stack.
        for entry in unixSocketTargets {
            descriptors.append(
                ConnectivityProbeDescriptor(
                    id: entry.id,
                    category: .unix,
                    titleKey: entry.titleKey,
                    target: entry.path,
                    timeoutSeconds: localProbeTimeout,
                    noteKey: "diagnostics.probe.note.unix"
                )
            )
        }

        // Mach services: presence is a real lookup, reachability needs an XPC implementation.
        for entry in machServiceTargets {
            descriptors.append(
                ConnectivityProbeDescriptor(
                    id: entry.id,
                    category: .mach,
                    titleKey: entry.titleKey,
                    target: entry.service,
                    timeoutSeconds: localProbeTimeout,
                    noteKey: "diagnostics.probe.note.mach_unavailable"
                )
            )
        }

        return ConnectivityProbeMatrix(descriptors: descriptors)
    }

    public struct UnixSocketTarget: Sendable, Equatable {
        public let id: String
        public let titleKey: String
        public let path: String
    }

    public struct MachServiceTarget: Sendable, Equatable {
        public let id: String
        public let titleKey: String
        public let service: String
    }

    public static let unixSocketTargets: [UnixSocketTarget] = [
        UnixSocketTarget(id: "unix.lockdown", titleKey: "diagnostics.probe.unix.lockdown", path: "/var/run/lockdown.sock"),
        UnixSocketTarget(id: "unix.usbmuxd", titleKey: "diagnostics.probe.unix.usbmuxd", path: "/var/run/usbmuxd"),
        UnixSocketTarget(id: "unix.coredevice", titleKey: "diagnostics.probe.unix.coredevice", path: "/var/run/com.apple.coredevice.diagnosticsd")
    ]

    public static let machServiceTargets: [MachServiceTarget] = [
        MachServiceTarget(id: "mach.siriactionsd", titleKey: "diagnostics.probe.mach.siriactionsd", service: "com.apple.siri.VoiceShortcuts.xpc"),
        MachServiceTarget(id: "mach.springboard", titleKey: "diagnostics.probe.mach.springboard", service: "com.apple.springboard"),
        MachServiceTarget(id: "mach.lockdownd", titleKey: "diagnostics.probe.mach.lockdownd", service: "com.apple.lockdownd"),
        MachServiceTarget(id: "mach.assertiond", titleKey: "diagnostics.probe.mach.assertiond", service: "com.apple.assertiond")
    ]

    /// Runs one probe. Results always describe what happened; nothing is synthesized.
    public static func run(
        descriptor: ConnectivityProbeDescriptor,
        configuration: ConnectivityProbeConfiguration,
        scratchDirectory: URL
    ) async -> ConnectivityProbeRawResult {
        switch descriptor.id {
        case "control.selftest.unix":
            return await ConnectivityProbeRunner.unixSelfTest(
                directory: scratchDirectory,
                timeoutSeconds: descriptor.timeoutSeconds
            )

        case "tcp.loopback.rsd", "tcp.loopback.lockdown":
            let port = descriptor.id.hasSuffix("rsd") ? LoopbackRoute.rsdPort : LoopbackRoute.lockdownPort
            let hosts = LoopbackRoute.candidateHosts(
                userConfigured: configuration.trimmedLoopbackHost.isEmpty ? [] : [configuration.trimmedLoopbackHost]
            )
            guard let host = await LoopbackRoute.firstReachable(in: hosts, port: port, timeout: descriptor.timeoutSeconds) else {
                return ConnectivityProbeRawResult(
                    state: .unreachable,
                    detail: "No loopback VPN gateway answered on port \(port).",
                    errorCode: "timeout"
                )
            }
            return ConnectivityProbeRawResult(
                state: .reached,
                detail: "\(host) answered on port \(port)."
            )

        case "tcp.direct.lockdown":
            let hosts = LoopbackRoute.directMappedHosts()
            guard !hosts.isEmpty else {
                return .unavailable("No non-loopback IPv4/IPv6 interface is available for a direct route.")
            }
            guard let host = await LoopbackRoute.firstDirectReachable(
                in: hosts,
                port: LoopbackRoute.lockdownPort,
                timeout: descriptor.timeoutSeconds
            ) else {
                return ConnectivityProbeRawResult(
                    state: .unreachable,
                    detail: "No directly mapped host accepted a lockdown connection.",
                    errorCode: "timeout"
                )
            }
            return ConnectivityProbeRawResult(
                state: .reached,
                detail: "Direct lockdown route \(host) answered."
            )

        case "tcp.custom":
            guard configuration.hasCustomTCPTarget else {
                return .unavailable("No custom host and port configured.")
            }
            return await ConnectivityProbeRunner.run(
                ConnectivityProbeRunner.Request(
                    host: configuration.trimmedCustomTCPHost,
                    port: UInt16(configuration.customTCPPort),
                    allowsLoopback: true,
                    timeoutSeconds: descriptor.timeoutSeconds
                )
            )

        case "tcp.local.socks5":
            guard configuration.hasLocalSocks else {
                return .unavailable("No local SOCKS5 port configured.")
            }
            return await ConnectivityProbeRunner.run(
                ConnectivityProbeRunner.Request(
                    host: "127.0.0.1",
                    port: UInt16(configuration.localSocksPort),
                    allowsLoopback: true,
                    timeoutSeconds: descriptor.timeoutSeconds,
                    payload: .data(ConnectivityProbeRunner.socks5Greeting())
                )
            )

        case "tcp.local.http":
            guard configuration.hasLocalHTTPProxy else {
                return .unavailable("No local HTTP proxy port configured.")
            }
            return await ConnectivityProbeRunner.run(
                ConnectivityProbeRunner.Request(
                    host: "127.0.0.1",
                    port: UInt16(configuration.localHTTPProxyPort),
                    allowsLoopback: true,
                    timeoutSeconds: descriptor.timeoutSeconds,
                    payload: .data(ConnectivityProbeRunner.httpProbeRequest(host: "127.0.0.1"))
                )
            )

        case "tcp.gateway.natpmp":
            guard configuration.hasGateway else {
                return .unavailable("No gateway address configured.")
            }
            return await ConnectivityProbeRunner.run(
                ConnectivityProbeRunner.Request(
                    host: configuration.trimmedGatewayHost,
                    port: 5351,
                    isUDP: true,
                    allowsLoopback: true,
                    timeoutSeconds: descriptor.timeoutSeconds,
                    payload: .data(ConnectivityProbeRunner.natPMPExternalAddressRequest())
                )
            )

        case "tcp.gateway.upnp":
            guard configuration.hasGateway else {
                return .unavailable("No gateway address configured.")
            }
            return await ConnectivityProbeRunner.run(
                ConnectivityProbeRunner.Request(
                    host: configuration.trimmedGatewayHost,
                    port: 1900,
                    isUDP: true,
                    allowsLoopback: true,
                    timeoutSeconds: descriptor.timeoutSeconds,
                    payload: .data(ConnectivityProbeRunner.ssdpSearchRequest())
                )
            )

        case "unix.lockdown", "unix.usbmuxd", "unix.coredevice":
            guard let target = unixSocketTargets.first(where: { $0.id == descriptor.id }) else {
                return .unavailable("Unknown Unix socket probe.")
            }
            var info = stat()
            guard Darwin.lstat(target.path, &info) == 0 else {
                return ConnectivityProbeRawResult(
                    state: .unavailable,
                    detail: "Socket path is not present on this system.",
                    errorCode: "enoent"
                )
            }
            guard (info.st_mode & S_IFMT) == S_IFSOCK else {
                return ConnectivityProbeRawResult(
                    state: .unavailable,
                    detail: "Path exists but is not a socket.",
                    errorCode: "notsock"
                )
            }
            return await ConnectivityProbeRunner.unixConnect(path: target.path, timeoutSeconds: descriptor.timeoutSeconds)

        case "mach.siriactionsd", "mach.springboard", "mach.lockdownd", "mach.assertiond":
            guard let target = machServiceTargets.first(where: { $0.id == descriptor.id }) else {
                return .unavailable("Unknown Mach probe.")
            }
            // Reachability would need an XPC transport this build does not
            // link. Report unavailable (not noResult) so the row is honest
            // before and after any attempted run.
            return .unavailable(String(
                format: NSLocalizedString("diagnostics.probe.mach.unavailable_detail", comment: ""),
                target.service
            ))

        default:
            return .unavailable("No probe implementation for \(descriptor.id).")
        }
    }
}
