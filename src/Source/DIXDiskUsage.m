// Streaming disk usage queries. SPDX-License-Identifier: GPL-3.0-or-later
#import "DIXDiskUsage.h"
#import "DIXDuplicates.h"
#include "DIXBulkReader.h"
#include "DIXBulkScanner.h"
#include <fcntl.h>
#include <limits.h>
#include <time.h>
#include <sys/stat.h>

static NSString *PathString(const char *path)
{
    return [[NSFileManager defaultManager] stringWithFileSystemRepresentation:path length:strlen(path)];
}

NSDictionary *DIXDiskOverview(void)
{
    struct statfs *mounts;
    int count = getmntinfo(&mounts, MNT_NOWAIT);
    NSMutableArray *volumes = [NSMutableArray array];
    for (int i = 0; i < count; ++i) {
        struct statfs *volume = &mounts[i];
        if (!(volume->f_flags & MNT_LOCAL)) continue;
        NSString *path = PathString(volume->f_mntonname);
        if (![path isEqual:@"/"] && ![path isEqual:@"/System/Volumes/Data"]
            && ![path hasPrefix:@"/Volumes/"]) continue;
        [volumes addObject:@{
            @"path": path, @"capacity_bytes": @(volume->f_blocks * (uint64_t)volume->f_bsize),
            @"available_bytes": @(volume->f_bavail * (uint64_t)volume->f_bsize),
            @"read_only": (volume->f_flags & MNT_RDONLY) ? @YES : @NO
        }];
    }
    // Give agents usable starting points even when a scan of all of ~ would
    // time out. Do not enumerate the user's home or inspect file contents.
    NSMutableArray *paths = [NSMutableArray array];
    for (NSString *candidate in @[@"~/Library/Caches", @"~/Library/Developer", @"~/Library/Application Support",
                                  @"~/Downloads", @"~/.cache", @"~/.local/share", @"~/.colima",
                                  @"~/.docker", @"~/.ollama", @"~/.npm", @"/Applications", @"/Users"]) {
        NSString *path = candidate.stringByExpandingTildeInPath;
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode))
            [paths addObject:path];
    }
    return @{@"volumes": volumes, @"home": NSHomeDirectory(), @"suggested_paths": paths,
             @"note": @"Use disk_usage on one folder at a time. APFS volumes can share capacity. Do not sum them."};
}

typedef struct { uint64_t allocated, logical; } Sizes;
typedef struct { char *path; Sizes sizes; bool folder; } Hit;
typedef struct { Hit hits[DIXMaxResults]; unsigned count; } Ranking;

typedef struct {
    char path[PATH_MAX];
    DIXInodeSet *inodes;
    DIXDuplicates *index;
    const char *suffix;
    size_t suffixLength;
    struct attrlist attributes;
    unsigned limit;
    bool logical, stopped;
    uint64_t deadline;
    NSProgress *progress;
    Ranking children, folders, files;
    uint64_t fileCount, folderCount, duplicates, links, excluded, errors;
    NSMutableArray *examples;
    int rootError;
} Query;

static uint64_t Score(Query *q, Sizes s)
{
    return q->logical ? s.logical : s.allocated;
}

// The lists are tiny. Reject most entries by checking the last score before
// copying any paths. Resolve ties by path, independent of enumeration order.
static void Rank(Query *q, Ranking *list, Sizes sizes, bool folder)
{
    unsigned i = list->count;
    uint64_t score = Score(q, sizes);
    while (i > 0) {
        Hit *previous = &list->hits[i - 1];
        uint64_t other = Score(q, previous->sizes);
        if (other > score || (other == score && strcmp(previous->path, q->path) <= 0))
            break;
        --i;
    }
    if (i == q->limit) return;
    if (list->count == q->limit)
        free(list->hits[list->count - 1].path);
    else
        ++list->count;
    memmove(list->hits + i + 1, list->hits + i, (list->count - i - 1) * sizeof(Hit));
    list->hits[i] = (Hit){strdup(q->path), sizes, folder};
}

