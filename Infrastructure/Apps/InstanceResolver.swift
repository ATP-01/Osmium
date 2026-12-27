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

    /// Stage 47: a group target path is a field that
    /// reaches purge/copy, so it is validated against the
    /// roots discovery actually produces before any live
    /// mutation. A persisted/forged instance could otherwise
    /// point a group restore at any directory the grant can
    /// write (another app's container, the backup root) and
    /// exactRestore would purge it. Native groups live
    /// directly under the AppGroup root and, when they
    /// exist, carry the group's identifier; LiveContainer
    /// groups live under the guest/host/shared AppGroup
    /// bases named by the group ID.
    public func isValidGroupTargetPath(
        _ path: String, groupID: String,
        for instance: AppInstance
    ) -> Bool {
        guard AppPathSafety.isGroupID(groupID),
              AppPathSafety.hasNoSymlinkAncestry(
                path, allowMissingFinal: true) else {
            return false
        }
        let canonical = AppPathSafety.canonicalPath(path)
        let parent = (canonical as NSString)
            .deletingLastPathComponent
        let final = (canonical as NSString).lastPathComponent
        guard !final.isEmpty, final != ".", final != ".." else {
            return false
        }
        switch instance.origin {
        case .native:
            let root = AppPathSafety.canonicalPath(
                roots.appGroupRoot)
            guard parent.lowercased() == root.lowercased()
            else { return false }
            if case .success(let st) =
                PosixStat.lstat(path: canonical) {
                guard st.isDirectory,
                      let identifier = readContainerIdentifier(
                        at: canonical, isGroup: true,
                        ls: loadLaunchServicesSnapshot())?.0,
                      identifier.lowercased()
                        == groupID.lowercased() else {
                    return false
                }
            } else {
                // Stage 48: a missing native group container
                // is created by the restore, so its name must
                // be the UUID shape discovery produces — an
                // arbitrary final component planted a junk
                // directory in the AppGroup root and restored
                // into it as if it were the group container.
                guard UUID(uuidString: final) != nil else {
                    return false
                }
            }
            return true
        case .liveContainer(
            let hostID, let hostDataPath, _, _,
            let sharedGroupRoot, _):
            guard final.lowercased() == groupID.lowercased()
            else { return false }
            // Stage 48: the host/shared bases derive from
            // instance-record fields, so they are validated
            // against discovery roots too — a forged record
            // pointing hostDataPath at another app's
            // container made its Documents/Data/AppGroup a
            // "valid" group base and exactRestore purged
            // there. The guest-local base sits under the
            // identity-validated guest container itself.
            var bases = [
                (instance.dataContainerPath as NSString)
                    .appendingPathComponent("LCAppGroup")
            ]
            if isDiscoveryContainer(
                hostDataPath,
                under: roots.applicationDataRoot,
                identifierMatches: {
                    $0.lowercased() == hostID.lowercased()
                        && $0.lowercased()
                            .contains("livecontainer")
                }) {
                bases.append(
                    (hostDataPath as NSString)
                        .appendingPathComponent(
                            "Documents/Data/AppGroup"))
            }
            if let sharedGroupRoot,
               isDiscoveryContainer(
                sharedGroupRoot,
                under: roots.appGroupRoot, isGroup: true,
                identifierMatches: {
                    isLiveContainerGroupIdentifier($0)
                }) {
                bases.append(
                    (sharedGroupRoot as NSString)
                        .appendingPathComponent(
                            "LiveContainer/Data/AppGroup"))
            }
            return bases.contains {
                AppPathSafety.canonicalPath($0).lowercased()
                    == parent.lowercased()
            }
        }
    }

    /// A container path discovery could have produced: a
    /// direct child of `root`, no symlink ancestry, existing
    /// as a directory whose identifier satisfies the match.
    /// Used to validate instance-record fields (LiveContainer
    /// host/shared roots) before they anchor a purge/copy
    /// base (stage 48).
    private func isDiscoveryContainer(
        _ path: String, under root: String,
        isGroup: Bool = false,
        identifierMatches: (String) -> Bool
    ) -> Bool {
        guard AppPathSafety.hasNoSymlinkAncestry(
            path, allowMissingFinal: false) else {
            return false
        }
        let canonical = AppPathSafety.canonicalPath(path)
        let parent = (canonical as NSString)
            .deletingLastPathComponent
        guard parent.lowercased()
                == AppPathSafety.canonicalPath(root)
                    .lowercased(),
              case .success(let st) =
                PosixStat.lstat(path: canonical),
              st.isDirectory,
              let identifier = readContainerIdentifier(
                at: canonical, isGroup: isGroup,
                ls: loadLaunchServicesSnapshot())?.0
        else { return false }
        return identifierMatches(identifier)
    }

    /// Resolves all installed instances (native + LiveContainer guests, optionally extensions and App Groups).
    /// Native and LiveContainer instances sharing the same `bundleID` are ALWAYS kept distinct and isolated.
    public func resolveAllInstances(
        includeExtensions: Bool = false,
        includeGroups: Bool = false,
        cancellation: AppCancellationToken? = nil
    ) throws -> [AppInstance] {
        try resolveAllInstancesWithDiagnostics(
            includeExtensions: includeExtensions,
            includeGroups: includeGroups,
            cancellation: cancellation
        ).instances
    }

    /// `resolveAllInstances` plus application-container
    /// enumeration diagnostics: containers that were listed but
    /// whose identity could not be read are omitted from
    /// `instances`, and callers that report scan completeness
    /// (the plain-path cache scan, mirroring the FD
    /// enumeration's identity-unreadable count) must count them
    /// instead of presenting their absence as proof an app is
    /// not installed or has no cache.
    public func resolveAllInstancesWithDiagnostics(
        includeExtensions: Bool = false,
        includeGroups: Bool = false,
        cancellation: AppCancellationToken? = nil
    ) throws -> (
        instances: [AppInstance],
        listedApplicationContainers: Int,
        identityUnreadable: Int,
        liveContainerGuestsUnreadable: Int
    ) {
        let ls = loadLaunchServicesSnapshot()
        let groupDiscovery = discoverNativeAppGroups(ls: ls)
        let nativeGroups = groupDiscovery.groups
        let bundlePathsByID = discoverBundlePaths(ls: ls)
        let extensionsByParent = discoverExtensionsByParent(ls: ls)

        var instances: [AppInstance] = []
        var liveContainerHosts: [(hostID: String, path: String)] = []

        // 1. Native application containers
        let appEnumeration = enumeratedContainerPaths(
            root: roots.applicationDataRoot,
            lsFallbackMarker: "/Data/Application/",
            ls: ls
        )
        let appContainerPaths = appEnumeration.paths
        // Stage 40: a root that cannot be listed at all is
        // unchecked, not empty. Enumeration returned only the
        // LaunchServices fallback (or nothing) and the catalog /
        // plain scan still read complete, so absence and
        // uniqueness verdicts over it were guesses — the same
        // fake-complete shape stage 39 closed per container.
        var identityUnreadable = appEnumeration.rootUnreadable
            ? 1 : 0
        var listedApplicationContainers = 0
        for path in appContainerPaths {
            if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
            // Identity before identifier (stage 28): a container
            // replaced between the two reads then pairs the old
            // identity with the new bundle ID, and the plain
            // scan's identity check reads it limited. The
            // reverse order paired the old bundle ID with the
            // new identity, which every later check accepted.
            let canonicalPath = AppPathSafety.canonicalPath(path)
            let capturedIdentity = inspectContainerIdentity(
                at: canonicalPath)
            guard let (bundleID, source) = readContainerIdentifier(at: path, isGroup: false, ls: ls) else {
                // Only a UUID-named directory can be an app
                // container (stage 25, mirroring the FD
                // enumeration and ContainerIdentity): a stray
                // file or junk directory under the root is not
                // an identity-unreadable container, and counting
                // it made every plain scan incomplete (and every
                // intent clean partial) forever. A readable
                // identity still counts below whatever the
                // directory is named (fixture containers).
                let name = (path as NSString).lastPathComponent
                if UUID(uuidString: name) != nil {
                    switch PosixStat.lstat(path: path) {
                    case .success(let st) where st.isDirectory:
                        identityUnreadable += 1
                        listedApplicationContainers += 1
                    case .success:
                        // Proven non-directory (stray file or
                        // symlink): not a container.
                        break
                    case .failure(let err)
                    where err.posixErrno == ENOENT
                        || err.posixErrno == ENOTDIR:
                        // Vanished after listing: proven absent.
                        break
                    case .failure:
                        // Stage 26: lstat itself failed (EACCES
                        // under a plain path the extension does
                        // not cover, EMFILE, ...). That proves
                        // nothing about the entry — counting it
                        // as a stray made the scan read completed
                        // over a container nobody identified.
                        identityUnreadable += 1
                        listedApplicationContainers += 1
                    }
                }
                continue
            }
            listedApplicationContainers += 1
            let canonical = canonicalPath
            let identity = capturedIdentity
            // Stage 29: identifier without identity is not an
            // identified container (see FD enumeration): the
            // cleaner scan would adopt whatever identity the
            // path held by then. Omit and count it; a
            // LiveContainer host still registers for guest
            // discovery, which does not depend on its identity.
            guard identity != nil else {
                identityUnreadable += 1
                if bundleID.lowercased().contains("livecontainer") {
                    liveContainerHosts.append(
                        (hostID: bundleID, path: canonical))
                }
                continue
            }
            let displayName = resolveDisplayName(
                bundleID: bundleID,
                bundlePath: Self.caseInsensitiveValue(bundlePathsByID, for: bundleID),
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
                bundlePath: Self.caseInsensitiveValue(bundlePathsByID, for: bundleID),
                appGroupPaths: matchedGroups,
                extensionPaths: Self.caseInsensitiveValue(extensionsByParent, for: bundleID) ?? [],
                dataIdentity: identity,
                metadataSource: source
            )
            instances.append(instance)

            if bundleID.lowercased().contains("livecontainer") {
                liveContainerHosts.append((hostID: bundleID, path: canonical))
            }
        }

        // 2. LiveContainer guest instances (both host-local and shared-group guest folders)
        let lcSharedGroups = findLiveContainerSharedGroups(nativeGroups: nativeGroups)
        let guestDiscovery = discoverLiveContainerGuests(
            hosts: liveContainerHosts,
            sharedGroups: lcSharedGroups.groups,
            ls: ls,
            cancellation: cancellation
        )
        instances.append(contentsOf: guestDiscovery.guests)
        // Stage 55: guest-folder scanning stops on
        // cancellation without counting the unvisited
        // guests unreadable; with extensions/groups out of
        // scope nothing re-checked the token, so a cancelled
        // enumeration returned a partial guest list that
        // read complete (and armed the catalog coalesce).
        if cancellation?.isCancelled == true {
            throw AppEngineError.cancelled
        }

        // 3. Optional extension containers
        if includeExtensions {
            let pluginEnumeration = enumeratedContainerPaths(
                root: roots.pluginDataRoot,
                lsFallbackMarker: "/Data/PluginKitPlugin/",
                ls: ls
            )
            let pluginPaths = pluginEnumeration.paths
            if pluginEnumeration.rootUnreadable {
                identityUnreadable += 1
            }
            for path in pluginPaths {
                if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
                // Identity before identifier (stage 37, as
                // native stage 28): the reverse paired the old
                // bundle ID with a replacement container's
                // identity, which every later check accepted.
                let canonical = AppPathSafety.canonicalPath(path)
                let identity = inspectContainerIdentity(at: canonical)
                guard let (bundleID, source) = readContainerIdentifier(at: path, isGroup: false, ls: ls),
                      // Stage 38: identifier without identity is
                      // not an identified container (stage 29
                      // native/FD rule) — extensions and groups
                      // below appended it anyway, and
                      // validateInstance then had no inode to
                      // pin a replacement against.
                      identity != nil else {
                    // Stage 39: an omitted UUID-named extension
                    // container is unchecked, not absent; count
                    // it so catalog completeness (and any
                    // uniqueness verdict over it) stays honest.
                    if UUID(uuidString:
                        (path as NSString).lastPathComponent)
                        != nil {
                        identityUnreadable += 1
                    }
                    continue
                }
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
            // Stage 39: group discovery silently omits a
            // UUID-named group container whose identifier
            // could not be read; count those unchecked
            // containers like identity-unreadable app ones,
            // or a group lookup over this list reads a fake
            // not-found / unique verdict.
            // Root-unlistable / duplicate group containers
            // (stage 40, counted in discovery): unchecked
            // groups, exactly like the per-container count
            // below. Only when groups are in scope — the
            // cleaner never walks them, so a refused group
            // root must not poison its completed verdict.
            identityUnreadable += groupDiscovery.unreadable
            let discoveredGroupPaths = Set(
                nativeGroups.values.map {
                    AppPathSafety.canonicalPath($0).lowercased()
                })
            for path in enumeratedContainerPaths(
                root: roots.appGroupRoot,
                lsFallbackMarker: "/Shared/AppGroup/",
                ls: ls
            ).paths where UUID(uuidString:
                    (path as NSString).lastPathComponent) != nil
                && !discoveredGroupPaths.contains(
                    AppPathSafety.canonicalPath(path)
                        .lowercased())
                && !groupDiscovery.duplicatePaths.contains(
                    AppPathSafety.canonicalPath(path)
                        .lowercased()) {
                identityUnreadable += 1
            }
            for (groupID, groupPath) in nativeGroups.sorted(by: { $0.key < $1.key }) {
                if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
                let canonical = AppPathSafety.canonicalPath(groupPath)
                let identity = inspectContainerIdentity(at: canonical)
                // Stage 38: discovery read the identifier
                // before this identity existed, so re-read it
                // after capturing identity (identity-before-
                // identifier, stage 28/37) and omit on a
                // mismatch or a missing identity (stage 29):
                // otherwise a replacement group container
                // inherited the old group ID with a fresh
                // identity every later check accepted.
                guard identity != nil,
                      let (actualID, _) = readContainerIdentifier(
                          at: canonical, isGroup: true, ls: ls),
                      actualID.lowercased() == groupID.lowercased()
                else {
                    identityUnreadable += 1
                    continue
                }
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

        return (
            instances: instances,
            listedApplicationContainers: listedApplicationContainers,
            identityUnreadable: identityUnreadable,
            liveContainerGuestsUnreadable: guestDiscovery.unreadable
                + lcSharedGroups.unreadable
        )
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
        let nativeGroups = discoverNativeAppGroups(ls: ls).groups
        let bundlePathsByID = discoverBundlePaths(ls: ls)

        var results: [AppInstance] = []
        var liveContainerHosts: [(hostID: String, path: String)] = []

        let appContainerPaths = enumeratedContainerPaths(
            root: roots.applicationDataRoot,
            lsFallbackMarker: "/Data/Application/",
            ls: ls
        ).paths
        for path in appContainerPaths {
            // Identity before identifier (stage 37, as native
            // stage 28 in resolveAll): identifier-first paired
            // the requested bundle ID with a replacement
            // container's identity.
            let canonical = AppPathSafety.canonicalPath(path)
            let identity = inspectContainerIdentity(at: canonical)
            guard let (id, source) = readContainerIdentifier(at: path, isGroup: false, ls: ls) else { continue }
            if id.lowercased().contains("livecontainer") {
                liveContainerHosts.append((hostID: id, path: canonical))
            }
            // Bundle IDs are case-insensitive in practice
            // (stage 30/31): a case-variant request is the same
            // app, not a not-found. The instance carries the
            // on-disk spelling.
            // Stage 39: identifier without identity is not an
            // identified container (stage 29/38 rule) — this
            // branch appended it anyway, and validateInstance
            // then had no inode to pin a replacement against.
            if identity != nil,
               id.lowercased() == bundleID.lowercased() {
                var groups = matchNativeGroups(for: id, availableGroups: nativeGroups)
                for reqGroup in requestedGroups {
                    // Case-folded (stage 38), keyed by the
                    // on-disk spelling: an exact lookup missed
                    // a case-variant request, and keying by the
                    // request spelling duplicated a matched
                    // group under two keys for one path.
                    if let (groupID, found) = nativeGroups.first(
                        where: {
                            $0.key.lowercased()
                                == reqGroup.lowercased()
                        }) {
                        groups[groupID] =
                            AppPathSafety.canonicalPath(found)
                    }
                }
                let displayName = resolveDisplayName(
                    bundleID: id,
                    bundlePath: Self.caseInsensitiveValue(bundlePathsByID, for: id),
                    ls: ls
                )
                results.append(AppInstance(
                    deviceID: roots.deviceID,
                    bundleID: id,
                    displayName: displayName,
                    origin: .native,
                    containerKind: .application,
                    dataContainerPath: canonical,
                    bundlePath: Self.caseInsensitiveValue(bundlePathsByID, for: id),
                    appGroupPaths: groups,
                    dataIdentity: identity,
                    metadataSource: source
                ))
            }
        }

        // App Group direct lookup
        if AppPathSafety.isGroupID(bundleID),
           let (groupID, groupPath) = nativeGroups.first(where: {
               $0.key.lowercased() == bundleID.lowercased()
           }) {
            let canonical = AppPathSafety.canonicalPath(groupPath)
            // Identity before identifier re-read, and no
            // identity = no instance (stage 38, as above).
            let identity = inspectContainerIdentity(at: canonical)
            if identity != nil,
               let (actualID, _) = readContainerIdentifier(
                   at: canonical, isGroup: true, ls: ls),
               actualID.lowercased() == groupID.lowercased() {
                results.append(AppInstance(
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

        // LiveContainer guests matching bundleID
        let lcSharedGroups = findLiveContainerSharedGroups(nativeGroups: nativeGroups)
        let guests = discoverLiveContainerGuests(
            hosts: liveContainerHosts,
            sharedGroups: lcSharedGroups.groups,
            ls: ls,
            filterBundleID: bundleID,
            requestedGroups: requestedGroups,
            cancellation: nil
        ).guests
        results.append(contentsOf: guests)

        return results
    }

    /// Re-verifies target container path, symlink ancestry, (dev, ino) identity, and on-disk identifier before any mutation.
    /// Prevents writing through stale UUIDs or across native/LiveContainer boundaries (REG-051 / REG-052).
    public func validateInstance(_ instance: AppInstance) throws -> ContainerFileIdentity {
        // Stage 48: a forged instance record's bundle ID
        // reaches backup directory names and journal fields;
        // refuse shapes discovery never produces before any
        // of them is used.
        guard AppPathSafety.isValidBundleID(instance.bundleID) else {
            throw AppEngineError.containerIdentityMismatch(
                "Instance bundle ID is not a valid bundle identifier.")
        }
        let canonical = AppPathSafety.canonicalPath(instance.dataContainerPath)
        guard AppPathSafety.hasNoSymlinkAncestry(canonical, allowMissingFinal: false) else {
            throw AppEngineError.containerIdentityMismatch("Container has unsafe symlink ancestry: \(instance.dataContainerPath)")
        }
        guard case .success(let st) = PosixStat.lstat(path: canonical), st.isDirectory else {
            throw AppEngineError.containerIdentityMismatch("Container missing or not a directory: \(canonical)")
        }

        // Stage 39: no carried identity is not a verified
        // identity (stage 29 rule). Skipping the pin let a
        // persisted/stale instance validate against whatever
        // container sat at the path, identifier re-read or not.
        guard let expected = instance.dataIdentity else {
            throw AppEngineError.containerIdentityMismatch(
                "Container identity was never captured for \(instance.bundleID) (\(instance.instanceID))"
            )
        }
        guard st.device == expected.device && st.inode == expected.inode else {
            throw AppEngineError.containerIdentityMismatch(
                "Container inode/device changed for \(instance.bundleID) (\(instance.instanceID))"
            )
        }

        // Stage 49: the container path itself is an
        // instance-record field reaching purge/copy, and it
        // was the one base never revalidated against
        // discovery roots (group targets stage 47, host/
        // shared bases stage 48). A forged/persisted record
        // pointing at any writable directory — Osmium's own
        // state, another app's Documents — validated on its
        // self-consistent identity pin (identifier unreadable
        // passes native, a planted marker passes LC) and
        // backup/restore then read/purged there. Native
        // containers are direct children of the root their
        // kind enumerates; LC guests sit under a discovery-
        // validated host/shared guest root, named by their
        // instance UUID.
        guard isDiscoveryContainerPath(
            canonical, for: instance) else {
            throw AppEngineError.containerIdentityMismatch(
                "Container path is not a discovery container: \(canonical)")
        }

        switch instance.origin {
        case .liveContainer(_, _, _, _, _, _):
            let infoPath = (canonical as NSString).appendingPathComponent("LCContainerInfo.plist")
            guard let dict = AppPathSafety.readPlistDictionary(atPath: infoPath),
                  let actualBundleID = dict["appIdentifier"] as? String else {
                throw AppEngineError.containerIdentityMismatch("Missing or unreadable LCContainerInfo.plist at \(canonical)")
            }
            // Case-folded (stage 37): a persisted instance
            // spelling may differ in case from the marker.
            guard actualBundleID.lowercased()
                == instance.bundleID.lowercased() else {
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
               actualID.lowercased()
                   != instance.bundleID.lowercased() {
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

    /// Discovery shape for an instance's own container
    /// (stage 49, see validateInstance).
    private func isDiscoveryContainerPath(
        _ canonical: String, for instance: AppInstance
    ) -> Bool {
        let parent = (canonical as NSString)
            .deletingLastPathComponent
        switch instance.origin {
        case .native:
            let root: String
            switch instance.containerKind {
            case .application:
                root = roots.applicationDataRoot
            case .pluginKitPlugin:
                root = roots.pluginDataRoot
            case .appGroup:
                root = roots.appGroupRoot
            case .bundle:
                // Discovery never produces a bundle-kind
                // data container; backup/restore parts do
                // not exist there.
                return false
            }
            return parent.lowercased() == AppPathSafety
                .canonicalPath(root).lowercased()
        case .liveContainer(
            let hostID, let hostDataPath, _,
            let instanceUUID, let sharedGroupRoot, _):
            guard (canonical as NSString).lastPathComponent
                    .lowercased()
                    == instanceUUID.lowercased()
            else { return false }
            var guestRoots: [String] = []
            if isDiscoveryContainer(
                hostDataPath,
                under: roots.applicationDataRoot,
                identifierMatches: {
                    $0.lowercased() == hostID.lowercased()
                        && $0.lowercased()
                            .contains("livecontainer")
                }) {
                guestRoots.append(
                    (hostDataPath as NSString)
                        .appendingPathComponent(
                            "Documents/Data/Application"))
            }
            if let sharedGroupRoot,
               isDiscoveryContainer(
                sharedGroupRoot,
                under: roots.appGroupRoot, isGroup: true,
                identifierMatches: {
                    isLiveContainerGroupIdentifier($0)
                }) {
                guestRoots.append(
                    (sharedGroupRoot as NSString)
                        .appendingPathComponent(
                            "LiveContainer/Data/Application"))
            }
            return guestRoots.contains {
                AppPathSafety.canonicalPath($0).lowercased()
                    == parent.lowercased()
            }
        }
    }

    /// Stage 49: journal container binding. Stage 48
    /// checked path *shape*, but a forged journal naming a
    /// victim container under a discovery root (or any
    /// `*/Data/Application/*` for LC) still passed, with
    /// its identity pin and safety manifest binding only
    /// to itself. The container must also be bound to the
    /// journal's bundle ID: native identifier, when
    /// readable, must match and no LC marker may be
    /// present; an LC guest's marker must match and its
    /// host/shared ancestor must be a discovery container.
    public func isValidJournalContainer(
        path: String, bundleID: String,
        isGroup: Bool, isLiveContainer: Bool
    ) -> Bool {
        let canonical = AppPathSafety.canonicalPath(path)
        guard AppPathSafety.hasNoSymlinkAncestry(
            canonical, allowMissingFinal: true) else {
            return false
        }
        let parent = (canonical as NSString)
            .deletingLastPathComponent
        if isLiveContainer {
            guard !isGroup,
                  liveContainerGuestAncestorValid(
                    guestPath: canonical),
                  let dict = AppPathSafety
                    .readPlistDictionary(atPath:
                        (canonical as NSString)
                            .appendingPathComponent(
                                "LCContainerInfo.plist")),
                  let actual = dict["appIdentifier"]
                    as? String,
                  actual.lowercased()
                    == bundleID.lowercased()
            else { return false }
            return true
        }
        let allowedRoots = isGroup
            ? [roots.appGroupRoot]
            : [roots.applicationDataRoot,
               roots.pluginDataRoot]
        guard allowedRoots.contains(where: {
            parent.lowercased() == AppPathSafety
                .canonicalPath($0).lowercased()
        }) else { return false }
        if FileManager.default.fileExists(atPath:
            (canonical as NSString).appendingPathComponent(
                "LCContainerInfo.plist")) {
            return false
        }
        if let (actual, _) = readContainerIdentifier(
            at: canonical, isGroup: isGroup,
            ls: loadLaunchServicesSnapshot()),
           actual.lowercased() != bundleID.lowercased() {
            return false
        }
        return true
    }

    /// Stage 49: journal group-target binding, extending
    /// the stage-48 shape check the same way: a native
    /// group container whose identifier is readable must
    /// be that group (a restore-created container has no
    /// identifier yet and keeps the UUID-shape rule), and
    /// an LC group must sit under a discovery-validated
    /// host/shared base or a marker-carrying guest under
    /// one — not any `*/LCAppGroup`/`*/Data/AppGroup`.
    public func isValidJournalGroupTarget(
        path: String, groupID: String,
        bundleID: String, containerPath: String,
        isLiveContainer: Bool
    ) -> Bool {
        let canonical = AppPathSafety.canonicalPath(path)
        guard AppPathSafety.hasNoSymlinkAncestry(
            canonical, allowMissingFinal: true) else {
            return false
        }
        let parent = (canonical as NSString)
            .deletingLastPathComponent
        let final = (canonical as NSString).lastPathComponent
        if isLiveContainer {
            guard final.lowercased()
                    == groupID.lowercased()
            else { return false }
            let parentName = (parent as NSString)
                .lastPathComponent.lowercased()
            if parentName == "lcappgroup" {
                // Guest-local: parent of LCAppGroup is the
                // guest container itself.
                let guest = (parent as NSString)
                    .deletingLastPathComponent
                // Stage 50: a guest-local group is private
                // to one guest instance, so it must sit
                // under the journal's own container and its
                // marker must be the journal's app — any
                // valid marker let a forged journal purge a
                // victim guest's LCAppGroup on rollback.
                guard AppPathSafety.canonicalPath(guest)
                        .lowercased()
                        == AppPathSafety.canonicalPath(
                            containerPath).lowercased(),
                      liveContainerGuestAncestorValid(
                        guestPath: guest),
                      let dict = AppPathSafety
                        .readPlistDictionary(atPath:
                            (guest as NSString)
                                .appendingPathComponent(
                                    "LCContainerInfo.plist")),
                      let actual = dict["appIdentifier"]
                        as? String,
                      actual.lowercased()
                        == bundleID.lowercased()
                else { return false }
                return true
            }
            // Host `Documents/Data/AppGroup` or shared
            // `LiveContainer/Data/AppGroup`.
            let dataDir = (parent as NSString)
                .deletingLastPathComponent
            guard parentName == "appgroup",
                  (dataDir as NSString).lastPathComponent
                    .lowercased() == "data"
            else { return false }
            let midDir = (dataDir as NSString)
                .deletingLastPathComponent
            let base = (midDir as NSString)
                .deletingLastPathComponent
            switch (midDir as NSString).lastPathComponent
                .lowercased() {
            case "documents":
                return isDiscoveryContainer(
                    base,
                    under: roots.applicationDataRoot,
                    identifierMatches: {
                        $0.lowercased()
                            .contains("livecontainer")
                    })
            case "livecontainer":
                return isDiscoveryContainer(
                    base, under: roots.appGroupRoot,
                    isGroup: true,
                    identifierMatches: {
                        isLiveContainerGroupIdentifier($0)
                    })
            default:
                return false
            }
        }
        guard parent.lowercased() == AppPathSafety
                .canonicalPath(roots.appGroupRoot)
                .lowercased() else { return false }
        if case .failure = PosixStat.lstat(path: canonical) {
            return UUID(uuidString: final) != nil
        }
        if let (actual, _) = readContainerIdentifier(
            at: canonical, isGroup: true,
            ls: loadLaunchServicesSnapshot()),
           actual.lowercased() != groupID.lowercased() {
            return false
        }
        return true
    }

    /// An LC guest path anchored to a discovery host
    /// (`host/Documents/Data/Application/<uuid>`) or the
    /// shared group (`shared/LiveContainer/Data/
    /// Application/<uuid>`), stage 49.
    private func liveContainerGuestAncestorValid(
        guestPath: String
    ) -> Bool {
        let applicationDir = (guestPath as NSString)
            .deletingLastPathComponent
        let dataDir = (applicationDir as NSString)
            .deletingLastPathComponent
        guard (applicationDir as NSString)
                .lastPathComponent.lowercased()
                == "application",
              (dataDir as NSString).lastPathComponent
                .lowercased() == "data"
        else { return false }
        let midDir = (dataDir as NSString)
            .deletingLastPathComponent
        let base = (midDir as NSString)
            .deletingLastPathComponent
        switch (midDir as NSString).lastPathComponent
            .lowercased() {
        case "documents":
            return isDiscoveryContainer(
                base, under: roots.applicationDataRoot,
                identifierMatches: {
                    $0.lowercased().contains("livecontainer")
                })
        case "livecontainer":
            return isDiscoveryContainer(
                base, under: roots.appGroupRoot,
                isGroup: true,
                identifierMatches: {
                    isLiveContainerGroupIdentifier($0)
                })
        default:
            return false
        }
    }

    // MARK: - LiveContainer Discovery (Regitela AppRestore.swift)

    private func isLiveContainerGroupIdentifier(_ identifier: String) -> Bool {
        let lower = identifier.lowercased()
        return lower.contains("livecontainer") || lower.contains("sidestore") || lower.contains("altstore")
    }

    /// Every shared-group root that actually carries a
    /// LiveContainer tree (stage 55). Returning the first
    /// in sorted order silently dropped the guests of
    /// every other root — LiveContainer and SideStore /
    /// AltStore installs each carry their own — while the
    /// catalog still read complete, so a uniqueness verdict
    /// over it was a guess. All roots are scanned; a root
    /// whose host cannot be identified is counted
    /// unreadable by the guest scan instead.
    private func findLiveContainerSharedGroups(
        nativeGroups: [String: String]
    ) -> (groups: [(groupID: String, path: String)],
          unreadable: Int) {
        let fm = FileManager.default
        var found: [(groupID: String, path: String)] = []
        var unreadable = 0
        for (groupID, groupPath) in nativeGroups.sorted(by: { $0.key < $1.key }) {
            guard isLiveContainerGroupIdentifier(groupID) else { continue }
            // Stage 57: an identified LC shared group
            // whose path cannot be accessed is unchecked,
            // not guest-free — skipping it read the
            // catalog complete over guests nobody scanned
            // (the stage-56 orphan shape, one step earlier).
            guard access.ensureAccess(to: groupPath) else {
                unreadable += 1
                continue
            }
            let lcDir = (groupPath as NSString).appendingPathComponent("LiveContainer")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: lcDir, isDirectory: &isDir), isDir.boolValue {
                found.append((
                    groupID: groupID,
                    path: AppPathSafety.canonicalPath(groupPath)))
            }
        }
        return (found, unreadable)
    }

    /// Guests plus how many guest slots could not be checked
    /// (stage 35, mirroring stage 34's FD rule on the plain
    /// route): a guest folder that exists but cannot be listed,
    /// or a guest whose LCContainerInfo.plist is present but
    /// unreadable/invalid, was silently skipped, so the plain
    /// scan read completed over guest caches nobody measured.
    /// A missing guest root / missing info plist is proven
    /// absence, not unreadable.
    private func discoverLiveContainerGuests(
        hosts: [(hostID: String, path: String)],
        sharedGroups: [(groupID: String, path: String)],
        ls: LaunchServicesSnapshot,
        filterBundleID: String? = nil,
        requestedGroups: [String] = [],
        cancellation: AppCancellationToken?
    ) -> (guests: [AppInstance], unreadable: Int) {
        // Stage 56: a shared-group root carrying a
        // LiveContainer tree with no identified host
        // (host uninstalled, identifier unreadable, or a
        // SideStore/AltStore host the host scan does not
        // register) still holds guests nobody scanned;
        // returning zero unreadable read the catalog
        // complete over them, so a uniqueness verdict
        // could pick the native container while a guest
        // for the same bundle sat in the orphan root.
        guard !hosts.isEmpty else {
            return ([], sharedGroups.count)
        }
        let fm = FileManager.default
        var guests: [AppInstance] = []
        var unreadable = 0
        var seenGuestPaths = Set<String>()

        func scanFolder(
            hostID: String, hostDataPath: String,
            guestRoot: String, sharedGroupPath: String?
        ) {
            // Present-but-unlistable is unchecked; missing is
            // proven no guests. An lstat failure other than
            // ENOENT/ENOTDIR proves nothing either.
            func rootUnchecked() -> Bool {
                switch PosixStat.lstat(path: guestRoot) {
                // Stage 36: a symlink root may name a guest
                // directory this round could not list (the
                // listing follows it); only a proven
                // non-directory non-symlink (regular file,
                // fifo, ...) proves there are no guests.
                case .success(let st):
                    return st.isDirectory || st.isSymlink
                case .failure(let err):
                    return err.posixErrno != ENOENT
                        && err.posixErrno != ENOTDIR
                }
            }
            guard access.ensureAccess(to: guestRoot) else {
                if rootUnchecked() { unreadable += 1 }
                return
            }
            let uuids: [String]
            do {
                uuids = try fm.contentsOfDirectory(atPath: guestRoot)
            } catch {
                if rootUnchecked() { unreadable += 1 }
                return
            }
            for uuid in uuids.sorted() {
                if cancellation?.isCancelled == true { return }
                if uuid.hasPrefix(".") { continue }
                let guestPath = AppPathSafety.canonicalPath((guestRoot as NSString).appendingPathComponent(uuid))
                // Stage 36: mark seen before the marker check —
                // the same guest reached through two roots
                // (host-local and shared spelling one canonical
                // path) counted its unreadable marker twice in
                // the limited remainder. A filter mismatch is
                // likewise the same guest on the second root.
                guard seenGuestPaths.insert(
                    guestPath.lowercased()).inserted
                else { continue }
                // Identity before the marker read (stage 37, as
                // native stage 28): marker-first paired the old
                // guest's appIdentifier with a replacement
                // directory's identity, and the cleaner — which
                // re-verifies identity, not the marker — purged
                // the new occupant as the old guest.
                let capturedIdentity = inspectContainerIdentity(
                    at: guestPath)
                let infoPath = (guestPath as NSString).appendingPathComponent("LCContainerInfo.plist")
                guard let info = AppPathSafety.readPlistDictionary(atPath: infoPath),
                      let appIdentifier = info["appIdentifier"] as? String,
                      AppPathSafety.isValidBundleID(appIdentifier) else {
                    // A present guest marker that cannot be
                    // read/validated is an unchecked guest,
                    // not junk: count it (stage 35). No
                    // marker at all (ENOENT/ENOTDIR) is a
                    // leftover folder, proven not a guest.
                    switch PosixStat.lstat(path: infoPath) {
                    case .success:
                        unreadable += 1
                    case .failure(let err)
                    where err.posixErrno != ENOENT
                        && err.posixErrno != ENOTDIR:
                        unreadable += 1
                    case .failure:
                        break
                    }
                    continue
                }
                if let filterBundleID,
                   appIdentifier.lowercased()
                       != filterBundleID.lowercased() {
                    continue
                }
                // Stage 38: marker without identity is not an
                // identified guest (stage 29 rule) — appended
                // anyway, it reached backup/restore with no
                // inode for validateInstance to pin. It is an
                // unchecked guest, so count it unreadable.
                guard capturedIdentity != nil else {
                    unreadable += 1
                    continue
                }

                let isolateAppGroup = (info["isolateAppGroup"] as? Bool) ?? false
                // Stage 30: the guest name is plist-controlled
                // text that titles cleaner/catalog rows; sanitize
                // and cap it like every other display name
                // instead of trusting it verbatim.
                let instanceName = (info["name"] as? String)
                    .flatMap { raw -> String? in
                        guard raw.utf8.count <= 1024 else { return nil }
                        return LaunchServicesStoreParser
                            .sanitizeDisplayName(raw)
                    } ?? uuid

                let groupBase: String
                if isolateAppGroup {
                    groupBase = (guestPath as NSString).appendingPathComponent("LCAppGroup")
                } else if let sharedGroupPath {
                    groupBase = (sharedGroupPath as NSString).appendingPathComponent("LiveContainer/Data/AppGroup")
                } else {
                    groupBase = (hostDataPath as NSString).appendingPathComponent("Documents/Data/AppGroup")
                }

                var groupPaths: [String: String] = [:]
                do {
                    let existingGroupDirs = try fm
                        .contentsOfDirectory(atPath: groupBase)
                    for groupID in existingGroupDirs.sorted() where AppPathSafety.isGroupID(groupID) {
                        if isolateAppGroup || AppPathSafety.groupRelation(groupID: groupID, bundleID: appIdentifier) > 0 {
                            // Case-variant spellings are one
                            // APFS directory (stage 41), not
                            // two group entries.
                            if groupPaths.keys.contains(where: {
                                $0.lowercased()
                                    == groupID.lowercased()
                            }) { continue }
                            groupPaths[groupID] = AppPathSafety.canonicalPath((groupBase as NSString).appendingPathComponent(groupID))
                        }
                    }
                } catch {
                    // Only a proven-absent group base is empty
                    // (stage 41): an existing but unlistable
                    // one was swallowed by try? and the guest
                    // read complete with its groups missing.
                    switch PosixStat.lstat(path: groupBase) {
                    case .failure(let err)
                    where err.posixErrno == ENOENT
                        || err.posixErrno == ENOTDIR:
                        break
                    default:
                        unreadable += 1
                    }
                }
                for reqGroup in requestedGroups where AppPathSafety.isGroupID(reqGroup) {
                    // Case-folded dedupe (stage 38): a
                    // case-variant request for an existing
                    // group directory is the same APFS path,
                    // not a second group entry.
                    if groupPaths.keys.contains(where: {
                        $0.lowercased() == reqGroup.lowercased()
                    }) { continue }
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
                guests.append(AppInstance(
                    deviceID: roots.deviceID,
                    bundleID: appIdentifier,
                    displayName: displayName,
                    origin: origin,
                    containerKind: .application,
                    dataContainerPath: guestPath,
                    appGroupPaths: groupPaths,
                    dataIdentity: capturedIdentity,
                    metadataSource: .liveContainerInfo
                ))
            }
        }

        // A host-local guest's group base is the shared
        // root only when there is exactly one (stage 55):
        // with several, which root owns its groups is a
        // guess, so it falls back to the host-local base
        // and carries no shared root.
        let singleSharedGroupPath = sharedGroups.count == 1
            ? sharedGroups[0].path : nil
        for host in hosts {
            let localAppsFolder = (host.path as NSString).appendingPathComponent("Documents/Data/Application")
            scanFolder(
                hostID: host.hostID, hostDataPath: host.path,
                guestRoot: localAppsFolder,
                sharedGroupPath: singleSharedGroupPath)
        }
        for shared in sharedGroups {
            // Attribute a shared root to its host by
            // identity, never enumeration order (stage 55):
            // the group identifier embeds the host bundle ID
            // (group.com.kdt.livecontainer.shared). A single
            // host is unambiguous even under legacy naming;
            // otherwise an unmatched root's guests are
            // unchecked, counted unreadable.
            let matchingHosts = hosts.filter {
                shared.groupID.lowercased()
                    .contains($0.hostID.lowercased())
            }
            let host: (hostID: String, path: String)?
            if matchingHosts.count == 1 {
                host = matchingHosts[0]
            } else if hosts.count == 1 {
                host = hosts[0]
            } else {
                host = nil
            }
            guard let host else {
                unreadable += 1
                continue
            }
            let sharedAppsFolder = (shared.path as NSString).appendingPathComponent("LiveContainer/Data/Application")
            scanFolder(
                hostID: host.hostID, hostDataPath: host.path,
                guestRoot: sharedAppsFolder,
                sharedGroupPath: shared.path)
        }

        return (guests, unreadable)
    }

    // MARK: - Container Inspection Helpers

    /// Container paths under `root` plus whether the root
    /// itself could not be listed (stage 40). A missing root
    /// (ENOENT/ENOTDIR) is proven empty; a present root whose
    /// listing is refused — denied access, EMFILE, a dead
    /// lease's plain path — is unchecked, and callers that
    /// report completeness must count it instead of reading
    /// the LaunchServices fallback (or an empty list) as the
    /// whole root.
    private func enumeratedContainerPaths(
        root: String,
        lsFallbackMarker: String,
        ls: LaunchServicesSnapshot
    ) -> (paths: [String], rootUnreadable: Bool) {
        var found = Set<String>()
        var rootUnreadable = false
        if access.ensureAccess(to: root) {
            for path in access.listContainerPaths(in: root) {
                found.insert(AppPathSafety.canonicalPath(path))
            }
            // The access listing is a plain contentsOfDirectory
            // that swallows its error as []; probe the root
            // directly so a refused listing is distinguishable
            // from a proven-empty one.
            do {
                _ = try FileManager.default
                    .contentsOfDirectory(atPath: root)
            } catch {
                let nsError = error as NSError
                let posixCode = (nsError.userInfo[
                    NSUnderlyingErrorKey] as? NSError)?.code
                if posixCode != Int(ENOENT)
                    && posixCode != Int(ENOTDIR) {
                    rootUnreadable = true
                }
            }
        } else {
            switch PosixStat.lstat(path: root) {
            case .failure(let err)
            where err.posixErrno == ENOENT
                || err.posixErrno == ENOTDIR:
                break
            default:
                rootUnreadable = true
            }
        }
        for lsPath in ls.allContainerPaths where lsPath.contains(lsFallbackMarker) {
            let canonical = AppPathSafety.canonicalPath(lsPath)
            if FileManager.default.fileExists(atPath: canonical) {
                found.insert(canonical)
            }
        }
        return (found.sorted(), rootUnreadable)
    }

    /// Group containers by identifier, plus how many group
    /// slots went unchecked: an unlistable root, or a second
    /// container claiming an identifier already seen (stage
    /// 40 — the dictionary silently overwrote the first, so
    /// a group lookup read a fake unique verdict and the
    /// overwritten container was never checked).
    /// Stage 54: first-in-enumeration winning is still an
    /// arbitrary pick (the stage-53 ContainerIdentity shape):
    /// the catalog read incomplete, but an app instance's
    /// `appGroupPaths` still pointed at the first claimant,
    /// so a group restore wrote into — and reread-verified
    /// inside — a guessed container, and the direct group
    /// lookup / LiveContainer shared-group search guessed
    /// the same way. An ambiguous group identity resolves
    /// to neither container: excluded from the map, every
    /// claimant counted unreadable, so the restore plan
    /// names the group dropped and reads partial instead.
    private func discoverNativeAppGroups(
        ls: LaunchServicesSnapshot
    ) -> (groups: [String: String], unreadable: Int,
          duplicatePaths: Set<String>) {
        var groups: [String: String] = [:]
        var unreadable = 0
        var duplicatePaths = Set<String>()
        var ambiguous = Set<String>()
        let enumeration = enumeratedContainerPaths(
            root: roots.appGroupRoot,
            lsFallbackMarker: "/Shared/AppGroup/",
            ls: ls
        )
        if enumeration.rootUnreadable { unreadable += 1 }
        for path in enumeration.paths {
            if let (groupID, _) = readContainerIdentifier(at: path, isGroup: true, ls: ls),
               AppPathSafety.isValidBundleID(groupID) {
                let canonical = AppPathSafety.canonicalPath(path)
                // Case-folded key (stage 41): a second
                // container claiming a case-variant spelling
                // ("GROUP.com.example") is the same group
                // identifier, not a distinct group — the exact
                // dictionary key let both into the catalog as
                // two group instances and a fake unique
                // verdict per spelling.
                let folded = groupID.lowercased()
                if ambiguous.contains(folded) {
                    unreadable += 1
                    duplicatePaths.insert(
                        canonical.lowercased())
                } else if let existing = groups.first(where: {
                    $0.key.lowercased() == folded
                }) {
                    if existing.value.lowercased()
                        != canonical.lowercased() {
                        // Both claimants are unchecked: the
                        // first leaves the map too, and both
                        // paths are recorded so the catalog's
                        // enumerated-container recount does
                        // not count either a second time.
                        groups.removeValue(forKey: existing.key)
                        ambiguous.insert(folded)
                        unreadable += 2
                        duplicatePaths.insert(
                            existing.value.lowercased())
                        duplicatePaths.insert(
                            canonical.lowercased())
                    }
                } else {
                    groups[groupID] = canonical
                }
            }
        }
        return (groups, unreadable, duplicatePaths)
    }

    private func discoverBundlePaths(ls: LaunchServicesSnapshot) -> [String: String] {
        var map = ls.bundlePaths
        // Stage 55: two .app bundles claiming one bundle ID
        // (or a bundle disagreeing with the LaunchServices
        // path) resolved first-in-enumeration; the display
        // name then came from a guessed bundle. An
        // ambiguous identity resolves to neither.
        var ambiguous = Set<String>()
        let fm = FileManager.default
        if access.ensureAccess(to: roots.bundleRoot) {
            for container in access.listContainerPaths(in: roots.bundleRoot) {
                guard let children = try? fm.contentsOfDirectory(atPath: container) else { continue }
                for child in children where child.hasSuffix(".app") {
                    let appPath = (container as NSString).appendingPathComponent(child)
                    let infoPath = (appPath as NSString).appendingPathComponent("Info.plist")
                    if let plist = AppPathSafety.readPlistDictionary(atPath: infoPath, maxBytes: 4_194_304),
                       let bid = plist["CFBundleIdentifier"] as? String,
                       AppPathSafety.isValidBundleID(bid) {
                        let canonical = AppPathSafety
                            .canonicalPath(appPath)
                        let folded = bid.lowercased()
                        if ambiguous.contains(folded) {
                            continue
                        }
                        // Stage 56: the LaunchServices map
                        // itself can carry case-variant keys
                        // with distinct paths. Removing only
                        // the first folded match left the
                        // other spelling's path for the
                        // lookup to return as if unambiguous
                        // (or, when the first matched, left
                        // both for a nil). Ambiguity removes
                        // every folded spelling.
                        let foldedEntries = map.filter {
                            $0.key.lowercased() == folded
                        }
                        if foldedEntries.isEmpty {
                            map[bid] = canonical
                        } else if Set(foldedEntries.values.map {
                            $0.lowercased()
                        }).count > 1
                            || foldedEntries.values.first?
                                .lowercased()
                                != canonical.lowercased() {
                            for key in foldedEntries.keys {
                                map.removeValue(forKey: key)
                            }
                            ambiguous.insert(folded)
                        }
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
        ).paths
        for path in paths {
            guard let (extID, _) = readContainerIdentifier(at: path, isGroup: false, ls: ls) else { continue }
            let parts = extID.split(separator: ".")
            guard parts.count >= 3 else { continue }
            let parentID = parts.dropLast().joined(separator: ".")
            // Folded parent key (stage 55): extensions
            // recorded under case-variant parent spellings
            // are the same app's; keying exact and looking
            // up folded first-match dropped one spelling's
            // extensions entirely.
            let canonical = AppPathSafety.canonicalPath(path)
            let key = parentID.lowercased()
            if !(byParent[key] ?? []).contains(where: {
                $0.lowercased() == canonical.lowercased()
            }) {
                byParent[key, default: []].append(canonical)
            }
        }
        return byParent
    }

    /// Dictionary lookup by bundle ID, case-folded (stage 38):
    /// LaunchServices/bundle Info.plist spelling can differ in
    /// case from container metadata for the same app, and an
    /// exact lookup silently dropped its bundle path and
    /// extension paths.
    private static func caseInsensitiveValue<Value: Equatable>(
        _ map: [String: Value], for bundleID: String
    ) -> Value? {
        // Stage 55: case-variant keys carrying different
        // values are an ambiguous identity — dictionary
        // order (or the exact spelling) picking one is a
        // guess, so it resolves to neither.
        let folded = bundleID.lowercased()
        var distinct: [Value] = []
        for (key, value) in map
        where key.lowercased() == folded
            && !distinct.contains(value) {
            distinct.append(value)
        }
        return distinct.count == 1 ? distinct[0] : nil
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
        // Bounded read (stage 33): metadata is another app's file; NSDictionary(contentsOfFile:) loaded it whole.
        if let plist = AppPathSafety.readPlistDictionary(atPath: metadataPath),
           let identifier = plist["MCMMetadataIdentifier"] as? String,
           AppPathSafety.isValidBundleID(identifier) {
            return (identifier, .containerMetadata)
        }

        // 2. Containermanager identity xattr (both spellings,
        // shared list; the value is a plist blob with
        // MCMMetadataIdentifier, parsed by the shared parser).
        for name in AppPathSafety.containerIdentityXattrNames {
            if let blob = AppPathSafety.readExtendedAttributeData(
                path: containerPath, name: name
            ), let identifier = AppPathSafety.containerIdentity(
                from: blob) {
                return (identifier, .extendedAttribute)
            }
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
            if let info = AppPathSafety.readPlistDictionary(atPath: infoPath, maxBytes: 4_194_304) {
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
