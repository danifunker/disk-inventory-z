// Read-only audit of a trusted local Git checkout. SPDX-License-Identifier: GPL-3.0-or-later
#import "DIXDiskUsage.h"
#include <poll.h>
#include <signal.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

typedef struct {
    NSProgress *progress;
    uint64_t deadline;
} Audit;

static BOOL Stopped(Audit *audit)
{
    return audit->progress.cancelled || clock_gettime_nsec_np(CLOCK_MONOTONIC) >= audit->deadline;
}

// No shell, inherited Git settings, pager, hooks, index refresh, lazy fetch or
// network transports. Discard diagnostics and fail closed even on warnings.
// Drain while running so large indices cannot deadlock on the pipe buffer.
static NSData *Git(Audit *audit, NSString *root, NSArray *args, int *status)
{
    if (Stopped(audit)) return nil;
    NSTask *task = [[[NSTask alloc] init] autorelease];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/git"];
    task.arguments = [@[@"--no-pager", @"--no-optional-locks", @"--no-replace-objects",
                        @"-c", @"core.fsmonitor=false", @"-c", @"core.hooksPath=/dev/null",
                        @"-c", @"core.untrackedCache=false", @"-c", @"core.ignoreStat=false",
                        @"-c", @"submodule.recurse=false", @"-C", root] arrayByAddingObjectsFromArray:args];
    task.environment = @{@"PATH": @"/usr/bin:/bin", @"LC_ALL": @"C", @"GIT_TERMINAL_PROMPT": @"0",
                         @"GIT_CONFIG_GLOBAL": @"/dev/null", @"GIT_CONFIG_NOSYSTEM": @"1",
                         @"GIT_NO_LAZY_FETCH": @"1", @"GIT_ALLOW_PROTOCOL": @""};
    NSPipe *out = [NSPipe pipe], *err = [NSPipe pipe];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = out;
    task.standardError = err;
    if (![task launchAndReturnError:NULL]) return nil;
    NSMutableData *data = [NSMutableData data];
    struct pollfd fds[] = {{out.fileHandleForReading.fileDescriptor, POLLIN, 0},
                           {err.fileHandleForReading.fileDescriptor, POLLIN, 0}};
    BOOL failed = NO;
    while (fds[0].fd >= 0 || fds[1].fd >= 0) {
        if (Stopped(audit)) { failed = YES; break; }
        int n = poll(fds, 2, 50);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) { failed = YES; break; }
        for (int i = 0; i < 2; ++i) {
            if (!fds[i].revents) continue;
            char buf[16384];
            ssize_t len = read(fds[i].fd, buf, sizeof(buf));
            if (len < 0 && errno == EINTR) continue;
            if (len < 0 || (i && len) || data.length + len > (16 << 20)) { failed = YES; break; }
            if (!len) fds[i].fd = -1;
            else [data appendBytes:buf length:len];
        }
        if (failed) break;
    }
    if (failed && task.running) kill(task.processIdentifier, SIGKILL);
    [task waitUntilExit];
    if (failed || task.terminationReason != NSTaskTerminationReasonExit) return nil;
    int code = task.terminationStatus;
    if (status) *status = code;
    return code == 0 || (status && code == 1) ? data : nil;
}

static NSString *GitLine(Audit *audit, NSString *path, NSArray *args)
{
    NSData *data = Git(audit, path, args, NULL);
    if (!data) return nil;
    NSString *line = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
    return [line hasSuffix:@"\n"] ? [line substringToIndex:line.length - 1] : nil;
}

// git status can silently omit locally modified assume-unchanged or
// skip-worktree entries. Submodules and configured filters need manual review.
static NSNumber *Clean(Audit *audit, NSString *path, NSString *admin)
{
    // Even --no-optional-locks can freshen a split index on read.
    NSArray *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:admin error:NULL];
    if (!entries) return nil;
    // Porcelain can be empty in the middle of a merge or rebase.
    NSArray *pending = @[@"index.lock", @"MERGE_HEAD", @"CHERRY_PICK_HEAD", @"REVERT_HEAD", @"REBASE_HEAD",
                         @"BISECT_START", @"rebase-merge", @"rebase-apply", @"sequencer"];
    for (NSString *entry in entries)
        if ([entry hasPrefix:@"sharedindex."] || [pending containsObject:entry]) return nil;
    int code;
    NSData *filters = Git(audit, path, @[@"config", @"--includes", @"--name-only", @"--get-regexp", @"^filter\\."], &code);
    if (!filters || code != 1 || filters.length) return nil;
    NSData *index = Git(audit, path, @[@"ls-files", @"-v", @"--stage", @"-z"], NULL);
    if (!index) return nil;
    const char *entry = index.bytes;
    size_t left = index.length;
    while (left) {
        const char *end = memchr(entry, 0, left);
        if (!end || end - entry < 9 || entry[0] != 'H' || !memcmp(entry + 2, "160000", 6)) return nil;
        left -= end + 1 - entry;
        entry = end + 1;
    }
    NSData *changes = Git(audit, path, @[@"status", @"--porcelain=v1", @"-z", @"--untracked-files=normal",
                                         @"--ignored=matching", @"--ignore-submodules=none"], NULL);
    return changes ? @((BOOL)(changes.length == 0)) : nil;
}

