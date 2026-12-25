import Darwin
import Foundation

public struct AppContainerRoots: Sendable, Hashable {
    public let deviceID: String
    public let applicationDataRoot: String
    public let pluginDataRoot: String
    public let appGroupRoot: String
    public let bundleRoot: String
    public let launchServicesStorePath: String?

    public init(
        deviceID: String = "local-device",
        applicationDataRoot: String = "/private/var/mobile/Containers/Data/Application",
        pluginDataRoot: String = "/private/var/mobile/Containers/Data/PluginKitPlugin",
        appGroupRoot: String = "/private/var/mobile/Containers/Shared/AppGroup",
        bundleRoot: String = "/private/var/containers/Bundle/Application",
        launchServicesStorePath: String? = nil
    ) {
        self.deviceID = deviceID
        self.applicationDataRoot = applicationDataRoot
        self.pluginDataRoot = pluginDataRoot
        self.appGroupRoot = appGroupRoot
        self.bundleRoot = bundleRoot
        self.launchServicesStorePath = launchServicesStorePath
    }
}

/// Resolves and isolates native iOS containers, App Groups, extensions, and LiveContainer guest instances.
/// Ported from Regitela `AppRestore.swift` (`findLiveContainerTargets`) and WQFiles `WQLaunchServices.m`.
public final class InstanceResolver: Sendable {
    public let roots: AppContainerRoots
    private let access: any AppContainerAccessProtocol

    public init(
        roots: AppContainerRoots = AppContainerRoots(),
        access: any AppContainerAccessProtocol = DirectPosixContainerAccess()
    ) {
        self.roots = roots
        self.access = access
    }

    /// Loads LaunchServices snapshot if a CSStore path is configured and readable.
    public func loadLaunchServicesSnapshot() -> LaunchServicesSnapshot {
        guard let storePath = roots.launchServicesStorePath,
              let snapshot = LaunchServicesStoreParser.loadSnapshot(from: storePath) else {
            return .empty
        }
        return snapshot
    }

    /// Resolves all installed instances (native + LiveContainer guests, optionally extensions and App Groups).
    /// Native and LiveContainer instances sharing the same `bundleID` are ALWAYS kept distinct and isolated.
    public func resolveAllInstances(
        includeExtensions: Bool = false,
        includeGroups: Bool = false,
        cancellation: AppCancellationToken? = nil
    ) throws -> [AppInstance] {
        let ls = loadLaunchServicesSnapshot()
        let nativeGroups = discoverNativeAppGroups(ls: ls)
        let bundlePathsByID = discoverBundlePaths(ls: ls)
        let extensionsByParent = discoverExtensionsByParent(ls: ls)

        var instances: [AppInstance] = []
        var liveContainerHosts: [(hostID: String, path: String)] = []

        // 1. Native application containers
        let appContainerPaths = enumeratedContainerPaths(
            root: roots.applicationDataRoot,
            lsFallbackMarker: "/Data/Application/",
            ls: ls
        )
        for path in appContainerPaths {
            if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
            guard let (bundleID, source) = readContainerIdentifier(at: path, isGroup: false, ls: ls) else {
                continue
            }
            let canonical = AppPathSafety.canonicalPath(path)
            let identity = inspectContainerIdentity(at: canonical)
            let displayName = resolveDisplayName(
                bundleID: bundleID,
                bundlePath: bundlePathsByID[bundleID],
                ls: ls
            )
            let matchedGroups = matchNativeGroups(for: bundleID, availableGroups: nativeGroups)
            let instance = AppInstance(
                deviceID: roots.deviceID,
                bundleID: bundleID,
                displayName: displayName,
                origin: .native,
                containerKind: .application,
                dataContainerPath: canonical,
                bundlePath: bundlePathsByID[bundleID],
                appGroupPaths: matchedGroups,
                extensionPaths: extensionsByParent[bundleID] ?? [],
                dataIdentity: identity,
                metadataSource: source
            )
            instances.append(instance)

            if bundleID.lowercased().contains("livecontainer") {
                liveContainerHosts.append((hostID: bundleID, path: canonical))
            }
        }

        // 2. LiveContainer guest instances (both host-local and shared-group guest folders)
        let lcSharedGroup = findLiveContainerSharedGroup(nativeGroups: nativeGroups)
        let guestInstances = discoverLiveContainerGuests(
            hosts: liveContainerHosts,
            sharedGroupPath: lcSharedGroup,
            ls: ls,
            cancellation: cancellation
        )
        instances.append(contentsOf: guestInstances)

        // 3. Optional extension containers
        if includeExtensions {
            let pluginPaths = enumeratedContainerPaths(
                root: roots.pluginDataRoot,
                lsFallbackMarker: "/Data/PluginKitPlugin/",
                ls: ls
            )
            for path in pluginPaths {
                if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
                guard let (bundleID, source) = readContainerIdentifier(at: path, isGroup: false, ls: ls) else {
                    continue
                }
                let canonical = AppPathSafety.canonicalPath(path)
                let identity = inspectContainerIdentity(at: canonical)
                let displayName = LaunchServicesStoreParser.resolveDisplayName(bundleID: bundleID, snapshot: ls) ?? bundleID
                instances.append(AppInstance(
                    deviceID: roots.deviceID,
                    bundleID: bundleID,
                    displayName: displayName,
                    origin: .native,
                    containerKind: .pluginKitPlugin,
                    dataContainerPath: canonical,
                    dataIdentity: identity,
                    metadataSource: source
                ))
            }
        }

        // 4. Optional standalone App Group containers
        if includeGroups {
            for (groupID, groupPath) in nativeGroups.sorted(by: { $0.key < $1.key }) {
                if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
                let canonical = AppPathSafety.canonicalPath(groupPath)
                let identity = inspectContainerIdentity(at: canonical)
                instances.append(AppInstance(
                    deviceID: roots.deviceID,
                    bundleID: groupID,
                    displayName: groupID,
                    origin: .native,
                    containerKind: .appGroup,
                    dataContainerPath: canonical,
                    dataIdentity: identity,
                    metadataSource: .containerMetadata
                ))
            }
        }

        return instances
    }

