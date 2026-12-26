// SPDX-License-Identifier: GPL-3.0-only
//
//  GXSystemGroupAccess.m
//  GestaltX
//
//  See GXSystemGroupAccess.h. The query shape is the one that reproduced on a 27.3
//  (24C65) guest with com.apple.private.MobileContainerManager.allowed (or
//  ...otherIdLookup): class 13, the systemgroup identifier, part 3, flags
//  0x0000008000000000. Everything else about it is defensive: the part is derived
//  from the path, the token path is checked against the container root, and a token
//  that points elsewhere is released instead of handed to the caller.

#import "GXSystemGroupAccess.h"

#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdlib.h>
#import <string.h>
#import <xpc/xpc.h>

static NSString *const kSystemGroupRoot = @"/private/var/containers/Shared/SystemGroup/";

static void GXAppendLogLine(NSString *path, NSString *payload) {
    // O_APPEND single write: seek+write can clobber a concurrent
    // writer (or the Swift session header) and the old atomic
    // fallback could rename over a freshly cleared log.
    if (!path.length) return;
    NSData *data = [payload dataUsingEncoding:NSUTF8StringEncoding];
    int fd = open(path.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    const uint8_t *bytes = data.bytes;
    NSUInteger remaining = data.length;
    while (remaining > 0) {
        ssize_t written = write(fd, bytes, remaining);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) break;
        bytes += written;
        remaining -= (NSUInteger)written;
    }
    close(fd);
}

static void GXSLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void GXSLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSLog(@"[systemgroup] %@", line);
    {
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *path = [documents stringByAppendingPathComponent:@"osmium-system-access.log"];
        NSString *payload = [[@"[systemgroup] " stringByAppendingString:line] stringByAppendingString:@"\n"];
        GXAppendLogLine(path, payload);
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:@"Osmium.systemAccess.log"
                                                       object:nil
                                                     userInfo:@{@"message": [@"[systemgroup] " stringByAppendingString:line]}];
}

typedef void *(*qc_create_t)(void);
typedef void (*qc_class_t)(void *, uint64_t);
typedef void (*qc_group_t)(void *, xpc_object_t);
typedef void (*qc_flags_t)(void *, uint64_t);
typedef void (*qc_part_t)(void *, uint64_t);
typedef void *(*qc_result_t)(void *);
typedef void (*qc_free_t)(void *);
typedef char *(*qc_token_t)(void *);
typedef int64_t (*ext_consume_t)(const char *);
typedef int (*ext_release_t)(int64_t);

static NSDictionary *gLastAttempt;

static NSString *GXSTokenPath(NSString *token) {
    for (NSString *piece in [token componentsSeparatedByString:@";"]) {
        if ([piece hasPrefix:@"/"]) return piece;
    }
    return @"";
}

/// Path → part. Only the parts that are known to be safe are mapped: anything else
/// stays on Caches, which is where the MobileGestalt cache lives.
static uint64_t GXSPartForPath(NSString *path) {
    if ([path containsString:@"/Library/Preferences"]) return 2;
    if ([path containsString:@"/SystemData"]) return 6;
    return 3;   // Library/Caches
}

@implementation GXSystemGroupAccess

+ (BOOL)handlesPath:(NSString *)path {
    return [path hasPrefix:kSystemGroupRoot];
}

+ (BOOL)entitled {
    static BOOL entitled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // SecTask is private API without a public header, so bind it at runtime.
        typedef CFTypeRef (*create_task_t)(CFAllocatorRef);
        typedef CFTypeRef (*copy_value_t)(CFTypeRef, CFStringRef, CFErrorRef *);
        void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
        create_task_t createTask = security ? (create_task_t)dlsym(security, "SecTaskCreateFromSelf") : NULL;
        copy_value_t copyValue = security ? (copy_value_t)dlsym(security, "SecTaskCopyValueForEntitlement") : NULL;
        CFTypeRef task = createTask ? createTask(kCFAllocatorDefault) : NULL;
        if (!task || !copyValue) return;
        for (NSString *key in @[@"com.apple.private.MobileContainerManager.allowed",
                                @"com.apple.private.MobileContainerManager.otherIdLookup"]) {
            CFTypeRef value = copyValue(task, (__bridge CFStringRef)key, NULL);
            if (!value) continue;
            if (CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value)) entitled = YES;
            CFRelease(value);
            if (entitled) break;
        }
        CFRelease(task);
        GXSLog(@"container-manager privilege present: %d", entitled);
    });
    return entitled;
}