static NSString *Commit(Audit *audit, NSString *path, NSString *ref)
{
    NSString *oid = GitLine(audit, path, @[@"rev-parse", @"--verify", @"--end-of-options",
                                           [ref stringByAppendingString:@"^{commit}"]]);
    if (oid.length != 40 && oid.length != 64) return nil;
    NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
    return [oid rangeOfCharacterFromSet:hex.invertedSet].location == NSNotFound ? oid : nil;
}

static BOOL SameCheckout(Audit *audit, NSString *path, NSString *common, NSString *head)
{
    struct stat st;
    if (!head || lstat([path stringByAppendingPathComponent:@".git"].fileSystemRepresentation, &st) ||
        !S_ISREG(st.st_mode)) return NO;
    NSString *identity = GitLine(audit, path, @[@"rev-parse", @"--path-format=absolute", @"--show-toplevel",
                                               @"--git-common-dir", @"HEAD"]);
    return [identity isEqual:[NSString stringWithFormat:@"%@\n%@\n%@", path, common, head]];
}

static void CheckStatus(Audit *audit, NSMutableDictionary *row, NSString *common,
                        NSString *base, unsigned days)
{
    NSString *path = row[@"path"], *head = row[@"head"];
    if ([row[@"partial"] boolValue] || Stopped(audit)) {
        row[@"partial"] = @YES;
        return;
    }
    NSString *admin = GitLine(audit, path, @[@"rev-parse", @"--absolute-git-dir"]);
    NSString *parent = [common stringByAppendingPathComponent:@"worktrees"];
    struct stat index;
    if (![admin.stringByDeletingLastPathComponent isEqual:parent] ||
        lstat([admin stringByAppendingPathComponent:@"index"].fileSystemRepresentation, &index) ||
        !S_ISREG(index.st_mode)) {
        row[@"partial"] = @YES;
        return;
    }
    time_t latest = MAX(index.st_mtime, [row[@"newest_mtime"] longLongValue]);
    row[@"newest_mtime"] = @(latest);
    row[@"inactive"] = @((BOOL)(latest <= time(NULL) - (time_t)days * 86400));
    NSNumber *clean = Clean(audit, path, admin);
    int status;
    NSData *merged = base ? Git(audit, path, @[@"merge-base", @"--is-ancestor", head, base], &status) : nil;
    if (!SameCheckout(audit, path, common, head)) {
        row[@"partial"] = @YES;
        return;
    }
    if (clean) row[@"clean"] = clean;
    if (merged) row[@"merged"] = @((BOOL)(status == 0));
    row[@"partial"] = @((BOOL)(!clean || !merged));
    row[@"review_candidate"] = @((BOOL)(clean.boolValue && merged && !status && [row[@"inactive"] boolValue] &&
                                 ![row[@"locked"] boolValue] && ![row[@"prunable"] boolValue] &&
                                 ![row[@"current"] boolValue]));
}