static NSArray *TakeResults(Ranking *list)
{
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:list->count];
    for (unsigned i = 0; i < list->count; ++i) {
        Hit hit = list->hits[i];
        [items addObject:@{@"path": PathString(hit.path), @"type": hit.folder ? @"directory" : @"file",
                           @"allocated_bytes": @(hit.sizes.allocated), @"logical_bytes": @(hit.sizes.logical)}];
        free(hit.path);
    }
    return items;
}

static void RecordError(Query *q, int code)
{
    ++q->errors;
    if (q->errors <= 3)
        [q->examples addObject:@{@"path": PathString(q->path), @"error": @(strerror(code))}];
}

static bool ShouldStop(Query *q)
{
    if (!q->stopped)
        q->stopped = q->progress.cancelled || clock_gettime_nsec_np(CLOCK_MONOTONIC) >= q->deadline;
    return q->stopped;
}

// One open directory and one bulk buffer per active level. The caller owns
// fd. openat keeps descent relative to the actual parent, never a symlink.
static Sizes Walk(Query *q, int fd, size_t length, unsigned depth)
{
    Sizes total = {0};
    size_t prefix = length == 1 ? 1 : length + 1;
    // Parent buffers remain live during descent. Use a smaller batch than
    // the GUI, whose buffer count is bounded by the number of workers.
    enum { QueryBufferSize = 16 * 1024 };
    char *buffer = malloc(QueryBufferSize);
    while (!ShouldStop(q)) {
        int n = getattrlistbulk(fd, &q->attributes, buffer, QueryBufferSize, 0);
        if (n <= 0) {
            if (n < 0) {
                if (errno == EINTR) continue;
                if (depth == 0) q->rootError = errno;
                RecordError(q, errno);
            }
            break;
        }
        char *cursor = buffer;
        for (int i = 0; i < n && !q->stopped; ++i) {
            DIXBulkEntry entry = DIXNextBulkEntry(&cursor);
            if (entry.error || entry.objectType == VNON) {
                RecordError(q, entry.error ?: EIO);
                continue;
            }
            if (entry.isMountPoint || DIXSkipEntry(entry.name, length == 1)) {
                ++q->excluded;
                continue;
            }
            if (entry.objectType == VLNK) {
                ++q->links;
                continue;
            }
            bool folder = entry.objectType == VDIR;
            if (!folder && entry.objectType != VREG) {
                ++q->excluded;
                continue;
            }
            size_t nameLength = strlen(entry.name);
            if (prefix + nameLength >= sizeof(q->path)) {
                RecordError(q, ENAMETOOLONG);
                continue;
            }
            q->path[prefix - 1] = '/';
            memcpy(q->path + prefix, entry.name, nameLength + 1);
            Sizes sizes = {entry.physicalSize, entry.logicalSize};
            if (folder) {
                int child = openat(fd, entry.name, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
                if (child < 0) {
                    RecordError(q, errno);
                    q->path[length] = 0;
                    continue;
                }
                ++q->folderCount;
                sizes = Walk(q, child, prefix + nameLength, depth + 1);
                close(child);
                if (!q->index && depth > 0) Rank(q, &q->folders, sizes, true);
            } else {
                if (!entry.hasSizes) {
                    RecordError(q, EIO);
                    q->path[length] = 0;
                    continue;
                }
                ++q->fileCount;
                if (q->index) {
                    if (!q->suffix || (nameLength >= q->suffixLength &&
                        !strcasecmp(entry.name + nameLength - q->suffixLength, q->suffix)))
                        DIXDuplicatesAdd(q->index, q->path, entry.inode, sizes.logical, entry.hardlinkInode != 0);
                    q->path[length] = 0;
                    continue;
                }
                if (entry.hardlinkInode && !DIXInodeSetAdd(q->inodes, entry.hardlinkInode)) {
                    ++q->duplicates;
                    q->path[length] = 0;
                    continue;
                }
                Rank(q, &q->files, sizes, false);
            }
            if (!q->index && depth == 0) Rank(q, &q->children, sizes, folder);
            total.allocated += sizes.allocated;
            total.logical += sizes.logical;
            q->path[length] = 0;
        }
    }
    free(buffer);
    return total;
}

NSDictionary *DIXDiskQuery(NSString *path, unsigned limit, BOOL logical, unsigned seconds,
                           uint64_t minimum, uint64_t maximum, NSString *suffix,
                           NSProgress *progress, NSString **error)
{
    if ([path isEqual:@"~"] || [path hasPrefix:@"~/"])
        path = [path stringByExpandingTildeInPath];
    if (![path hasPrefix:@"/"] || [path rangeOfString:@"\0"].location != NSNotFound) {
        *error = @"Use an absolute directory path or ~/folder.";
        return nil;
    }
    NSUInteger end = path.length;
    while (end > 1 && [path characterAtIndex:end - 1] == '/') --end;
    path = [path substringToIndex:end];
    const char *root = path.fileSystemRepresentation;
    if (!root || strlen(root) >= PATH_MAX) {
        *error = @"The directory path is too long or invalid.";
        return nil;
    }
    int fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        *error = [NSString stringWithFormat:@"Cannot open directory %@ (%s).", path, strerror(errno)];
        return nil;
    }
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    Query q = {.limit = limit, .logical = logical, .progress = progress,
               .deadline = start + (uint64_t)seconds * NSEC_PER_SEC, .attributes = DIXBulkAttributes(false),
               .inodes = DIXInodeSetCreate(), .examples = [NSMutableArray array]};
    if (minimum && !(q.index = DIXDuplicatesCreate(minimum, maximum))) {
        DIXInodeSetFree(q.inodes);
        close(fd);
        *error = @"Cannot allocate duplicate index.";
        return nil;
    }
    if (suffix) {
        q.suffix = suffix.fileSystemRepresentation;
        q.suffixLength = strlen(q.suffix);
    }
    size_t length = strlcpy(q.path, root, sizeof(q.path));
    Sizes total = Walk(&q, fd, length, 0);
    NSDictionary *matches = nil;
    if (q.index && !q.rootError)
        matches = DIXDuplicatesFinish(q.index, fd, length == 1 ? 1 : length + 1, limit,
                                      progress, q.deadline, q.examples, &q.errors, &q.stopped);
    DIXDuplicatesFree(q.index);
    close(fd);
    DIXInodeSetFree(q.inodes);
    NSArray *children = TakeResults(&q.children);
    NSArray *folders = TakeResults(&q.folders);
    NSArray *files = TakeResults(&q.files);
    if (q.rootError) {
        *error = [NSString stringWithFormat:@"Cannot enumerate %@ (%s).", path, strerror(q.rootError)];
        return nil;
    }
    BOOL partial = q.errors || q.stopped || [matches[@"candidate_limit_skipped"] boolValue]
                   || [matches[@"unknown_private_files"] boolValue];
    NSMutableDictionary *report = [NSMutableDictionary dictionaryWithDictionary:@{
        @"path": path, @"files": @(q.fileCount), @"directories": @(q.folderCount),
        @"skipped_symlinks": @(q.links), @"excluded_entries": @(q.excluded),
        @"partial": @(partial), @"timed_out": @(q.stopped),
        @"errors": @(q.errors), @"error_examples": q.examples,
        @"elapsed_ms": @((clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / NSEC_PER_MSEC)
    }];
    if (suffix) report[@"suffix"] = suffix;
    [report addEntriesFromDictionary:matches ?: @{
        @"rank_by": logical ? @"logical" : @"allocated",
        @"allocated_bytes": @(total.allocated), @"logical_bytes": @(total.logical),
        @"children": children, @"nested_directories": folders, @"largest_files": files,
        @"duplicate_hardlinks": @(q.duplicates),
        @"note": @"Rankings overlap. Hardlinks count once per scan. Allocated bytes may include shared APFS blocks."
    }];
    return report;
}