+ (int64_t)acquirePath:(NSString *)path {
    if (![self handlesPath:path]) return GXSystemGroupErrorUnsupported;

    NSString *rest = [path substringFromIndex:kSystemGroupRoot.length];
    NSArray<NSString *> *components = [rest componentsSeparatedByString:@"/"];
    // Container root alone is a valid query: the group identifier
    // is the first component; requiring a subpath made every
    // .systemGroup(id) acquire fail -21 on this route.
    if (components.count < 1 || !components[0].length) return GXSystemGroupErrorUnsupported;
    NSString *group = components[0];
    uint64_t part = GXSPartForPath(path);

    static dispatch_once_t once;
    static qc_create_t create;
    static qc_class_t setClass;
    static qc_group_t setGroup;
    static qc_flags_t setFlags;
    static qc_part_t setPart;
    static qc_result_t getResult;
    static qc_free_t freeQuery;
    static qc_token_t copyToken;
    static ext_consume_t consume;
    static ext_release_t release;
    dispatch_once(&once, ^{
        void *library = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW);
        if (library) {
            create = (qc_create_t)dlsym(library, "container_query_create");
            setClass = (qc_class_t)dlsym(library, "container_query_set_class");
            setGroup = (qc_group_t)dlsym(library, "container_query_set_group_identifiers");
            setFlags = (qc_flags_t)dlsym(library, "container_query_operation_set_flags");
            setPart = (qc_part_t)dlsym(library, "container_query_operation_set_part");
            getResult = (qc_result_t)dlsym(library, "container_query_get_single_result");
            freeQuery = (qc_free_t)dlsym(library, "container_query_free");
            copyToken = (qc_token_t)dlsym(library, "container_copy_sandbox_token");
        }
        consume = (ext_consume_t)dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
        release = (ext_release_t)dlsym(RTLD_DEFAULT, "sandbox_extension_release");
    });
    if (!create || !setClass || !setGroup || !setFlags || !setPart || !getResult || !freeQuery ||
        !copyToken || !consume) {
        GXSLog(@"libsystem_containermanager or a symbol is missing");
        return GXSystemGroupErrorLibrary;
    }

    const uint64_t flagSets[2] = {0x0000008000000000ULL, 0x0000000800000000ULL};
    int64_t finalError = GXSystemGroupErrorRefused;
    for (int attempt = 0; attempt < 2; attempt++) {
        void *query = create();
        if (!query) return GXSystemGroupErrorLibrary;
        setClass(query, 13);
        setGroup(query, xpc_string_create(group.UTF8String));
        setPart(query, part);
        setFlags(query, flagSets[attempt]);
        void *result = getResult(query);
        char *token = result ? copyToken(result) : NULL;
        if (!token) {
            GXSLog(@"%@ group=%@ part=%llu flags=0x%llx: no token", result ? @"refused" : @"no result",
                   group, (unsigned long long)part, (unsigned long long)flagSets[attempt]);
            freeQuery(query);
            continue;
        }
        NSString *text = [NSString stringWithUTF8String:token] ?: @"";
        NSString *tokenPath = GXSTokenPath(text);
        free(token);
        freeQuery(query);

        // Token must cover the REQUESTED path, not merely sit in
        // the container: a Caches-part token for a
        // ConfigurationProfiles request would consume fine, fail
        // the leaf open, and poison auto route (no hotd0g fallback).
        NSString *normalizedToken = tokenPath;
        if ([normalizedToken hasPrefix:@"/var/"]) {
            normalizedToken = [@"/private" stringByAppendingString:normalizedToken];
        }
        while (normalizedToken.length > 1 &&
               [normalizedToken hasSuffix:@"/"]) {
            normalizedToken = [normalizedToken substringToIndex:normalizedToken.length - 1];
        }
        // Empty token path must never cover: @"" + @"/" prefixes
        // every absolute path.
        BOOL covers = normalizedToken.length > 0 &&
            ([path isEqualToString:normalizedToken] ||
             [path hasPrefix:[normalizedToken stringByAppendingString:@"/"]]);
        int64_t handle = -1;
        if (covers) {
            NSMutableData *terminated = [[text dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
            char nul = 0;
            [terminated appendBytes:&nul length:1];
            handle = consume(terminated.bytes);
        }
        gLastAttempt = @{@"path": path, @"group": group, @"part": @(part),
                         @"flags": @(flagSets[attempt]), @"tokenPath": tokenPath,
                         @"covers": @(covers), @"handle": @(handle)};
        GXSLog(@"%@ group=%@ part=%llu token=%@ covers=%d handle=%lld", covers ? @"granted" : @"mismatch",
               group, (unsigned long long)part, covers, (long long)handle);
        if (!covers) {
            if (handle >= 0 && release) release(handle);
            finalError = GXSystemGroupErrorMismatch;
            continue;
        }
        if (handle < 0) return GXSystemGroupErrorConsume;
        return handle;
    }
    return finalError;
}

+ (NSDictionary<NSString *, id> *)diagnostics {
    return gLastAttempt ?: @{};
}

+ (NSString *)descriptionForError:(int64_t)code {
    switch (code) {
        case GXSystemGroupErrorUnsupported: return @"not a SystemGroup path";
        case GXSystemGroupErrorLibrary: return @"container manager unavailable";
        case GXSystemGroupErrorRefused: return @"no token — sign with a container-manager privilege";
        case GXSystemGroupErrorConsume: return @"the scope token was rejected";
        case GXSystemGroupErrorMismatch: return @"token pointed at another container";
        default: return @"unknown SystemGroup failure";
    }
}

@end

// sandbox_extension_consume takes a NUL-terminated token; the container manager hands
// back an NSString, so the caller above re-terminates it. Kept here so the only
// platform assumption is in one place.
