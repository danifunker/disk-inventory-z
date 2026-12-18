// Exercise the GUI's actual bulk scanner and FSItem materialization without a window.
// SPDX-License-Identifier: GPL-3.0-or-later
#import <Cocoa/Cocoa.h>
#include <assert.h>
#import <mach/mach.h>
#import <objc/runtime.h>
#import <sys/resource.h>
#import "FSItem.h"
#import "DIXBulkScanner.h"

BOOL g_EnableLogging = NO;

@interface TestOptions : NSObject
@end
@implementation TestOptions
- (BOOL) fsItemShouldLookIntoPackages:(FSItem *)item { return YES; }
- (BOOL) fsItemShouldUsePhysicalFileSize:(FSItem *)item { return YES; }
@end

static void CheckTree(FSItem *item)
{
    assert([item sizeValue] == [[item size] unsignedLongLongValue]);
    assert([[item name] length] && [[item path] length]);
    assert([[item name] isEqual:item.fileURL.lastPathComponent] || item.isRoot);
    unsigned long long bytes = 0, last = UINT64_MAX;
    for (unsigned i = 0; i < [item childCount]; ++i) @autoreleasepool {
        FSItem *child = [item childAtIndex:i];
        assert(child.parent == item && child.sizeValue <= last);
        assert(child.delegate == item.delegate);
        last = child.sizeValue;
        bytes += last;
        CheckTree(child);
    }
    if ([item isFolder] && ![item isAlias]) assert(bytes == item.sizeValue);
}

static void CheckChanges(FSItem *root)
{
    UInt64 original = root.sizeValue;
    CheckTree(root);
    [root recalculateSize:NO updateParent:NO];
    CheckTree(root);
    [root recalculateSize:YES updateParent:NO];
    assert(root.sizeValue == original);
    // Change the model URL only. No filesystem operation takes place.
    if (root.childCount) {
        FSItem *child = [root childAtIndex:0];
        NSURL *url = [[child.fileURL retain] autorelease];
        child.fileURL = [url.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"renamed"];
        assert([child.name isEqual:@"renamed"]);
        child.fileURL = url;
    }
    // Exercise insertion into a scanned folder with no child array.
    for (unsigned i = 0; i < root.childCount; ++i) {
        FSItem *folder = [root childAtIndex:i];
        if (!folder.isFolder || folder.childCount || folder.isPackage) continue;
        FSItem *child = [[FSItem alloc] initWithPath:@"/virtual-test-item"];
        [child setSizeValue:1234];
        [folder insertChild:child updateParent:YES];
        assert(folder.childCount == 1 && root.sizeValue == original + 1234);
        [folder removeChild:child updateParent:YES];
        assert(!folder.childCount && root.sizeValue == original);
        [child release];
        break;
    }
    CheckTree(root);
}

int main(int argc, const char **argv)
{
    BOOL check = argc == 3 && !strcmp(argv[2], "--check");
    BOOL workers = argc == 4 && !strcmp(argv[2], "-DIXScanThreads");
    if (argc != 2 && !check && !workers) return 2;
    @autoreleasepool {
        // NSUserDefaults reads the same per-process override as the app.
        if (workers) {
            NSInteger n = [[NSUserDefaults standardUserDefaults] integerForKey:@"DIXScanThreads"];
            if (n < 1 || n > 64 || n != atoi(argv[3])) return 2;
        }
        FSItem *root = [[FSItem alloc] initWithPath:[NSString stringWithUTF8String:argv[1]]];
        if (![root isFolder]) return 1;
        TestOptions *options = [TestOptions new];
        [root setDelegate:options];
        CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        @autoreleasepool { [root loadChildren]; }
        struct rusage usage;
        getrusage(RUSAGE_SELF, &usage);
        mach_task_basic_info_data_t info;
        mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
        if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
            return 1;
        printf("node=%zu item=%zu files=%u dirs=%u allocated=%llu peak=%ld rss=%llu seconds=%.3f\n",
               sizeof(DIXScanNode), class_getInstanceSize([FSItem class]), g_fileCount, g_folderCount,
               [root sizeValue], usage.ru_maxrss, info.resident_size, CFAbsoluteTimeGetCurrent() - start);
        if (check) {
            CheckChanges(root);
            // A cancelled scan must release all its unconsumed pages.
            DIXScanOptions opts = {.rootPath = argv[1], .threads = 2, .lookIntoPackages = true};
            DIXScan *scan = DIXScanStart(&opts);
            if (!DIXScanWait(scan, 5)) DIXScanCancel(scan);
            DIXScanFree(scan);
        }
        [root release];
        [options release];
    }
}
