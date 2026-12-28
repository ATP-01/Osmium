// SPDX-License-Identifier: GPL-3.0-only
#import "OSMSystemAccessBridge.h"

#import "GXEntitlementsReader.h"
#import "GXHotd0gAccess.h"
#import "GXMGTokenAccess.h"
#import "GXSystemGroupAccess.h"
#import "worse_query.h"

NSErrorDomain const OSMSystemAccessErrorDomain = @"me.atp12138.osmium.system-access";

static double gOSMDeadlineEpoch = 0;
void OSMSystemAccessSetDeadline(double epochSeconds) { gOSMDeadlineEpoch = epochSeconds; }
BOOL OSMSystemAccessDeadlineExceeded(void) {
    return gOSMDeadlineEpoch > 0 &&
        NSDate.date.timeIntervalSince1970 >= gOSMDeadlineEpoch;
}

static NSError *OSMAccessError(NSInteger code, NSString *description) {
    return [NSError errorWithDomain:OSMSystemAccessErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

static void OSMSetRoute(NSInteger *actualRoute, NSInteger value) {
    if (actualRoute) *actualRoute = value;
}

/// worse_query only. Never falls back to another mechanism.
static int64_t OSMAcquireViaWorseQuery(NSString *path, NSInteger *actualRoute, NSError **error) {
    int64_t handle = GXMGTokenErrorNoGroup;
    NSArray<NSString *> *groups = GXEntitlementsReader.usableAppGroups;
    for (NSString *group in groups) {
        if (OSMSystemAccessDeadlineExceeded()) break;
        NSURL *root = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
        if ([GXMGTokenAccess isProtectedAppGroup:group containerPath:root.path]) continue;
        handle = worse_query(path, group, false, true);
        if (handle == -4 && root && !OSMSystemAccessDeadlineExceeded()) {
            NSString *caches = [root.path stringByAppendingPathComponent:@"Library/Caches"];
            [NSFileManager.defaultManager createDirectoryAtPath:caches
                                    withIntermediateDirectories:YES
                                                     attributes:nil
                                                          error:nil];
            handle = worse_query(path, group, false, true);
        }
        if (handle >= 0) {
            OSMSetRoute(actualRoute, OSMAccessRouteWorseQuery);
            return handle;
        }
    }
    OSMSetRoute(actualRoute, OSMAccessRouteWorseQuery);
    if (error) {
        NSString *reason = groups.count
            ? [NSString stringWithFormat:@"worse_query could not acquire the requested path (error %lld)", (long long)handle]
            : @"No usable signed App Group is available for worse_query.";
        *error = OSMAccessError((NSInteger)handle, reason);
    }
    return handle;
}

/// Ancestor root whose grant covers `path`, following the upstream
/// pattern (Facet/Samae/WQFiles grant roots, not leaves): iOS refuses leaf
/// grants for Library subdirectories while the Library grant covers them,
/// and deep container paths discard while Data/Application grants.
static NSString *OSMAncestorRootForPath(NSString *path) {
    NSString *canonical = path.stringByStandardizingPath;
    if ([canonical hasPrefix:@"/var/"]) canonical = [@"/private" stringByAppendingString:canonical];
    if ([canonical hasPrefix:@"/private/var/mobile/Library/"]) {
        // Wallet Passes keeps its exact leaf grant: a Library ancestor
        // grant does not prove Passes subtree writability, and caching
        // it under the Cards key would fake a granted lease.
        if ([canonical hasPrefix:@"/private/var/mobile/Library/Passes/"] ||
            [canonical isEqualToString:@"/private/var/mobile/Library/Passes"]) {
            return nil;
        }
        return @"/private/var/mobile/Library";
    }
    NSString *dataRoot = @"/private/var/mobile/Containers/Data/Application";
    if ([canonical hasPrefix:[dataRoot stringByAppendingString:@"/"]]) {
        // Only fall back for paths deeper than a single container root;
        // the container root itself is already a proven grant target.
        NSString *rest = [canonical substringFromIndex:dataRoot.length + 1];
        if ([rest containsString:@"/"]) return dataRoot;
    }
    return nil;
}

/// hotd0g only, with ancestor-root fallback within hotd0g. Never falls
/// back to another mechanism.
static int64_t OSMAcquireViaHotd0g(NSString *path, NSInteger *actualRoute, NSError **error) {
    OSMSetRoute(actualRoute, OSMAccessRouteHotd0g);
    NSDate *backoffBefore = [GXHotd0gAccess retryBackoffDeadline];
    // 0.3.8: exact Containers parent first tries the direct
    // bookmark (Samae pattern: grant the parent, land on a
    // direct bookmark) before our Photos traversal shape.
    NSString *canonicalEarly = path.stringByStandardizingPath;
    if ([canonicalEarly hasPrefix:@"/var/"]) {
        canonicalEarly = [@"/private" stringByAppendingString:canonicalEarly];
    }
    // Cold start (no strategy probed yet): skip direct.
    // It pins strategy 0 and its transient early-return
    // would truncate the full strategy probe; acquirePath
    // below scans every strategy (Gemini R1 P1-3).
    if ([canonicalEarly isEqualToString:@"/private/var/mobile/Containers"] &&
        [GXHotd0gAccess hasProbedStrategy]) {
        int64_t direct = [GXHotd0gAccess acquireDirectBookmarkPath:path
                                   armBackoffOnTransientFailure:YES];
        if (direct >= 0) return direct;
        // Transient direct failure on a known strategy:
        // daemon not answering; a full strategy scan right
        // behind it only double-/triple-hits it, and the
        // backoff it armed stands (never cleared here —
        // clearing re-armed the hammer). Hard refusal
        // falls through to Photos.
        if (direct == GXHotd0gErrorConnect ||
            direct == GXHotd0gErrorTimeout ||
            direct == GXHotd0gErrorBackoff) {
            // Deadline mapping applies on this early exit
            // too (Gemini R1 P2-7).
            if (OSMSystemAccessDeadlineExceeded()) {
                if (error) *error = OSMAccessError(-2, @"Acquisition deadline exceeded.");
                return -2;
            }
            if (error) *error = OSMAccessError((NSInteger)direct,
                                               [GXHotd0gAccess descriptionForError:direct]);
            return direct;
        }
    }
    int64_t handle = [GXHotd0gAccess acquirePath:path];
    if (handle >= 0) return handle;
    if (OSMSystemAccessDeadlineExceeded()) {
        if (error) *error = OSMAccessError(-2, @"Acquisition deadline exceeded.");
        return -2;
    }
    // Containers parent is speculative, but a transient
    // failure (-2/-6) arms the backoff and it STANDS
    // (Gemini R1 P1-3): clearing it let the cleaner's
    // per-root fallback re-hit a not-answering daemon.
    // Hard refusal arms nothing, so the fallback still
    // proceeds; cache-served roots never reach here.
    NSString *ancestor = OSMAncestorRootForPath(path);
    // Clear only a backoff the leaf attempt itself armed: the
    // ancestor attempt is the whole point of the fallback, don't let
    // that backoff kill it before it starts. A pre-existing backoff
    // that rejected the leaf keeps blocking the ancestor too —
    // clearing it unconditionally defeated the 60s backoff for every
    // ancestor-covered path.
    // Transient leaf failure (-2/-6/-10): daemon not
    // answering; clearing its backoff to immediately ask
    // again for the ancestor double-hits it (0.3.8 audit).
    if (ancestor &&
        handle != GXHotd0gErrorConnect &&
        handle != GXHotd0gErrorTimeout &&
        handle != GXHotd0gErrorBackoff) {
        // Clear a backoff the leaf itself armed, but never
        // gate the ancestor attempt on the clear result:
        // the gate blocked exactly the cases the fallback
        // exists for and let through cases it meant to
        // stop (Gemini R1 P0-2). A pre-existing backoff
        // still short-circuits inside acquirePath.
        [GXHotd0gAccess clearRetryBackoffArmedSince:backoffBefore];
        int64_t ancestorHandle = [GXHotd0gAccess acquirePath:ancestor];
        if (ancestorHandle >= 0) return ancestorHandle;
    }
    if (error) *error = OSMAccessError((NSInteger)handle, [GXHotd0gAccess descriptionForError:handle]);
    return handle;
}

/// Direct container-manager query. Only usable with a container-manager privilege.
static int64_t OSMAcquireViaContainerManager(NSString *path, NSInteger *actualRoute, NSError **error) {
    OSMSetRoute(actualRoute, OSMAccessRouteContainerManager);
    if (![GXSystemGroupAccess handlesPath:path]) {
        if (error) *error = OSMAccessError(GXSystemGroupErrorUnsupported,
                                           [GXSystemGroupAccess descriptionForError:GXSystemGroupErrorUnsupported]);
        return GXSystemGroupErrorUnsupported;
    }
    if (![GXSystemGroupAccess entitled]) {
        if (error) *error = OSMAccessError(GXSystemGroupErrorRefused,
                                           @"This build is not signed with a container-manager privilege.");
        return GXSystemGroupErrorRefused;
    }
    int64_t handle = [GXSystemGroupAccess acquirePath:path];
    if (handle >= 0) return handle;
    if (error) *error = OSMAccessError((NSInteger)handle, [GXSystemGroupAccess descriptionForError:handle]);
    return handle;
}

/// iOS 27.3 and later build the MobileGestalt token during a race that needs the hotd0g
/// parent grant; older systems issue it from the App Group query alone.
static BOOL OSMNeedsMobileGestaltRace(void) {
    NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
    return version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3);
}

/// The MobileGestalt cache always goes through GXMGTokenAccess, which owns both the
/// legacy query and the 27.3+ hotd0g parent grant plus race.
static int64_t OSMAcquireMobileGestalt(NSString *path, NSInteger route,
                                       NSInteger *actualRoute, NSError **error) {
    int64_t handle = [GXMGTokenAccess acquireForPath:path route:(GXAccessRoute)route];
    if (handle >= 0) {
        NSInteger reported = route;
        if (route == OSMAccessRouteAuto) {
            reported = OSMNeedsMobileGestaltRace() ? OSMAccessRouteHotd0g : OSMAccessRouteWorseQuery;
        }
        OSMSetRoute(actualRoute, reported);
        return handle;
    }
    OSMSetRoute(actualRoute, route);
    if (error) *error = OSMAccessError((NSInteger)handle, [GXMGTokenAccess descriptionForError:handle]);
    return handle;
}

static int64_t OSMSystemAccessAcquireImpl(NSString *path, NSInteger route,
                                          NSInteger *actualRoute, NSError **error) {
    OSMSetRoute(actualRoute, route);
    if (error) *error = nil;
    if (![path isKindOfClass:NSString.class] || path.length == 0 ||
        route < OSMAccessRouteAuto || route > OSMAccessRouteContainerManager) {
        if (error) *error = OSMAccessError(-1, @"Invalid System Access request: empty path or unknown route.");
        return -1;
    }

    BOOL mobileGestalt = [GXMGTokenAccess handlesPath:path];

    // Manual routes are honoured exactly; none of them falls back to another mechanism.
    if (route == OSMAccessRouteContainerManager) {
        return OSMAcquireViaContainerManager(path, actualRoute, error);
    }
    if (route == OSMAccessRouteHotd0g) {
        return mobileGestalt ? OSMAcquireMobileGestalt(path, OSMAccessRouteHotd0g, actualRoute, error)
                             : OSMAcquireViaHotd0g(path, actualRoute, error);
    }
    if (route == OSMAccessRouteWorseQuery) {
        return mobileGestalt ? OSMAcquireMobileGestalt(path, OSMAccessRouteWorseQuery, actualRoute, error)
                             : OSMAcquireViaWorseQuery(path, actualRoute, error);
    }

    // Auto: the MobileGestalt cache has its own route and never falls back.
    if (mobileGestalt) return OSMAcquireMobileGestalt(path, OSMAccessRouteAuto, actualRoute, error);

    // Auto for everything else: container manager (only when entitled), hotd0g, worse_query.
    int64_t directError = GXSystemGroupErrorUnsupported;
    if ([GXSystemGroupAccess handlesPath:path] && [GXSystemGroupAccess entitled]) {
        directError = [GXSystemGroupAccess acquirePath:path];
        if (directError >= 0) {
            OSMSetRoute(actualRoute, OSMAccessRouteContainerManager);
            return directError;
        }
    }

    int64_t hotError = GXHotd0gErrorUnsupported;
    if ([GXHotd0gAccess supported] && !OSMSystemAccessDeadlineExceeded()) {
        hotError = OSMAcquireViaHotd0g(path, NULL, NULL);
        if (hotError >= 0) {
            OSMSetRoute(actualRoute, OSMAccessRouteHotd0g);
            return hotError;
        }
    }

    // worse_query was patched in iOS 27.3 beta 2; trying it on 27.3+
    // only adds daemon load and -6 noise (upstream WQFiles skips it).
    NSError *worseError = nil;
    int64_t worseHandle = GXHotd0gErrorUnsupported;
    if (!OSMNeedsMobileGestaltRace() && !OSMSystemAccessDeadlineExceeded()) {
        worseHandle = OSMAcquireViaWorseQuery(path, NULL, &worseError);
    }
    if (worseHandle >= 0) {
        OSMSetRoute(actualRoute, OSMAccessRouteWorseQuery);
        return worseHandle;
    }

    OSMSetRoute(actualRoute, OSMAccessRouteAuto);
    if (error) {
        NSMutableArray<NSString *> *reasons = [NSMutableArray array];
        if (directError != GXSystemGroupErrorUnsupported) {
            [reasons addObject:[@"container_manager: " stringByAppendingString:
                                [GXSystemGroupAccess descriptionForError:directError]]];
        }
        if (hotError != GXHotd0gErrorUnsupported) {
            [reasons addObject:[@"hotd0g: " stringByAppendingString:
                                [GXHotd0gAccess descriptionForError:hotError]]];
        }
        if (worseError.localizedDescription) [reasons addObject:worseError.localizedDescription];
        if (!reasons.count) [reasons addObject:@"No System Access route is supported on this build."];
        // Report the hotd0g failure as the headline code when hotd0g was
        // actually attempted: worse_query's -6 (patched on 27.3) otherwise
        // masquerades as the overall result and hides the real refusal.
        int64_t headline = hotError != GXHotd0gErrorUnsupported ? hotError : worseHandle;
        *error = OSMAccessError((NSInteger)headline, [reasons componentsJoinedByString:@"\n"]);
        return headline;
    }
    return hotError != GXHotd0gErrorUnsupported ? hotError : worseHandle;
}

int64_t OSMSystemAccessAcquire(NSString *path, NSInteger route,
                               NSInteger *actualRoute, NSError **error) {
    int64_t handle = OSMSystemAccessAcquireImpl(path, route, actualRoute, error);
    // Propagate the deadline marker on every route: several paths
    // (auto's joined reasons, worse_query, the MG race) otherwise
    // report a deadline abort as a plain refusal, and the Swift
    // negative cache — which keys off the marker — would pin a
    // transient abort as a daemon verdict. The original code and
    // reasons are preserved; only the marker is appended.
    if (handle < 0 && error && *error && OSMSystemAccessDeadlineExceeded() &&
        ![(*error).localizedDescription localizedCaseInsensitiveContainsString:@"deadline"]) {
        *error = OSMAccessError((*error).code,
                                [(*error).localizedDescription
                                    stringByAppendingString:@"\nAcquisition deadline exceeded."]);
    }
    return handle;
}

void OSMSystemAccessRelease(int64_t handle) {
    worse_query_release(handle);
}

void OSMSystemAccessReset(void) {
    [GXHotd0gAccess reset];
}

NSDate *OSMSystemAccessBackoffSnapshot(void) {
    return [GXHotd0gAccess retryBackoffDeadline];
}

void OSMSystemAccessResetPreservingBackoff(NSDate *backoffAtSwitch) {
    [GXHotd0gAccess resetPreservingBackoffArmedAfter:backoffAtSwitch];
}

NSDictionary<NSString *, id> *OSMSystemAccessDiagnostics(void) {
    return @{
        @"hotd0g": [GXHotd0gAccess diagnostics],
        @"mobileGestalt": [GXMGTokenAccess diagnostics],
        @"systemGroup": [GXSystemGroupAccess diagnostics],
    };
}

NSDictionary<NSString *, id> *OSMSystemAccessBridgeStatus(void) {
    NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
    NSArray<NSString *> *groups = GXEntitlementsReader.usableAppGroups;
    return @{
        @"osVersion": [NSString stringWithFormat:@"%ld.%ld.%ld",
                       (long)version.majorVersion, (long)version.minorVersion, (long)version.patchVersion],
        @"hotd0gSupported": @([GXHotd0gAccess supported]),
        @"containerManagerEntitled": @([GXSystemGroupAccess entitled]),
        @"worseQueryGroups": @(groups.count),
        @"mobileGestaltNeedsRace": @(OSMNeedsMobileGestaltRace()),
    };
}
