//
//  FSItem.h
//  Disk Inventory Z
//
//  Created by Tjark Derlien on Mon Sep 29 2003.
//
//  Copyright (C) 2003 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

//

extern _Atomic unsigned g_fileCount;
extern _Atomic unsigned g_folderCount;

@interface NSString (ComparisonAdditions)
- (NSComparisonResult) compareAsFilesystemName: (NSString*) other;
@end

typedef enum
{
	FileFolderItem, //regular file or folder
	OtherSpaceItem, //represents "other" space (that means the space occupied by the rest of the files on the volume)
	FreeSpaceItem	//free space on volume
} FSItemType;

@interface FSItem : NSObject <NSPasteboardItemDataProvider> {
	NSURL *_fileURL;
    FSItem *_parent;	//only valid for non-root items
	NSMutableDictionary *_icons; //holds icons in various sizes (see iconWithSize:)
	UInt64 _sizeValue;
    NSString *_kindName;
    //unsigned _hash;
    NSMutableArray<FSItem*> *_childs;
	id _delegate;
	uint8_t _type; // FSItemType, packed with the flags
	BOOL _hardlinkDuplicate; //YES: this item is a second-or-later hardlink to an inode already counted in this scan, so its size should be charged as 0 to avoid double-counting

	// Filled in by the bulk scanner. Such an item knows all of this without any
	// file system access and has no _fileURL until something asks for it.
	BOOL _hasScanInfo;
	BOOL _scanIsFolder, _scanIsPackage, _scanIsAlias;
	BOOL _scanIsOpaquePackage;	// a package the scanner summed up without creating children
	NSString *_scanName;
	UInt64 _scanLogicalSize, _scanPhysicalSize;
}

- (id) initWithPath: (NSString *) path;
- (id) initWithURL: (NSURL *) url;

// Reset the cross-scan hardlink-dedup set. Callers driving a multi-orphan
// scan (FileSystemDoc Stage 8.5 Wave 2) must call this once at the start
// of the scan so the dedup state is shared across all top-level walks.
+ (void) resetHardlinkDedup;

// Used by the Wave 2 orchestrator to stamp the size onto an opaque
// package orphan whose contents we walked just to sum allocated bytes.
- (void) setSizeValue: (unsigned long long) size;

- (id) initAsOtherSpaceItemForParent: (FSItem*) parent;
- (id) initAsFreeSpaceItemForParent: (FSItem*) parent;

- (id) delegate;
- (void) setDelegate: (id) delegate;

- (FSItemType) type;
- (BOOL) isSpecialItem;

- (NSURL *) fileURL;
- (void) setFileURL: (NSURL*) url;

- (void) loadChildren;

// Sums the size of this package's contents without creating items for them.
- (void) loadPackageSize;

// Sizes a top-level file, charging a hardlinked inode only once per scan.
- (void) loadFileSize: (BOOL) usePhysicalSize;

// Sums and sorts the direct children only. Enough after a bulk scan, where every
// top-level subtree arrives with its sizes already calculated and sorted.
- (void) recalculateSizeFromDirectChildren;
// Re-sorts the whole subtree by the sizes the items already have.
- (void) sortChildrenBySizeRecursive;

- (NSString *) description;

- (BOOL) isFolder; //returns NO for an alias pointing to a directory (in contrast to NTFileDesc.isDirectory)
- (BOOL) isPackage;
- (BOOL) isAlias;

- (BOOL) exists;

- (BOOL) isRoot;
- (FSItem*) parent;
- (FSItem*) root;

- (NSImage*) iconWithSize: (unsigned) iconSize;

- (NSEnumerator *) childEnumerator;
- (FSItem*) childAtIndex: (unsigned) index;
- (unsigned) childCount;

- (void) removeChild: (FSItem*) child updateParent: (BOOL) updateParent; //child will be released!
- (void) removeChildren: (NSArray<FSItem*>*) children updateParent: (BOOL) updateParent; //one pass, however many children
- (void) insertChild: (FSItem*) newChild updateParent: (BOOL) updateParent;
- (void) replaceChild: (FSItem*) oldChild withItem: (FSItem*) newChild updateParent: (BOOL) updateParent;

- (void) recalculateSize: (BOOL) usePhysicalSize updateParent: (BOOL) updateParent;
	//just recalculates size (no file system access)

// Walk this subtree and drop the NSURL resource-value cache from each item.
// Called once after a scan completes; all data we ever need has been stamped
// onto the FSItem (size, kind name) by that point.
- (void) purgeResourceCachesRecursive;

- (void) setKindString; //will ask delegate whether to ignore creator codes
- (void) setKindStringIncludingChildren: (BOOL) includingChildren;

- (NSNumber*) size;
- (unsigned long long) sizeValue;

- (NSString *) name;
- (NSString *) path;
- (NSString *) folderName;

- (NSString *) displayName;
- (NSString *) displayFolderName; //folder name relative to root item, not "/"
- (NSString *) displayPath; //path relative to root item, not "/"
- (NSString *) kindName;
- (NSString *) kindNameIfKnown; //no lazy lookup, so safe off the main thread while nothing changes the item

- (NSComparisonResult) compareSize: (FSItem*) other;
- (NSComparisonResult) compareDisplayName: (FSItem*) other;

- (NSArray<NSPasteboardType>*) supportedPasteboardTypes;
- (BOOL) supportsPasteboardType: (NSString*) type;
- (void) writeToPasteboard: (NSPasteboard*) pasteboard;
- (void) writeToPasteboard: (NSPasteboard*) pasteboard withTypes: (NSArray*) types;

//- (unsigned) hash;
@end

/* optional delegate methods */
@interface NSObject(FSItemDelegate)
- (BOOL) fsItemEnteringFolder: (FSItem*) item; //delegate may return NO to stop loading in "loadChilds"
- (BOOL) fsItemExittingFolder: (FSItem*) item;
//Pumped periodically by the walker inside a single directory so the delegate
//can yield the runloop and report whether the user pressed Cancel. No
//stack-state implications -- the walker has not entered or exited anything.
- (BOOL) fsItemShouldContinueLoading;
- (BOOL) fsItemShouldIgnoreCreatorCode: (FSItem*) item; //default is NO (if not implemented by delegate)
- (BOOL) fsItemShouldLookIntoPackages: (FSItem*) item; //set kind string in "loadChilds?";
													   //default is NO (if not implemented by delegate)
- (BOOL) fsItemShouldUsePhysicalFileSize: (FSItem*) item;
//The bulk scanner reports where it is at from the thread that called "loadChildren".
- (void) fsItemScanningPath: (NSString*) path;
//Lets all top-level walks of one scan share their hardlink bookkeeping (DIXInodeSet*).
- (void*) fsItemHardlinkSet;
@end

//Exception raised by FSItem
//delegate canceled the loading (see above)
extern NSString* FSItemLoadingCanceledException;
//error while enumerating files/folders (e.g. volume has been ejected (unmounted)) 
extern NSString* FSItemLoadingFailedException;
