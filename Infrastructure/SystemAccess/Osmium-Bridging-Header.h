#pragma once
#import "Upstream/OSMSystemAccessBridge.h"
#import "Upstream/GXHotd0gAccess.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

/// Opens a directory without following a symlink at the final component.
static inline int osmOpenDirectory(const char * _Nonnull path) {
    return open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
}

/// Opens a child directory relative to an already-open parent descriptor.
static inline int osmOpenChild(int parent, const char * _Nonnull name) {
    return openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
}

/// Opens a regular file relative to `parent`. Anything that is not a regular file is
/// rejected and `errno` is set to EINVAL.
static inline int osmOpenRegular(int parent, const char * _Nonnull name) {
    int fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    struct stat info;
    int error = fstat(fd, &info) < 0 ? errno : (S_ISREG(info.st_mode) ? 0 : EINVAL);
    if (!error) return fd;
    close(fd);
    errno = error;
    return -1;
}

/// Creates a staging file that cannot already exist and cannot be a symlink.
static inline int osmCreateStage(int parent, const char * _Nonnull name) {
    return openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
}

/// Duplicate directory stream over `parent`, so listing never re-resolves the path.
static inline DIR * _Nullable osmListDirectory(int parent) {
    int fd = osmOpenChild(parent, ".");
    if (fd < 0) return NULL;
    DIR *stream = fdopendir(fd);
    if (!stream) {
        int error = errno;
        close(fd);
        errno = error;
    }
    return stream;
}

/// Next entry name, or NULL at the end of the stream. `errno` is cleared first so the
/// caller can tell "end of directory" from a read error.
static inline const char * _Nullable osmNextEntry(DIR * _Nonnull stream) {
    errno = 0;
    struct dirent *entry = readdir(stream);
    return entry ? entry->d_name : NULL;
}

/// 1 = regular file, 2 = directory, 0 = anything else, -1 = error. Never follows links.
static inline int osmEntryKind(int parent, const char * _Nonnull name, struct stat * _Nonnull info) {
    if (fstatat(parent, name, info, AT_SYMLINK_NOFOLLOW) < 0) return -1;
    if (S_ISREG(info->st_mode)) return 1;
    if (S_ISDIR(info->st_mode)) return 2;
    return 0;
}
