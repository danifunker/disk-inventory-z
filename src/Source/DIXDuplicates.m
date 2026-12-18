// Read-only duplicate detection. SPDX-License-Identifier: GPL-3.0-or-later
#import "DIXDuplicates.h"
#import "DIXDiskUsage.h"
#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

// Keep only in-range paths and metadata. No file contents or hashes survive a call.
enum { MaxFiles = 1 << 20, PathBudget = 128 << 20, BufferSize = 256 << 10, Examples = 5 };
typedef struct {
    char *path;
    uint64_t size, inode, privateBytes;
    unsigned char sha[CC_SHA256_DIGEST_LENGTH];
    int error;
    bool matchedSize, verified, measured, skipped;
} Candidate;

struct DIXDuplicates {
    uint64_t min, max, hardlinks, dropped;
    size_t count, capacity, pathBytes;
    Candidate *files;
};

DIXDuplicates *DIXDuplicatesCreate(uint64_t minimum, uint64_t maximum)
{
    DIXDuplicates *scan = calloc(1, sizeof(*scan));
    if (scan) { scan->min = minimum; scan->max = maximum; }
    return scan;
}

void DIXDuplicatesAdd(DIXDuplicates *scan, const char *path, uint64_t inode, uint64_t size, bool hardlink)
{
    if (size < scan->min || size > scan->max) return;
    if (hardlink) { ++scan->hardlinks; return; }
    size_t bytes = strlen(path) + 1;
    if (scan->count == MaxFiles || scan->pathBytes + bytes > PathBudget) {
        ++scan->dropped;
        return;
    }
    if (scan->count == scan->capacity) {
        size_t next = scan->capacity ? scan->capacity * 2 : 256;
        Candidate *files = realloc(scan->files, next * sizeof(Candidate));
        if (!files) { ++scan->dropped; return; }
        scan->files = files;
        scan->capacity = next;
    }
    char *copy = strdup(path);
    if (!copy) { ++scan->dropped; return; }
    scan->pathBytes += bytes;
    scan->files[scan->count++] = (Candidate){.path = copy, .inode = inode, .size = size};
}

void DIXDuplicatesFree(DIXDuplicates *scan)
{
    if (!scan) return;
    for (size_t i = 0; i < scan->count; i++) free(scan->files[i].path);
    free(scan->files);
    free(scan);
}

// ATTR_CMNEXT_PRIVATESIZE excludes shared extents, including partially shared
// clones. Neither clone identity nor st_blocks proves a file can release space.
static bool PrivateSize(int fd, uint64_t *bytes)
{
    struct attrlist attrs = {.bitmapcount = ATTR_BIT_MAP_COUNT,
        .commonattr = ATTR_CMN_RETURNED_ATTRS, .forkattr = ATTR_CMNEXT_PRIVATESIZE};
    struct { uint32_t length; attribute_set_t got; uint64_t bytes; } result = {0};
    if (fgetattrlist(fd, &attrs, &result, sizeof(result), FSOPT_ATTR_CMN_EXTENDED) ||
        !(result.got.forkattr & ATTR_CMNEXT_PRIVATESIZE)) return false;
    *bytes = result.bytes;
    return true;
}

static bool Expired(NSProgress *progress, uint64_t deadline)
{
    return progress.cancelled || clock_gettime_nsec_np(CLOCK_MONOTONIC) >= deadline;
}