NSDictionary *DIXWorktrees(NSString *path, NSString *base, unsigned days, unsigned offset, unsigned limit,
                           unsigned seconds, NSProgress *progress, NSString **error)
{
    path = DIXDirectoryPath(path, error);
    if (!path) return nil;
    uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    Audit audit = {progress, start + (uint64_t)seconds * NSEC_PER_SEC};
    struct stat marker;
    if (lstat([path stringByAppendingPathComponent:@".git"].fileSystemRepresentation, &marker) ||
        !(S_ISDIR(marker.st_mode) || S_ISREG(marker.st_mode))) {
        *error = @"Pass the root of a trusted Git checkout with a .git directory or file.";
        return nil;
    }
    NSString *current = GitLine(&audit, path, @[@"rev-parse", @"--show-toplevel"]);
    NSString *common = GitLine(&audit, path, @[@"rev-parse", @"--path-format=absolute", @"--git-common-dir"]);
    NSData *data = Git(&audit, path, @[@"worktree", @"list", @"--porcelain", @"-z"], NULL);
    NSString *list = data ? [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease] : nil;
    // Construct the two-NUL record delimiter with an explicit length. Some
    // compiler configurations coalesce embedded-NUL string literals.
    NSString *delimiter = [NSString stringWithCharacters:(unichar[]){0, 0} length:2];
    if (!current || !common || ![list hasSuffix:delimiter]) {
        *error = @"Cannot list worktrees. Check local Git, checkout access and timeout.";
        return nil;
    }
    NSString *baseID = Commit(&audit, path, base);
    NSString *main = nil;
    NSMutableArray *rows = [NSMutableArray array];
    NSUInteger linked = 0, measured = 0;
    BOOL partial = !baseID;
    for (NSString *record in [list componentsSeparatedByString:delimiter]) {
        if (!record.length) continue;
        NSArray *fields = [record componentsSeparatedByString:@"\0"];
        if (![fields.firstObject hasPrefix:@"worktree "]) { partial = YES; continue; }
        NSString *root = [fields.firstObject substringFromIndex:9];
        if (!main) { main = root; continue; }
        if (++linked > 8192) {
            *error = @"More than 8192 linked checkouts in this repository.";
            return nil;
        }
        if (Stopped(&audit)) continue;
        @autoreleasepool {
            NSString *head = nil, *branch = nil;
            BOOL locked = NO, prunable = NO;
            for (NSString *field in fields) {
                if ([field hasPrefix:@"HEAD "]) head = [field substringFromIndex:5];
                if ([field hasPrefix:@"branch "]) branch = [field substringFromIndex:7];
                if ([field hasPrefix:@"locked"]) locked = YES;
                if ([field hasPrefix:@"prunable"]) prunable = YES;
            }
            NSMutableDictionary *row = [NSMutableDictionary dictionaryWithDictionary:@{
                @"path": root, @"branch": branch ?: NSNull.null, @"locked": @(locked), @"prunable": @(prunable),
                @"current": @([root isEqual:current]), @"review_candidate": @NO, @"partial": @YES,
                @"clean": NSNull.null, @"merged": NSNull.null, @"inactive": NSNull.null
            }];
            if (head) row[@"head"] = head;
            if (!prunable && SameCheckout(&audit, root, common, head)) {
                NSDictionary *size = DIXMeasureWorktree(root, audit.deadline, progress);
                if (size) { [row addEntriesFromDictionary:size]; ++measured; }
            }
            partial |= [row[@"partial"] boolValue];
            [rows addObject:row];
        }
    }
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        uint64_t x = [a[@"private_bytes"] unsignedLongLongValue], y = [b[@"private_bytes"] unsignedLongLongValue];
        if (x != y) return x > y ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"path"] compare:b[@"path"] options:NSLiteralSearch];
    }];
    NSUInteger first = MIN(offset, rows.count);
    NSUInteger end = MIN(first + limit, rows.count);
    NSArray *page = [rows subarrayWithRange:NSMakeRange(first, end - first)];
    // Pay the cost of checking the index and working tree only for displayed rows.
    for (NSMutableDictionary *row in page) @autoreleasepool {
        CheckStatus(&audit, row, common, baseID, days);
        partial |= [row[@"partial"] boolValue];
    }
    BOOL timedOut = Stopped(&audit);
    return @{@"path": path, @"main_path": main ?: NSNull.null, @"base": base, @"base_commit": baseID ?: NSNull.null,
             @"linked_count": @(linked), @"measured_count": @(measured), @"worktrees": page, @"inactive_days": @(days),
             @"offset": @(offset), @"next_offset": !timedOut && end < rows.count ? @(end) : NSNull.null,
             @"partial": @((BOOL)(partial || timedOut)), @"timed_out": @(timedOut),
             @"elapsed_ms": @((clock_gettime_nsec_np(CLOCK_MONOTONIC) - start) / NSEC_PER_MSEC),
             @"note": @"Linked checkouts ranked by measured private bytes excluding hard links. Sizes may overlap. "
                       "The base is local and can be stale. Inactivity uses mtimes, not open handles. Null means unknown. "
                       "Review candidates require fresh Git, activity and ownership checks before removal."};
}
