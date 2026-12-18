// APFS refuses names that are not valid UTF-8, so feed one in directly.
// SPDX-License-Identifier: GPL-3.0-or-later
#import "DIXDiskUsage.h"
#include <assert.h>

int main(void)
{
    @autoreleasepool {
        assert([DIXPathString("/plain") isEqual:@"/plain"]);
        NSString *odd = DIXPathString("/bad\xff\xfename");
        assert(odd.length && [odd hasSuffix:@"name"]);
        assert(@{@"path": odd}.count == 1);
    }
    return 0;
}
