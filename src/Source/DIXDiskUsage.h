// Read-only disk usage queries. SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>

enum { DIXMaxResults = 50, DIXDefaultResults = 10, DIXDefaultSeconds = 45, DIXMaxSeconds = 300,
       DIXDuplicateSeconds = 7200, DIXMinimumBytes = 1024 * 1024 };

NSDictionary *DIXDiskOverview(void);
// A zero minimum requests usage rankings. A positive minimum opts into hashing.
NSDictionary *DIXDiskQuery(NSString *path, unsigned limit, BOOL logical, unsigned seconds,
                           uint64_t minimum, uint64_t maximum, NSString *suffix,
                           NSProgress *progress, NSString **error);
