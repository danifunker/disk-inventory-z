// Read-only disk usage queries. SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>

enum { DIXMaxResults = 50, DIXDefaultResults = 10, DIXDefaultSeconds = 45, DIXMaxSeconds = 300,
       DIXDuplicateSeconds = 7200, DIXMinimumBytes = 1024 * 1024 };

NSDictionary *DIXDiskOverview(void);
// A zero minimum requests usage rankings. A positive minimum opts into hashing.
NSDictionary *DIXDiskQuery(NSString *path, unsigned limit, BOOL logical, unsigned seconds,
                           uint64_t minimum, uint64_t maximum, NSString *suffix,
                           NSProgress *progress, NSString **error);

// Never nil. Names that are not valid UTF-8 (network shares) fall back to Mac Roman,
// as in the app's own model.
NSString *DIXPathString(const char *path);

NSString *DIXDirectoryPath(NSString *path, NSString **error);
NSDictionary *DIXGrowth(NSString *path, NSString *baseline, unsigned limit, unsigned seconds,
                        NSProgress *progress, NSString **error);
NSDictionary *DIXMeasureWorktree(NSString *path, uint64_t deadline, NSProgress *progress);
NSDictionary *DIXWorktrees(NSString *path, NSString *base, unsigned days, unsigned offset, unsigned limit,
                           unsigned seconds, NSProgress *progress, NSString **error);
