// Read-only disk usage queries. SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>

enum { DIXMaxResults = 50, DIXDefaultResults = 10, DIXDefaultSeconds = 45, DIXMaxSeconds = 300 };

NSDictionary *DIXDiskOverview(void);
NSDictionary *DIXDiskUsage(NSString *path, unsigned limit, BOOL logical, unsigned seconds,
                           NSProgress *progress, NSString **error);
