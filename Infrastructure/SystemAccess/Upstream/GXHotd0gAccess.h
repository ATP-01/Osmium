// SPDX-License-Identifier: GPL-3.0-only
//
//  GXHotd0gAccess.h
//  GestaltX
//
//  hotd0g backend. Adapted from hotd0g - a sandbox escape for iOS 15.0 to 27.3 (RC),
//  Copyright (C) 2026 Simon Münch (lostfnm), GPL-3.0.
//  https://github.com/lostfnm/hotd0g
//
//  Why this exists: worse_query is fixed from iOS 27.3 beta 2 on
//  (containermanagerd canonicalizes the container data root before building part URLs),
//  so GestaltX needs a second, independent route on 27.3 and later. hotd0g reaches
//  /private/var/mobile/{Containers,Media,Library} by asking siriactionsd
//  (com.apple.siri.VoiceShortcuts.xpc) to resolve a bookmark we forged:
//
//    fp:/<blob>/<provider>/<domain>/<item>
//
//  -resolveBookmarkData:completion: has no VCAccessSpecifier check and never verifies
//  <blob>, so the FileProvider we name resolves <item> inside its own sandbox.
//  PhotosFileProvider traverses out of its tree into Containers/Media; LocalStorage
//  resolves `fid=<inode>` for anything we can name an inode for.
//
//  The consumed scope token is a plain sandbox extension handle, so callers release it
//  with sandbox_extension_release (worse_query_release) like any other lease.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, GXHotd0gError) {
    GXHotd0gErrorUnsupported = -1,   // not a device build / OS outside 15.0 - 27.x
    GXHotd0gErrorConnect = -2,       // VoiceShortcuts XPC did not answer the control call
    GXHotd0gErrorCarrier = -3,       // no bookmark could be used as a carrier
    GXHotd0gErrorForge = -4,         // carrier bookmark rewrite failed
    GXHotd0gErrorRefused = -5,       // daemon answered without a scope token
    GXHotd0gErrorTimeout = -6,       // no reply from resolveBookmarkData:
    GXHotd0gErrorNoInode = -7,       // LocalStorage route: target inode unknown
    GXHotd0gErrorConsume = -8,       // sandbox_extension_consume rejected the token
    GXHotd0gErrorOutside = -9,       // target outside every root this route reaches
    GXHotd0gErrorBackoff = -10,     // 60s retry backoff in force; daemon NOT contacted
};

typedef NS_ENUM(NSInteger, GXAccessRoute) {
    GXAccessRouteAuto = 0,           // default: pick the working route automatically
    GXAccessRouteHotd0g = 1,         // force siriactionsd bookmark forge
    GXAccessRouteWorseQuery = 2,     // force App Group / Library.Caches route
};

/// NSUserDefaults key holding the selected GXAccessRoute; shared with Swift.
extern NSString *const GXAccessRouteDefaultsKey;

/// Selected route (default GXAccessRouteAuto).
GXAccessRoute GXAccessRouteSelected(void);
/// Persist a route and drop the previous hotd0g connection/cache.
void GXSetAccessRoute(GXAccessRoute route);
/// "auto" / "hotd0g" / "worse_query".
NSString *GXAccessRouteName(GXAccessRoute route);

/// Carrier-learning outcome for one resolve attempt (0.3.9).
/// Only a token that resolved to the requested path AND
/// consumed successfully counts as success; a token that
/// resolved back to the carrier (discard, e.g.
/// .GlobalPreferences via the Caches carrier) is neutral,
/// never a success.
typedef NS_ENUM(NSInteger, GXCarrierOutcome) {
    GXCarrierOutcomeSuccess = 0,
    GXCarrierOutcomeRefused = 1,
    GXCarrierOutcomeDiscarded = 2,
    GXCarrierOutcomeTransient = 3,
};

@interface GXHotd0gAccess : NSObject

+ (BOOL)supported;
/// Short build tag, also shown in About so a stale install is obvious.
+ (NSString *)backendTag;
/// Connected AND the harness control call replied. Cached; `reset` clears it.
+ (BOOL)available;
+ (void)reset;
/// Current 60s no-scope retry backoff deadline, if armed. Snapshot
/// before a leaf attempt so the ancestor fallback can tell a backoff
/// that attempt armed from one that was already in force.
+ (NSDate *_Nullable)retryBackoffDeadline;
+ (void)resetPreservingBackoffArmedAfter:(NSDate *_Nullable)snapshot;
/// Clears the retry backoff only when it was armed after `previous`
/// was snapshotted (i.e. by the leaf attempt itself): the ancestor
/// fallback in the same bridge call must not be blocked by the leaf
/// failure, but a pre-existing backoff that rejected the leaf must
/// keep blocking the ancestor too. Returns NO in that case.
+ (BOOL)clearRetryBackoffArmedSince:(NSDate *_Nullable)previous;

/// Consume a scope for `path`. Returns a sandbox extension handle (>= 0) or GXHotd0gError.
+ (int64_t)acquirePath:(NSString *)path;
/// Resolve a plain bookmark of `path` through siriactionsd (ungated method). Used
/// when the path itself is bookmarkable by the app, e.g. the App Group parent.
+ (int64_t)acquireDirectBookmarkPath:(NSString *)path;
/// YES once a strategy has actually been probed/connected
/// (gStrategyInUse >= 0). Cold-start direct attempts pin
/// strategy 0 without probing the rest (Gemini R1 P1-3).
+ (BOOL)hasProbedStrategy;
/// Direct variant for callers that early-return on transient
/// failure instead of falling back to acquirePath: a
/// known-strategy Connect/Timeout arms the 60s backoff and
/// drops the stuck connection, like acquirePath does.
+ (int64_t)acquireDirectBookmarkPath:(NSString *)path
    armBackoffOnTransientFailure:(BOOL)armBackoff;
+ (int64_t)acquirePath:(NSString *)path
                 route:(NSString *_Nullable *_Nullable)route
                detail:(NSDictionary<NSString *, id> *_Nullable *_Nullable)detail;

/// Which sub-route a path would use: "photos", "fid" or "none".
+ (NSString *)plannedRouteForPath:(NSString *)path;

/// Pure carrier ordering: anchors sorted by learned score
/// descending, original order kept on ties (stable).
+ (NSArray<NSString *> *)orderedCarrierAnchors:(NSArray<NSString *> *)anchors
                                        scores:(NSDictionary<NSString *, NSNumber *> *)scores;
/// Pure score update for one outcome.
+ (NSInteger)updatedCarrierScore:(NSInteger)score afterOutcome:(GXCarrierOutcome)outcome;

+ (NSDictionary<NSString *, id> *)diagnostics;
+ (NSString *)descriptionForError:(int64_t)code;

@end

NS_ASSUME_NONNULL_END
