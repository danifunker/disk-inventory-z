//
//  FSItemIndex.h
//  Disk Inventory Z
//
//  Created by Tjark Derlien on 01.04.05.
//
//  Copyright (C) 2005 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.

//

#import <Cocoa/Cocoa.h>
#import "FileSystemDoc.h"

typedef enum
{
	FSItemIndexName = 1,
	FSItemIndexKind = 2,
	FSItemIndexPath = 4,
	FSItemIndexAll = 0xffff
} FSItemIndexType;

typedef struct FSItemIndexFolder FSItemIndexFolder;

// Finds FSItems by name, kind and path.
//
// This is a snapshot of the names the scan already read, so building it costs no
// file system access and it keeps no URLs. Create it on the main thread, where the
// tree may change. After that it doesn't touch the tree, so it can be searched on
// another thread (one at a time).
@interface FSItemIndex : NSObject
{
	NSUInteger _itemCount;
	FSItem **_items;			// retained
	NSString **_names;			// retained
	NSString **_displayNames;	// retained; nil where it can't differ from the name
	uint32_t *_itemFolders;
	uint32_t *_itemKinds;
	NSMutableArray<NSString*> *_kindNames;

	NSUInteger _folderCount, _folderCapacity;
	FSItemIndexFolder *_folders;	// parents come before their children
	CFMutableDictionaryRef _folderIndexes;	// only while building
	NSMutableIndexSet *_localizableItems;	// not looked up yet
	NSString *_rootPath, *_rootName;
	NSUInteger _foldersPrepared, _itemsPrepared;
}

- (id) initWithKindStatistics: (NSArray<FileKindStatistic*>*) kindStatistics;

// Returns nil if "isCancelled" returned YES (it may be asked on any thread).
- (NSArray<FSItem*>*) searchItems: (NSString*) searchString
						  inIndex: (FSItemIndexType) indexesToSearch
					  isCancelled: (BOOL (^)(void)) isCancelled;

@end
