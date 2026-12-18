// Streaming disk usage queries. SPDX-License-Identifier: GPL-3.0-or-later
#import "DIXDiskUsage.h"
#import "DIXDuplicates.h"
#include "DIXBulkReader.h"
#include "DIXBulkScanner.h"
#include <fcntl.h>
#include <limits.h>
#include <time.h>
#include <sys/stat.h>

NSString *DIXPathString(const char *path)
{
    return [[NSFileManager defaultManager] stringWithFileSystemRepresentation:path length:strlen(path)]
        ?: [[[NSString alloc] initWithCString:path encoding:NSMacOSRomanStringEncoding] autorelease]
        ?: @"(unreadable name)";
}

// File names keep the form they were saved in, so an accented letter can be one
// character or two. Compare both sides composed. Plain ASCII needs none of that.
static bool HasSuffix(const char *name, size_t length, const char *suffix, size_t suffixLength)
{
    bool plain = true;
    for (const char *p = suffix; *p; ++p) plain = plain && !(*p & 0x80);
    if (plain)
        return length >= suffixLength && !strcasecmp(name + length - suffixLength, suffix);
    @autoreleasepool {
        const char *composed = DIXPathString(name).precomposedStringWithCanonicalMapping.UTF8String;
        size_t composedLength = strlen(composed);
        return composedLength >= suffixLength && !strcasecmp(composed + composedLength - suffixLength, suffix);
    }
}

NSDictionary *DIXDiskOverview(void)
{
    struct statfs *mounts;
    int count = getmntinfo(&mounts, MNT_NOWAIT);
    NSMutableArray *volumes = [NSMutableArray array];
    for (int i = 0; i < count; ++i) {
        struct statfs *volume = &mounts[i];
        if (!(volume->f_flags & MNT_LOCAL)) continue;
        NSString *path = DIXPathString(volume->f_mntonname);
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
    NSMutableDictionary *snapshot;
    size_t snapshotBytes;
    bool worktree, overflow;
    time_t newest;
    uint64_t privateBytes;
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
        [items addObject:@{@"path": DIXPathString(hit.path), @"type": hit.folder ? @"directory" : @"file",
                           @"allocated_bytes": @(hit.sizes.allocated), @"logical_bytes": @(hit.sizes.logical)}];
        free(hit.path);
    }
    return items;
}

