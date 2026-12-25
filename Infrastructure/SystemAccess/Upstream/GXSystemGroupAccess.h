// SPDX-License-Identifier: GPL-3.0-only
//
//  GXSystemGroupAccess.h
//  GestaltX
//
//  Direct SystemGroup route. containermanagerd will issue a scope for a
//  systemgroup container to a client that carries one of the container-manager
//  privileges:
//
//      com.apple.private.MobileContainerManager.allowed
//      com.apple.private.MobileContainerManager.otherIdLookup
//
//  Verified on a 27.3 (24C65) guest: class 13 + group
//  systemgroup.com.apple.mobilegestaltcache + part 3 hands back a token for
//  .../Library/Caches, which covers com.apple.MobileGestalt.plist. `lookup` alone
//  and no entitlement at all both come back without a token, and asking for other
//  parts makes containermanagerd_system assert ("Cannot handle user managed assets
//  path from ContainerPath"), so the part is derived from the path and nothing else
//  is probed.
//
//  This is the only route that reaches the MobileGestalt cache, and it only exists
//  when the app is signed with one of those entitlements.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, GXSystemGroupError) {
    GXSystemGroupErrorUnsupported = -21,   // not a SystemGroup path
    GXSystemGroupErrorLibrary = -22,       // libsystem_containermanager or a symbol is missing
    GXSystemGroupErrorRefused = -23,        // daemon answered without a token (no privilege)
    GXSystemGroupErrorConsume = -24,        // sandbox_extension_consume rejected the token
    GXSystemGroupErrorMismatch = -25,       // token is for another container
};

@interface GXSystemGroupAccess : NSObject

/// Root that this route covers.
+ (BOOL)handlesPath:(NSString *)path;
/// Does this build carry a container-manager privilege that the daemon accepts?
+ (BOOL)entitled;
/// Consume a scope for a SystemGroup path; returns a sandbox extension handle or
/// GXSystemGroupError. Release with sandbox_extension_release (worse_query_release).
+ (int64_t)acquirePath:(NSString *)path;
/// Last attempt, for logs and the About summary.
+ (NSDictionary<NSString *, id> *)diagnostics;
+ (NSString *)descriptionForError:(int64_t)code;

@end

NS_ASSUME_NONNULL_END