static void Verify(Candidate *c, int fd, dev_t device, void *buffer, NSProgress *progress, uint64_t deadline)
{
    struct stat before, after;
    if (fstat(fd, &before)) { c->error = errno; return; }
    if (!S_ISREG(before.st_mode) || before.st_dev != device || before.st_ino != c->inode ||
        before.st_nlink != 1 || before.st_size != c->size) {
        c->error = ESTALE;
        return;
    }
    // Avoid reading holes in sparse VM images, cloud placeholders or resource forks.
    if ((before.st_flags & SF_DATALESS) ||
        (!(before.st_flags & UF_COMPRESSED) && (uint64_t)before.st_blocks * 512 < c->size)) {
        c->skipped = true;
        return;
    }
    ssize_t resource = fgetxattr(fd, XATTR_RESOURCEFORK_NAME, NULL, 0, 0, 0);
    if (resource < 0 && errno != ENOATTR && errno != ENOTSUP) { c->error = errno; return; }
    if (resource > 0) {
        c->skipped = true;
        return;
    }
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    uint64_t remaining = c->size;
    while (remaining) {
        if (Expired(progress, deadline)) return;
        ssize_t count = read(fd, buffer, MIN(remaining, BufferSize));
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { c->error = count ? errno : ESTALE; return; }
        CC_SHA256_Update(&hash, buffer, (CC_LONG)count);
        remaining -= count;
    }
    c->measured = PrivateSize(fd, &c->privateBytes);
    if (fstat(fd, &after)) { c->error = errno; return; }
    if (before.st_size != after.st_size || before.st_ctimespec.tv_sec != after.st_ctimespec.tv_sec ||
        before.st_ctimespec.tv_nsec != after.st_ctimespec.tv_nsec ||
        before.st_mtimespec.tv_sec != after.st_mtimespec.tv_sec ||
        before.st_mtimespec.tv_nsec != after.st_mtimespec.tv_nsec) {
        c->error = ESTALE;
        return;
    }
    CC_SHA256_Final(c->sha, &hash);
    c->verified = true;
}

static int BySize(const void *a, const void *b)
{
    uint64_t left = ((const Candidate *)a)->size, right = ((const Candidate *)b)->size;
    return left == right ? 0 : (left > right ? -1 : 1);
}

static int ByContent(const void *a, const void *b)
{
    const Candidate *left = a, *right = b;
    int order = BySize(a, b);
    if (order) return order;
    order = memcmp(left->sha, right->sha, sizeof(left->sha));
    if (order) return order;
    // Keep an already shared copy if possible. Unknown values never add savings.
    if (left->privateBytes != right->privateBytes)
        return left->privateBytes < right->privateBytes ? -1 : 1;
    return strcmp(left->path, right->path);
}

typedef struct { Candidate *first; size_t copies; uint64_t savings; } Group;

static NSString *FilePath(Candidate *c)
{
    return [NSFileManager.defaultManager stringWithFileSystemRepresentation:c->path length:strlen(c->path)];
}