static void RecordError(Query *q, int code)
{
    ++q->errors;
    if (q->errors <= 3)
        [q->examples addObject:@{@"path": DIXPathString(q->path), @"error": @(strerror(code))}];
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
    if (!buffer) { RecordError(q, ENOMEM); return total; }
    while (!ShouldStop(q)) {
        int n = getattrlistbulk(fd, &q->attributes, buffer, QueryBufferSize,
                                    q->worktree ? FSOPT_ATTR_CMN_EXTENDED : 0);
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
            if (q->worktree) {
                if (!entry.hasMtime) RecordError(q, EIO);
                q->newest = MAX(q->newest, entry.modified);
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
                    if (!q->suffix || HasSuffix(entry.name, nameLength, q->suffix, q->suffixLength))
                        DIXDuplicatesAdd(q->index, q->path, entry.inode, sizes.logical, entry.hardlinkInode != 0);
                    q->path[length] = 0;
                    continue;
                }
                if (entry.hardlinkInode && !DIXInodeSetAdd(q->inodes, entry.hardlinkInode)) {
                    ++q->duplicates;
                    q->path[length] = 0;
                    continue;
                }
                if (q->worktree && !entry.hardlinkInode) {
                    if (entry.hasPrivateSize) q->privateBytes += entry.privateSize;
                    else RecordError(q, ENOTSUP);
                }
                Rank(q, &q->files, sizes, false);
            }
            if (q->snapshot && depth == 0 && !q->overflow) {
                // Capture every child before ranking. A small child can grow the most.
                q->snapshotBytes += nameLength;
                if (q->snapshot.count >= 8192 || q->snapshotBytes > (1 << 20))
                    q->overflow = true;
                else
                    q->snapshot[DIXPathString(entry.name)] = @(sizes.allocated);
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

NSString *DIXDirectoryPath(NSString *path, NSString **error)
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
    return path;
}

NSDictionary *DIXDiskQuery(NSString *path, unsigned limit, BOOL logical, unsigned seconds,
                           uint64_t minimum, uint64_t maximum, NSString *suffix,
                           NSProgress *progress, NSString **error)
{
    path = DIXDirectoryPath(path, error);
    if (!path) return nil;
    const char *root = path.fileSystemRepresentation;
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
        q.suffix = suffix.precomposedStringWithCanonicalMapping.UTF8String;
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

// The serial MCP queue owns a small, process-local history. No database or
// background sampling. Only a complete walk can be used as a baseline.
static NSMutableArray *snapshots;

static void AddChange(NSMutableArray *ranking, unsigned limit, NSString *root,
                      NSString *name, NSNumber *before, NSNumber *now)
{
    int64_t delta = now.longLongValue - before.longLongValue;
    if (!delta) return;
    NSUInteger i = 0;
    NSString *path = [root stringByAppendingPathComponent:name];
    for (NSDictionary *row in ranking) {
        long long other = [row[@"delta_bytes"] longLongValue];
        if (llabs(delta) > llabs(other) ||
            (llabs(delta) == llabs(other) && [path compare:row[@"path"]] == NSOrderedAscending)) break;
        ++i;
    }
    if (i == limit) return;
    [ranking insertObject:@{@"path": path, @"previous_bytes": before ?: @0, @"allocated_bytes": now ?: @0,
                            @"delta_bytes": @(delta), @"change": !before ? @"added" : !now ? @"removed" : @"changed"}
                  atIndex:i];
    if (ranking.count > limit) [ranking removeLastObject];
}

NSDictionary *DIXGrowth(NSString *path, NSString *baseline, unsigned limit, unsigned seconds,
                        NSProgress *progress, NSString **error)
{
    path = DIXDirectoryPath(path, error);
    if (!path) return nil;
    NSDictionary *prior = nil;
    if (baseline) {
        for (NSDictionary *item in snapshots)
            if ([baseline isEqual:item[@"snapshot_id"]]) { prior = item; break; }
        if (!prior || ![path isEqual:prior[@"path"]]) {
            *error = @"Unknown, expired or different-directory baseline. Capture a new snapshot without baseline_id.";
            return nil;
        }
    }
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    struct stat identity;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0 || fstat(fd, &identity)) {
        if (fd >= 0) close(fd);
        *error = @"Cannot open the growth directory.";
        return nil;
    }
    if (prior && ([prior[@"device"] intValue] != identity.st_dev ||
                  [prior[@"inode"] unsignedLongLongValue] != identity.st_ino)) {
        close(fd);
        *error = @"The directory was replaced. Capture a new snapshot.";
        return nil;
    }
    Query q = {.attributes = DIXBulkAttributes(false), .progress = progress,
               .deadline = start + (uint64_t)seconds * NSEC_PER_SEC, .inodes = DIXInodeSetCreate(),
               .examples = [NSMutableArray array], .snapshot = [NSMutableDictionary dictionary]};
    size_t length = strlcpy(q.path, path.fileSystemRepresentation, sizeof(q.path));
    Sizes total = Walk(&q, fd, length, 0);
    close(fd);
    DIXInodeSetFree(q.inodes);
    NSMutableDictionary *report = [NSMutableDictionary dictionaryWithDictionary:@{
        @"path": path, @"errors": @(q.errors), @"error_examples": q.examples, @"timed_out": @(q.stopped),
        @"partial": @((BOOL)(q.stopped || q.errors || q.overflow)), @"snapshot_limit_exceeded": @(q.overflow),
        @"elapsed_ms": @((clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / NSEC_PER_MSEC)
    }];
    if ([report[@"partial"] boolValue] || progress.cancelled) {
        report[@"note"] = @"No snapshot or comparison. Retry a smaller accessible folder, or increase the deadline.";
        return report;
    }
    NSString *token = NSUUID.UUID.UUIDString;
    NSNumber *captured = @(NSDate.date.timeIntervalSince1970);
    report[@"captured_at"] = captured;
    report[@"allocated_bytes"] = @(total.allocated);
    report[@"snapshot_id"] = token;
    report[@"child_count"] = @(q.snapshot.count);
    report[@"note"] = @"Pass snapshot_id as baseline_id for the same path in this process. Last eight complete snapshots retained. "
                       "Allocated bytes may include shared blocks. Hard links count at the first path visited. Renames can look like growth.";
    if (prior) {
        NSDictionary *old = prior[@"children"];
        NSMutableArray *up = [NSMutableArray array], *down = [NSMutableArray array];
        for (NSString *name in q.snapshot) {
            NSNumber *a = old[name], *b = q.snapshot[name];
            AddChange(b.longLongValue > a.longLongValue ? up : down, limit, path, name, a, b);
        }
        for (NSString *name in old)
            if (!q.snapshot[name]) AddChange(down, limit, path, name, old[name], nil);
        report[@"baseline_id"] = baseline;
        report[@"baseline_at"] = prior[@"captured_at"];
        report[@"previous_bytes"] = prior[@"allocated_bytes"];
        report[@"delta_bytes"] = @((int64_t)total.allocated - [prior[@"allocated_bytes"] longLongValue]);
        report[@"increases"] = up;
        report[@"decreases"] = down;
    }
    if (!snapshots) snapshots = [[NSMutableArray alloc] init];
    [snapshots addObject:@{@"snapshot_id": token, @"path": path, @"captured_at": captured,
                           @"device": @(identity.st_dev), @"inode": @(identity.st_ino),
                           @"allocated_bytes": @(total.allocated), @"children": q.snapshot}];
    if (snapshots.count > 8) [snapshots removeObjectAtIndex:0];
    return report;
}

NSDictionary *DIXMeasureWorktree(NSString *path, uint64_t deadline, NSProgress *progress)
{
    const char *root = path.fileSystemRepresentation;
    if (!root || strlen(root) >= PATH_MAX) return nil;
    int fd = open(root, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY);
    if (fd < 0) return nil;
    struct stat st;
    if (fstat(fd, &st)) { close(fd); return nil; }
    Query q = {.attributes = DIXBulkAttributes(false), .worktree = true, .progress = progress,
               .deadline = deadline, .inodes = DIXInodeSetCreate(), .newest = st.st_mtime,
               .examples = [NSMutableArray array]};
    q.attributes.commonattr |= ATTR_CMN_MODTIME;
    q.attributes.forkattr = ATTR_CMNEXT_PRIVATESIZE;
    size_t length = strlcpy(q.path, root, sizeof(q.path));
    Sizes total = Walk(&q, fd, length, 0);
    close(fd);
    DIXInodeSetFree(q.inodes);
    return @{@"allocated_bytes": @(total.allocated), @"private_bytes": @(q.privateBytes),
             @"newest_mtime": @(q.newest), @"errors": @(q.errors),
             @"partial": @((BOOL)(q.errors || q.stopped || q.excluded)), @"excluded_entries": @(q.excluded)};
}
