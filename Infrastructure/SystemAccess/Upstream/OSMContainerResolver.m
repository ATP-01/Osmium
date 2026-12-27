// SPDX-License-Identifier: GPL-3.0-only
#import "OSMSystemAccessBridge.h"

#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/fsgetpath.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

static NSError *OSMContainerError(NSInteger code, NSString *description) {
    return [NSError errorWithDomain:OSMSystemAccessErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: description}];
}

static BOOL OSMValidContainerIdentifier(NSString *identifier) {
    // Mirrors AppPathSafety.isValidBundleID plus the dot
    // requirement of containerIdentity: length 3-255, no
    // leading/trailing dot, no "..", charset [A-Za-z0-9.-_]
    // (gate L4: '_' was missing here).
    if (![identifier isKindOfClass:NSString.class] || identifier.length < 3 ||
        identifier.length > 255 || ![identifier containsString:@"."] ||
        [identifier hasPrefix:@"."] || [identifier hasSuffix:@"."] ||
        [identifier containsString:@".."]) return NO;
    NSCharacterSet *valid = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"];
    return [identifier rangeOfCharacterFromSet:valid.invertedSet].location == NSNotFound;
}

static BOOL OSMValidApplicationContainerPath(NSString *path) {
    NSString *prefix = @"/private/var/mobile/Containers/Data/Application/";
    if (![path isKindOfClass:NSString.class] || ![path hasPrefix:prefix]) return NO;
    NSString *tail = [path substringFromIndex:prefix.length];
    return tail.length == 36 && [[NSUUID alloc] initWithUUIDString:tail] != nil;
}

static NSString *OSMContainerIdentity(NSString *path) {
    // Mirrors AppPathSafety.containerIdentityXattrNames.
    const char *keys[] = {
        "com.apple.containermanager.identity",
        "com.apple.containermanager.identifier"
    };
    for (NSUInteger index = 0; index < sizeof(keys) / sizeof(keys[0]); index++) {
        // Probe first, cap 64KiB (audit R2): a fixed 4KiB
        // buffer silently failed ERANGE on larger plist
        // blobs; an over-cap attribute is refused before
        // allocating for it.
        ssize_t probed = getxattr(path.fileSystemRepresentation, keys[index],
                                  NULL, 0, 0, XATTR_NOFOLLOW);
        if (probed <= 0 || probed > 65536) continue;
        char *attribute = calloc((size_t)probed + 1, 1);
        if (!attribute) continue;
        ssize_t length = getxattr(path.fileSystemRepresentation, keys[index],
                                  attribute, (size_t)probed, 0, XATTR_NOFOLLOW);
        if (length != probed) { free(attribute); continue; }
        // Same shapes as the Swift shared parser
        // (AppPathSafety.containerIdentity): plist blob with
        // MCMMetadataIdentifier, multiline "identifier:" text,
        // or a plain identifier — NUL-trimmed and validated.
        // The old text-only parse returned "bplist00..." garbage
        // for the plist form and never validated (audit A7).
        NSData *blob = [NSData dataWithBytes:attribute length:(NSUInteger)length];
        id plist = [NSPropertyListSerialization propertyListWithData:blob
                                                               options:0
                                                                format:NULL
                                                                 error:NULL];
        if ([plist isKindOfClass:NSDictionary.class]) {
            // Type-checked inside OSMValidContainerIdentifier
            // (isKindOfClass NSString). A parsed plist without
            // a valid identifier is a verdict for this key:
            // never text-parse its bytes (audit R2).
            NSString *identifier = plist[@"MCMMetadataIdentifier"];
            BOOL valid = OSMValidContainerIdentifier(identifier);
            free(attribute);
            if (valid) return identifier;
            continue;
        }
        if (length >= 8 && memcmp(attribute, "bplist00", 8) == 0) {
            free(attribute);
            continue;
        }
        NSString *value = [[NSString alloc] initWithBytes:attribute
                                                   length:strnlen(attribute, (size_t)length)
                                                 encoding:NSUTF8StringEncoding];
        free(attribute);
        if (!value.length) continue;
        NSCharacterSet *trim = NSCharacterSet.whitespaceAndNewlineCharacterSet;
        for (NSString *line in [value componentsSeparatedByString:@"\n"]) {
            NSString *candidate = [line stringByTrimmingCharactersInSet:trim];
            if ([candidate hasPrefix:@"identifier:"]) {
                NSString *identifier = [[candidate substringFromIndex:11]
                    stringByTrimmingCharactersInSet:trim];
                if (OSMValidContainerIdentifier(identifier)) return identifier;
            }
        }
        NSString *plain = [value stringByTrimmingCharactersInSet:trim];
        if (OSMValidContainerIdentifier(plain)) return plain;
    }
    return nil;
}