    /// Resolves all isolated instances (native + every LiveContainer guest) matching `bundleID`.
    public func resolveInstances(
        forBundleID bundleID: String,
        requestedGroups: [String] = []
    ) throws -> [AppInstance] {
        guard AppPathSafety.isValidBundleID(bundleID) else {
            throw AppEngineError.invalidBundleID(bundleID)
        }
        let ls = loadLaunchServicesSnapshot()
        let nativeGroups = discoverNativeAppGroups(ls: ls)
        let bundlePathsByID = discoverBundlePaths(ls: ls)

        var results: [AppInstance] = []
        var liveContainerHosts: [(hostID: String, path: String)] = []

        let appContainerPaths = enumeratedContainerPaths(
            root: roots.applicationDataRoot,
            lsFallbackMarker: "/Data/Application/",
            ls: ls
        )
        for path in appContainerPaths {
            guard let (id, source) = readContainerIdentifier(at: path, isGroup: false, ls: ls) else { continue }
            let canonical = AppPathSafety.canonicalPath(path)
            if id.lowercased().contains("livecontainer") {
                liveContainerHosts.append((hostID: id, path: canonical))
            }
            if id == bundleID {
                let identity = inspectContainerIdentity(at: canonical)
                var groups = matchNativeGroups(for: bundleID, availableGroups: nativeGroups)
                for reqGroup in requestedGroups {
                    if let found = nativeGroups[reqGroup] {
                        groups[reqGroup] = AppPathSafety.canonicalPath(found)
                    }
                }
                let displayName = resolveDisplayName(
                    bundleID: bundleID,
                    bundlePath: bundlePathsByID[bundleID],
                    ls: ls
                )
                results.append(AppInstance(
                    deviceID: roots.deviceID,
                    bundleID: bundleID,
                    displayName: displayName,
                    origin: .native,
                    containerKind: .application,
                    dataContainerPath: canonical,
                    bundlePath: bundlePathsByID[bundleID],
                    appGroupPaths: groups,
                    dataIdentity: identity,
                    metadataSource: source
                ))
            }
        }

        // App Group direct lookup
        if AppPathSafety.isGroupID(bundleID), let groupPath = nativeGroups[bundleID] {
            let canonical = AppPathSafety.canonicalPath(groupPath)
            results.append(AppInstance(
                deviceID: roots.deviceID,
                bundleID: bundleID,
                displayName: bundleID,
                origin: .native,
                containerKind: .appGroup,
                dataContainerPath: canonical,
                dataIdentity: inspectContainerIdentity(at: canonical),
                metadataSource: .containerMetadata
            ))
        }

        // LiveContainer guests matching bundleID
        let lcSharedGroup = findLiveContainerSharedGroup(nativeGroups: nativeGroups)
        let guests = discoverLiveContainerGuests(
            hosts: liveContainerHosts,
            sharedGroupPath: lcSharedGroup,
            ls: ls,
            filterBundleID: bundleID,
            requestedGroups: requestedGroups,
            cancellation: nil
        )
        results.append(contentsOf: guests)

        return results
    }

