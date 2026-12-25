// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const OSMSystemAccessErrorDomain;

/// Route indices shared with `AccessRoute` on the Swift side.
typedef NS_ENUM(NSInteger, OSMAccessRoute) {
    OSMAccessRouteAuto = 0,
    OSMAccessRouteHotd0g = 1,
    OSMAccessRouteWorseQuery = 2,
    OSMAccessRouteContainerManager = 3,
};

/// Consumes a real sandbox extension covering `path`.
///
/// `route` is an `OSMAccessRoute`. A manual route is honoured exactly: hotd0g never
/// falls back to worse_query or the container manager, worse_query never falls back to
/// hotd0g, and container-manager never falls back to anything. Auto picks the working
/// route for the path: the MobileGestalt cache always goes through `GXMGTokenAccess`
/// (hotd0g parent grant plus race on 27.3+), every other path tries the container
/// manager (only when entitled), then hotd0g, then worse_query.
///
/// Returns the consumed handle (>= 0) and reports the route that produced it through
/// `actualRoute`. On failure the handle is negative, `actualRoute` names the route that
/// actually failed and `error` carries the numeric code and a readable reason.
int64_t OSMSystemAccessAcquire(NSString *path, NSInteger route,
                               NSInteger * _Nullable actualRoute,
                               NSError * _Nullable * _Nullable error);

/// Cooperative deadline for the in-flight acquisition (seconds since
/// 1970, 0 = none). Bridge loops check it between attempts so a
/// zombie call cannot hold the serialization semaphore for minutes;
/// a single in-flight daemon query may overrun once.
void OSMSystemAccessSetDeadline(double epochSeconds);
BOOL OSMSystemAccessDeadlineExceeded(void);

/// Releases a handle returned by `OSMSystemAccessAcquire` exactly once.
void OSMSystemAccessRelease(int64_t handle);

/// Drops cached hotd0g connection state after the user applies a different route.
void OSMSystemAccessReset(void);
NSDate *_Nullable OSMSystemAccessBackoffSnapshot(void);
void OSMSystemAccessResetPreservingBackoff(NSDate *_Nullable backoffAtSwitch);

/// Resolves and identity-checks an app's real data container without retaining a lease.
NSString * _Nullable OSMSystemAccessResolveDataContainer(
    NSString *identifier,
    NSInteger route,
    NSInteger * _Nullable actualRoute,
    NSError * _Nullable * _Nullable error
);

/// Last attempt of every route, for logs and the About summary.
NSDictionary<NSString *, id> *OSMSystemAccessDiagnostics(void);

/// Static route availability. Reads OS version and entitlements only: no path is opened,
/// no XPC connection is made, so it is safe to call from diagnostics and tests.
NSDictionary<NSString *, id> *OSMSystemAccessBridgeStatus(void);

NS_ASSUME_NONNULL_END