static NSString *OSMVerifiedContainer(NSString *path, NSString *identifier,
                                      NSInteger route, NSInteger *actualRoute) {
    if (!OSMValidApplicationContainerPath(path)) return nil;
    NSInteger candidateRoute = route;
    NSError *acquireError = nil;
    int64_t handle = OSMSystemAccessAcquire(path, route, &candidateRoute, &acquireError);
    if (handle < 0) return nil;
    NSString *actual = nil;
    struct stat info;
    @try {
        if (lstat(path.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode)) {
            actual = OSMContainerIdentity(path);
        }
    } @finally {
        OSMSystemAccessRelease(handle);
    }
    if (![actual isEqualToString:identifier]) return nil;
    if (actualRoute) *actualRoute = candidateRoute;
    return path;
}

NSString *OSMSystemAccessResolveDataContainer(NSString *identifier, NSInteger route,
                                               NSInteger *actualRoute, NSError **error) {
    if (actualRoute) *actualRoute = route;
    if (error) *error = nil;
    if (!OSMValidContainerIdentifier(identifier) || route < OSMAccessRouteAuto ||
        route > OSMAccessRouteContainerManager) {
        if (error) *error = OSMContainerError(-1, @"Invalid container identifier or access route.");
        return nil;
    }

    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    [lock lock];
    @try {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSString *key = [@"osmium.systemAccess.container." stringByAppendingString:identifier];
        NSString *cached = [defaults stringForKey:key];
        NSString *verified = OSMVerifiedContainer(cached, identifier, route, actualRoute);
        if (verified) return verified;
        if (cached) [defaults removeObjectForKey:key];

        NSString *root = @"/private/var/mobile/Containers/Data/Application";
        struct statfs volume;
        if (statfs(root.fileSystemRepresentation, &volume) != 0) {
            if (error) *error = OSMContainerError(-2, @"The application container volume is unavailable.");
            return nil;
        }
        NSString *probe = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        int descriptor = open(probe.fileSystemRepresentation,
                              O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (descriptor < 0) {
            if (error) *error = OSMContainerError(-3, @"Could not prepare container discovery.");
            return nil;
        }
        struct stat own;
        struct statfs ownVolume;
        BOOL valid = fstat(descriptor, &own) == 0 && fstatfs(descriptor, &ownVolume) == 0 &&
            memcmp(&volume.f_fsid, &ownVolume.f_fsid, sizeof(fsid_t)) == 0;
        close(descriptor);
        unlink(probe.fileSystemRepresentation);
        if (!valid || (uint64_t)own.st_ino > UINT64_MAX - 100000) {
            if (error) *error = OSMContainerError(-4, @"Container discovery is not available on this volume.");
            return nil;
        }

        uint64_t upper = (uint64_t)own.st_ino + 100000;
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:45];
        char buffer[4096];
        for (uint64_t inode = 1; inode <= upper; inode++) {
            if (!(inode % 4096) && deadline.timeIntervalSinceNow < 0) break;
            @autoreleasepool {
                if (fsgetpath(buffer, sizeof(buffer), &volume.f_fsid, inode) <= 0) continue;
                NSString *path = [NSString stringWithUTF8String:buffer];
                if (!OSMValidApplicationContainerPath(path)) continue;
                verified = OSMVerifiedContainer(path, identifier, route, actualRoute);
                if (verified) {
                    [defaults setObject:verified forKey:key];
                    return verified;
                }
            }
        }
        if (error) *error = OSMContainerError(-5,
            [NSString stringWithFormat:@"No verified data container was found for %@.", identifier]);
        return nil;
    } @finally {
        [lock unlock];
    }
}