    /// Re-verifies target container path, symlink ancestry, (dev, ino) identity, and on-disk identifier before any mutation.
    /// Prevents writing through stale UUIDs or across native/LiveContainer boundaries (REG-051 / REG-052).
    public func validateInstance(_ instance: AppInstance) throws -> ContainerFileIdentity {
        let canonical = AppPathSafety.canonicalPath(instance.dataContainerPath)
        guard AppPathSafety.hasNoSymlinkAncestry(canonical, allowMissingFinal: false) else {
            throw AppEngineError.containerIdentityMismatch("Container has unsafe symlink ancestry: \(instance.dataContainerPath)")
        }
        guard case .success(let st) = PosixStat.lstat(path: canonical), st.isDirectory else {
            throw AppEngineError.containerIdentityMismatch("Container missing or not a directory: \(canonical)")
        }

        if let expected = instance.dataIdentity {
            guard st.device == expected.device && st.inode == expected.inode else {
                throw AppEngineError.containerIdentityMismatch(
                    "Container inode/device changed for \(instance.bundleID) (\(instance.instanceID))"
                )
            }
        }

        switch instance.origin {
        case .liveContainer(_, _, _, _, _, _):
            let infoPath = (canonical as NSString).appendingPathComponent("LCContainerInfo.plist")
            guard let dict = NSDictionary(contentsOfFile: infoPath) as? [String: Any],
                  let actualBundleID = dict["appIdentifier"] as? String else {
                throw AppEngineError.containerIdentityMismatch("Missing or unreadable LCContainerInfo.plist at \(canonical)")
            }
            guard actualBundleID == instance.bundleID else {
                throw AppEngineError.instanceIsolationViolation(expected: instance.bundleID, actual: actualBundleID)
            }
        case .native:
            // Must NOT be a LiveContainer guest directory masquerading as native.
            let lcMarker = (canonical as NSString).appendingPathComponent("LCContainerInfo.plist")
            if FileManager.default.fileExists(atPath: lcMarker) {
                throw AppEngineError.instanceIsolationViolation(
                    expected: "native:\(instance.bundleID)",
                    actual: "livecontainer:\(canonical)"
                )
            }
            let ls = loadLaunchServicesSnapshot()
            if let (actualID, _) = readContainerIdentifier(at: canonical, isGroup: instance.isGroupContainer, ls: ls),
               actualID != instance.bundleID {
                throw AppEngineError.instanceIsolationViolation(expected: instance.bundleID, actual: actualID)
            }
        }

        return ContainerFileIdentity(
            device: st.device,
            inode: st.inode,
            mode: st.fileType,
            canonicalPath: canonical
        )
    }

    // MARK: - LiveContainer Discovery (Regitela AppRestore.swift)

    private func isLiveContainerGroupIdentifier(_ identifier: String) -> Bool {
        let lower = identifier.lowercased()
        return lower.contains("livecontainer") || lower.contains("sidestore") || lower.contains("altstore")
    }