NSDictionary *DIXDuplicatesFinish(DIXDuplicates *scan, int root, size_t prefix, unsigned limit,
                                   NSProgress *progress, uint64_t deadline, NSMutableArray *examples,
                                   uint64_t *errors, bool *stopped)
{
    Candidate *files = scan->files;
    size_t count = scan->count;
    if (!*stopped && count > 1) qsort(files, count, sizeof(*files), BySize);
    size_t candidates = 0;
    for (size_t i = 0; !*stopped && i < count; ++i) {
        files[i].matchedSize = (i && files[i-1].size == files[i].size) ||
                               (i+1 < count && files[i+1].size == files[i].size);
        if (files[i].matchedSize) ++candidates;
    }
    struct stat st = {0};
    struct statfs volume;
    bool walkTimedOut = *stopped;
    bool readOnly = false;
    if (fstat(root, &st) || fstatfs(root, &volume)) { ++*errors; candidates = 0; }
    else readOnly = (volume.f_flags & MNT_RDONLY) != 0;
    // Workers have their own digest and buffer, and write disjoint records.
    __block atomic_size_t next = 0;
    dispatch_apply(MIN(candidates, 4), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^(size_t worker) {
        void *buffer = malloc(BufferSize);
        size_t i;
        while (!Expired(progress, deadline) && (i = atomic_fetch_add(&next, 1)) < count) {
            Candidate *c = &files[i];
            if (!c->matchedSize) continue;
            if (!buffer) { c->error = ENOMEM; continue; }
            int fd = openat(root, c->path + prefix, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK);
            if (fd < 0) { c->error = errno; continue; }
            Verify(c, fd, st.st_dev, buffer, progress, deadline);
            close(fd);
        }
        free(buffer);
    });
    if (Expired(progress, deadline)) *stopped = true;
    size_t verified = 0, skipped = 0;
    uint64_t hashedBytes = 0;
    for (size_t i = 0; i < count; ++i) {
        Candidate *c = &files[i];
        if (c->error && ++*errors <= 3)
            [examples addObject:@{@"path": FilePath(c), @"error": @(strerror(c->error))}];
        if (c->skipped) ++skipped;
        if (!c->verified) { free(c->path); continue; }
        hashedBytes += c->size;
        files[verified++] = *c;
    }
    scan->count = verified;
    if (verified > 1) qsort(files, verified, sizeof(*files), ByContent);
    Group top[DIXMaxResults] = {0};
    size_t shown = 0, groups = 0, shared = 0, unknown = 0;
    uint64_t duplicates = 0, savings = 0;
    for (size_t i = 0, j; i < verified; i = j) {
        Candidate *first = &files[i];
        for (j = i + 1; j < verified && first->size == files[j].size &&
             !memcmp(first->sha, files[j].sha, sizeof(first->sha)); ++j) {}
        if (j == i + 1) continue;
        ++groups;
        duplicates += (j - i - 1) * first->size;
        uint64_t potential = 0;
        for (size_t k = i; k < j; ++k) {
            if (!files[k].measured) ++unknown;
            else if (!files[k].privateBytes) ++shared;
            else if (!readOnly && k != i) potential += files[k].privateBytes;
        }
        savings += potential;
        size_t at = shown;
        while (at && top[at-1].savings < potential) --at;
        if (at == limit) continue;
        if (shown < limit) ++shown;
        memmove(&top[at+1], &top[at], (shown-at-1) * sizeof(Group));
        top[at] = (Group){first, j-i, potential};
    }
    NSMutableArray *items = [NSMutableArray array];
    for (size_t i = 0; i < shown; ++i) {
        Group g = top[i];
        // Show the reference, then the biggest potential wins. Listing the
        // first five paths can hide the only private copy among many clones.
        NSMutableArray *samples = [NSMutableArray array];
        for (size_t j = 0; j < MIN(Examples, g.copies); ++j) {
            Candidate *c = &g.first[j ? g.copies - j : 0];
            [samples addObject:@{@"path": FilePath(c),
                                 @"private_bytes": c->measured ? @(c->privateBytes) : NSNull.null}];
        }
        [items addObject:@{@"examples": samples, @"copies": @(g.copies), @"file_bytes": @(g.first->size),
                           @"potential_savings_bytes": @(g.savings)}];
    }
    return @{@"groups": items, @"duplicate_groups": @(groups), @"duplicate_bytes": @(duplicates),
             @"potential_savings_bytes": @(savings), @"already_shared_files": @(shared),
             @"unknown_private_files": @(unknown), @"candidate_limit_skipped": @(scan->dropped),
             @"skipped_hardlink_files": @(scan->hardlinks), @"skipped_special_files": @(skipped),
             @"size_candidates": @(candidates), @"hashed_files": @(verified), @"hashed_bytes": @(hashedBytes),
             @"min_bytes": @(scan->min), @"max_bytes": scan->max == INT64_MAX ? NSNull.null : @(scan->max),
             @"read_only_volume": @(readOnly), @"walk_timed_out": @(walkTimedOut),
             @"note": @"Full SHA-256 matches. Savings count known private bytes beyond one copy per group. "
                        "Up to five example paths per group, reference first. Totals include unlisted groups. "
                        "Estimates only. Recheck before any changes."};
}