    private func findLiveContainerSharedGroup(nativeGroups: [String: String]) -> String? {
        let fm = FileManager.default
        for (groupID, groupPath) in nativeGroups.sorted(by: { $0.key < $1.key }) {
            guard isLiveContainerGroupIdentifier(groupID) else { continue }
            guard access.ensureAccess(to: groupPath) else { continue }
            let lcDir = (groupPath as NSString).appendingPathComponent("LiveContainer")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: lcDir, isDirectory: &isDir), isDir.boolValue {
                return AppPathSafety.canonicalPath(groupPath)
            }
        }
        return nil
    }

    private func discoverLiveContainerGuests(
        hosts: [(hostID: String, path: String)],
        sharedGroupPath: String?,
        ls: LaunchServicesSnapshot,
        filterBundleID: String? = nil,
        requestedGroups: [String] = [],
        cancellation: AppCancellationToken?
    ) -> [AppInstance] {
        guard !hosts.isEmpty else { return [] }
        let fm = FileManager.default
        var guests: [AppInstance] = []
        var seenGuestPaths = Set<String>()

        func scanFolder(hostID: String, hostDataPath: String, guestRoot: String) {
            guard access.ensureAccess(to: guestRoot) else { return }
            guard let uuids = try? fm.contentsOfDirectory(atPath: guestRoot) else { return }
            for uuid in uuids.sorted() {
                if cancellation?.isCancelled == true { return }
                if uuid.hasPrefix(".") { continue }
                let guestPath = AppPathSafety.canonicalPath((guestRoot as NSString).appendingPathComponent(uuid))
                guard !seenGuestPaths.contains(guestPath) else { continue }
                let infoPath = (guestPath as NSString).appendingPathComponent("LCContainerInfo.plist")
                guard let info = NSDictionary(contentsOfFile: infoPath) as? [String: Any],
                      let appIdentifier = info["appIdentifier"] as? String,
                      AppPathSafety.isValidBundleID(appIdentifier) else {
                    continue
                }
                if let filterBundleID, appIdentifier != filterBundleID {
                    continue
                }
                seenGuestPaths.insert(guestPath)

                let isolateAppGroup = (info["isolateAppGroup"] as? Bool) ?? false
                let instanceName = (info["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? uuid

                let groupBase: String
                if isolateAppGroup {
                    groupBase = (guestPath as NSString).appendingPathComponent("LCAppGroup")
                } else if let sharedGroupPath {
                    groupBase = (sharedGroupPath as NSString).appendingPathComponent("LiveContainer/Data/AppGroup")
                } else {
                    groupBase = (hostDataPath as NSString).appendingPathComponent("Documents/Data/AppGroup")
                }

                var groupPaths: [String: String] = [:]
                if let existingGroupDirs = try? fm.contentsOfDirectory(atPath: groupBase) {
                    for groupID in existingGroupDirs.sorted() where AppPathSafety.isGroupID(groupID) {
                        if isolateAppGroup || AppPathSafety.groupRelation(groupID: groupID, bundleID: appIdentifier) > 0 {
                            groupPaths[groupID] = AppPathSafety.canonicalPath((groupBase as NSString).appendingPathComponent(groupID))
                        }
                    }
                }
                for reqGroup in requestedGroups where AppPathSafety.isGroupID(reqGroup) {
                    groupPaths[reqGroup] = AppPathSafety.canonicalPath((groupBase as NSString).appendingPathComponent(reqGroup))
                }

                let displayName = LaunchServicesStoreParser.resolveDisplayName(bundleID: appIdentifier, snapshot: ls)
                    ?? instanceName

                let origin = AppInstanceOrigin.liveContainer(
                    hostID: hostID,
                    hostDataPath: hostDataPath,
                    instanceName: instanceName,
                    instanceUUID: uuid,
                    sharedGroupRoot: sharedGroupPath,
                    isolateAppGroup: isolateAppGroup
                )
                let identity = inspectContainerIdentity(at: guestPath)
                guests.append(AppInstance(
                    deviceID: roots.deviceID,
                    bundleID: appIdentifier,
                    displayName: displayName,
                    origin: origin,
                    containerKind: .application,
                    dataContainerPath: guestPath,
                    appGroupPaths: groupPaths,
                    dataIdentity: identity,
                    metadataSource: .liveContainerInfo
                ))
            }
        }

        for host in hosts {
            let localAppsFolder = (host.path as NSString).appendingPathComponent("Documents/Data/Application")
            scanFolder(hostID: host.hostID, hostDataPath: host.path, guestRoot: localAppsFolder)
        }
        if let sharedGroupPath, let primaryHost = hosts.first {
            let sharedAppsFolder = (sharedGroupPath as NSString).appendingPathComponent("LiveContainer/Data/Application")
            scanFolder(hostID: primaryHost.hostID, hostDataPath: primaryHost.path, guestRoot: sharedAppsFolder)
        }

        return guests
    }

    // MARK: - Container Inspection Helpers

    private func enumeratedContainerPaths(
        root: String,
        lsFallbackMarker: String,
        ls: LaunchServicesSnapshot
    ) -> [String] {
        var found = Set<String>()
        if access.ensureAccess(to: root) {
            for path in access.listContainerPaths(in: root) {
                found.insert(AppPathSafety.canonicalPath(path))
            }
        }
        for lsPath in ls.allContainerPaths where lsPath.contains(lsFallbackMarker) {
            let canonical = AppPathSafety.canonicalPath(lsPath)
            if FileManager.default.fileExists(atPath: canonical) {
                found.insert(canonical)
            }
        }
        return found.sorted()
    }

    private func discoverNativeAppGroups(ls: LaunchServicesSnapshot) -> [String: String] {
        var groups: [String: String] = [:]
        let paths = enumeratedContainerPaths(
            root: roots.appGroupRoot,
            lsFallbackMarker: "/Shared/AppGroup/",
            ls: ls
        )
        for path in paths {
            if let (groupID, _) = readContainerIdentifier(at: path, isGroup: true, ls: ls),
               AppPathSafety.isValidBundleID(groupID) {
                groups[groupID] = AppPathSafety.canonicalPath(path)
            }
        }
        return groups
    }

    private func discoverBundlePaths(ls: LaunchServicesSnapshot) -> [String: String] {
        var map = ls.bundlePaths
        let fm = FileManager.default
        if access.ensureAccess(to: roots.bundleRoot) {
            for container in access.listContainerPaths(in: roots.bundleRoot) {
                guard let children = try? fm.contentsOfDirectory(atPath: container) else { continue }
                for child in children where child.hasSuffix(".app") {
                    let appPath = (container as NSString).appendingPathComponent(child)
                    let infoPath = (appPath as NSString).appendingPathComponent("Info.plist")
                    if let plist = NSDictionary(contentsOfFile: infoPath) as? [String: Any],
                       let bid = plist["CFBundleIdentifier"] as? String,
                       AppPathSafety.isValidBundleID(bid),
                       map[bid] == nil {
                        map[bid] = AppPathSafety.canonicalPath(appPath)
                    }
                }
            }
        }
        return map
    }

    private func discoverExtensionsByParent(ls: LaunchServicesSnapshot) -> [String: [String]] {
        var byParent: [String: [String]] = [:]
        let paths = enumeratedContainerPaths(
            root: roots.pluginDataRoot,
            lsFallbackMarker: "/Data/PluginKitPlugin/",
            ls: ls
        )
        for path in paths {
            guard let (extID, _) = readContainerIdentifier(at: path, isGroup: false, ls: ls) else { continue }
            let parts = extID.split(separator: ".")
            guard parts.count >= 3 else { continue }
            let parentID = parts.dropLast().joined(separator: ".")
            byParent[parentID, default: []].append(AppPathSafety.canonicalPath(path))
        }
        return byParent
    }

    private func matchNativeGroups(for bundleID: String, availableGroups: [String: String]) -> [String: String] {
        var matched: [String: String] = [:]
        for (groupID, path) in availableGroups {
            if AppPathSafety.groupRelation(groupID: groupID, bundleID: bundleID) >= 1 {
                matched[groupID] = path
            }
        }
        return matched
    }

    private func readContainerIdentifier(
        at containerPath: String,
        isGroup: Bool,
        ls: LaunchServicesSnapshot
    ) -> (String, AppMetadataSource)? {
        // 1. Container metadata plist (.com.apple.mobile_container_manager.metadata.plist)
        let metadataPath = (containerPath as NSString).appendingPathComponent(AppPathSafety.containerMetadataFileName)
        if let plist = NSDictionary(contentsOfFile: metadataPath) as? [String: Any],
           let identifier = plist["MCMMetadataIdentifier"] as? String,
           AppPathSafety.isValidBundleID(identifier) {
            return (identifier, .containerMetadata)
        }

        // 2. Extended attribute com.apple.containermanager.identifier
        if let xattrID = AppPathSafety.readExtendedAttribute(
            path: containerPath,
            name: "com.apple.containermanager.identifier"
        ), AppPathSafety.isValidBundleID(xattrID) {
            return (xattrID, .extendedAttribute)
        }

        // 3. LaunchServices CSStore2 mapping
        let canonical = AppPathSafety.canonicalPath(containerPath)
        if isGroup {
            if let groupID = ls.groupContainerToGroupID[canonical] ?? ls.groupContainerToGroupID[canonical.uppercased()] {
                return (groupID, .csStore)
            }
        } else {
            if let bundleID = ls.containerToBundleID[canonical] {
                return (bundleID, .csStore)
            }
        }

        return nil
    }

    private func resolveDisplayName(
        bundleID: String,
        bundlePath: String?,
        ls: LaunchServicesSnapshot
    ) -> String {
        if let fromLS = LaunchServicesStoreParser.resolveDisplayName(bundleID: bundleID, snapshot: ls) {
            return fromLS
        }
        if let bundlePath {
            let infoPath = (bundlePath as NSString).appendingPathComponent("Info.plist")
            if let info = NSDictionary(contentsOfFile: infoPath) as? [String: Any] {
                if let display = info["CFBundleDisplayName"] as? String,
                   let safe = LaunchServicesStoreParser.sanitizeDisplayName(display) {
                    return safe
                }
                if let name = info["CFBundleName"] as? String,
                   let safe = LaunchServicesStoreParser.sanitizeDisplayName(name) {
                    return safe
                }
            }
        }
        return bundleID
    }

    private func inspectContainerIdentity(at path: String) -> ContainerFileIdentity? {
        guard case .success(let st) = PosixStat.lstat(path: path), st.isDirectory else { return nil }
        return ContainerFileIdentity(
            device: st.device,
            inode: st.inode,
            mode: st.fileType,
            canonicalPath: path
        )
    }
}
