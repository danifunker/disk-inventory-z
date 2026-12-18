//
//  FSItem.m
//  Disk Inventory Z
//
//  Created by Tjark Derlien on Mon Sep 29 2003.
//
//  Copyright (C) 2003 Tjark Derlien.
//  Modifications © 2026 Dani Sarfati.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

//

#import "FSItem.h"
#import "NSURL-Extensions.h"
#import "NTFilePasteboardSource.h"
#import "DIXBulkScanner.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

//for debugging and logging purposes
// _Atomic: the walker thread does ++ during the scan; the main thread
// reads via the FSItem.h extern in MainWindowController -updateStatusBar.
// Stale reads are fine — the bar refreshes periodically — so we just need
// torn-write protection, which _Atomic provides for free under clang.
_Atomic unsigned g_fileCount;
_Atomic unsigned g_folderCount;

// Per-scan set of NSURLFileResourceIdentifierKey values for files we've
// already charged the full size of. When a subsequent hardlink to the same
// inode appears, its FSItem gets _hardlinkDuplicate=YES and counts as zero
// bytes. Matches `du -sh` semantics: total disk used = sum of unique inodes,
// not sum of all directory entries. Cleared at the start of every root scan.
// Stage 8.5 made scanning concurrent across multiple open documents (each
// FileSystemDoc has its own serial _scanQueue, but they run in parallel),
// so all access goes through g_seenHardlinkInodesLock.
#include <os/lock.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
static NSMutableSet *g_seenHardlinkInodes = nil;
static os_unfair_lock g_seenHardlinkInodesLock = OS_UNFAIR_LOCK_INIT;
static unsigned g_packageCheckCount = 0;

//global cache for kind names; scans of several documents run at the same time
NSMutableDictionary *g_kindNameDictionary = nil;
static os_unfair_lock g_kindNameLock = OS_UNFAIR_LOCK_INIT;

static NSString *CachedKindNameForUTI( NSString *uti )
{
	if ( uti == nil )
		return nil;
	os_unfair_lock_lock( &g_kindNameLock );
	NSString *kindName = [[g_kindNameDictionary objectForKey: uti] retain];
	os_unfair_lock_unlock( &g_kindNameLock );
	return [kindName autorelease];
}

static void CacheKindNameForUTI( NSString *uti, NSString *kindName )
{
	if ( uti == nil || kindName == nil )
		return;
	os_unfair_lock_lock( &g_kindNameLock );
	[g_kindNameDictionary setObject: kindName forKey: uti];
	os_unfair_lock_unlock( &g_kindNameLock );
}

//exceptions
NSString* FSItemLoadingCanceledException = @"FSItemLoadingCanceledException";
NSString* FSItemLoadingFailedException = @"FSItemLoadingFailedException";


@implementation NSString (ComparisonAdditions)
- (NSComparisonResult) compareAsFilesystemName: (NSString*) other
{
	return [self compare: other options: (NSNumericSearch | NSCaseInsensitiveSearch)];
}
@end

//================ interface FSItem(Private) ======================================================

// Only roots need delegates. Most scanned items never need a URL or icons.
typedef struct FSItemDetails {
	NSURL *url;
	NSMutableDictionary *icons;
	id delegate; // not retained
} FSItemDetails;

// Previously adopted items retain their names until adoption finishes.
// Bound the cache even when every filename is unique.
typedef struct { char bytes[48]; NSString *string; } ScanName;
enum { ScanNameSlots = 8192 };
typedef struct {
	NSMapTable *kinds;
	ScanName names[ScanNameSlots];
} AdoptionCache;

@interface FSItem(Private)

- (id) initWithURL: (NSURL*)url
			 parent: (FSItem*) parent
	  setKindString: (BOOL) setKindString
	usePhysicalSize: (BOOL) usePhysicalSize;

- (void) setParent: (FSItem*) parent;
- (void) onParentDealloc;

- (NSComparisonResult) compareSizeDescendingly: (FSItem*) other; //compares sizes

- (void) loadChildrenAndSetKindStrings: (BOOL) setKindStrings
					   usePhysicalSize: (BOOL) usePhysicalSize;

- (void) setSize: (NSNumber*) size;
- (void) setSizeValue: (unsigned long long) size;

- (void) childChanged: (FSItem*) child oldSize: (unsigned long long) oldSize newSize: (unsigned long long) newSize;

- (BOOL) loadUsingBulkScannerAsOpaquePackage: (BOOL) asOpaquePackage usePhysicalSize: (BOOL) usePhysicalSize;
- (id) initWithScanNode: (DIXScanNode*) node
				 parent: (FSItem*) parent
				  cache: (AdoptionCache*) cache
		usePhysicalSize: (BOOL) usePhysicalSize;
- (void) adoptChildrenOfScanNode: (DIXScanNode*) node cache: (AdoptionCache*) cache usePhysicalSize: (BOOL) usePhysicalSize;

@end

//================ implementation FSItem ======================================================

@implementation FSItem

+ (void) initialize
{
	//instantiate the dictionaries for global kind names cache
	if ( g_kindNameDictionary == nil )
		g_kindNameDictionary = [[NSMutableDictionary alloc] init];
}

+ (void) resetHardlinkDedup
{
	os_unfair_lock_lock(&g_seenHardlinkInodesLock);
	if ( g_seenHardlinkInodes == nil )
		g_seenHardlinkInodes = [[NSMutableSet alloc] init];
	else
		[g_seenHardlinkInodes removeAllObjects];
	os_unfair_lock_unlock(&g_seenHardlinkInodesLock);
}

- (FSItemDetails *) details
{
	if ( !_details )
		_details = calloc( 1, sizeof(*_details) );
	return _details;
}

- (id) initWithPath: (NSString *) path
{
    self = [super init];
    
    NSURL * url = [[[NSURL alloc] initFileURLWithPath:path] autorelease];
    
    return [self initWithURL:url];
}

- (id) initWithURL: (NSURL *) url
{
    self = [super init];
    
    _type = FileFolderItem;
    
    [self details]->url = [url retain];
    
    if ( [url isDirectory] )
        _childs = [[NSMutableArray alloc] init];
    
    _parent = nil; //we are the root item
    
    return self;
}

- (id) initAsOtherSpaceItemForParent: (FSItem*) parent
{
    self = [super init];
	
	_type = OtherSpaceItem;
	
	_parent = parent; //weak reference
	
	//NSString* hashString = [[parent path] stringByAppendingString: @"/OtherSpace"];
	//_hash = [hashString hash];
	
	[self recalculateSize: NO updateParent: NO];
	
	return self;
}

- (id) initAsFreeSpaceItemForParent: (FSItem*) parent
{
    self = [super init];
	
	_type = FreeSpaceItem;
	
	_parent = parent;
	
	//NSString* hashString = [[parent path] stringByAppendingString: @"/FreeSpace"];
	//_hash = [hashString hash];
	
	[self recalculateSize: NO updateParent: NO];
	
	return self;
}

- (id) delegate
{
	FSItemDetails *details = [self root]->_details;
	return details ? details->delegate : nil;
}

- (void) setDelegate: (id) delegate
{
	if ( delegate || _details )
		[self details]->delegate = delegate;
}

- (void) dealloc
{
	if ( _childs != nil )
	{
		[_childs makeObjectsPerformSelector: @selector(onParentDealloc)];
		[_childs release];
	}
	
	if ( _details )
	{
		[_details->url release];
		[_details->icons release];
		free( _details );
	}
	[_scanName release];
	[_kindName release];
    
    // Parent and delegate are not retained.
	
    [super dealloc];
}

- (FSItemType) type
{
	return _type;
}

- (BOOL) isSpecialItem
{
	return _type != FileFolderItem;
}

- (NSURL *) fileURL
{
	if ( [self isSpecialItem] )
		return [[self root] fileURL];

	FSItemDetails *details = [self details];
	if ( details->url == nil && _hasScanInfo )
	{
		// Only the few items a user actually touches ever get here.
		details->url = [[[_parent fileURL] URLByAppendingPathComponent: _scanName isDirectory: _scanIsFolder] retain];
	}
	return details->url;
}

- (void) setFileURL: (NSURL*) url
{
	NSAssert( ![self isSpecialItem], @"free and other space items don't habe a NTFileDesc object");
	
	FSItemDetails *details = [self details];
	[url retain];
	[details->url release];
	details->url = url;

	// moved to the trash, where the name may have changed
	if ( _hasScanInfo )
	{
		NSString *name = [[url lastPathComponent] copy];
		[_scanName release];
		_scanName = name;
	}
}

/*- (unsigned) hash
{
	if ( _hash == 0 )
		_hash = [[self path] hash];
	
    return _hash;
}
*/
- (BOOL) isEqual: (id) object
{
	//We don't check real equality here. This method is only intended to support NSSet.
    return object == self;
	//a better (but slower) version is:
	/*
	FSItem *item = object;
    return [item isKindOfClass: [FSItem class]]
			&& [self type] == [item type]
			&& [[self fileDesc] isEqualToDesc: [item fileDesc]];
	*/
}

- (NSString *) description
{
	switch ( [self type] )
	{
		case FileFolderItem:
			return [[self fileURL] description];
		case FreeSpaceItem:
			return @"FreeSpaceItem";
		case OtherSpaceItem:
			return @"OtherSpaceItem";
	}
	
	NSAssert( NO, @"unknown item type" );
	return @"";		
}

- (FSItem*) parent
{
    return _parent;
}

- (FSItem*) root
{
    if ( [self isRoot] )
        return self;
    else
        return [[self parent] root];
}

- (BOOL) isRoot
{
    return _parent == nil;
}

- (BOOL) isFolder
{
	if ( ![self isSpecialItem] )
	{
		return _hasScanInfo ? _scanIsFolder : [[self fileURL] cachedIsDirectory];
	}
	else
		return NO;
}

- (BOOL) isPackage
{
	if ( ![self isSpecialItem] )
		return _hasScanInfo ? _scanIsPackage : [[self fileURL] cachedIsPackage];
	else
		return NO;
}

- (BOOL)isAlias
{
	if ( ![self isSpecialItem] )
	{
		return _hasScanInfo ? _scanIsAlias : [[self fileURL] cachedIsAliasOrSymbolicLink];
	}
	else
		return NO;
}

- (BOOL) exists
{
	return [[self fileURL] stillExists];
}

- (NSImage*) iconWithSize: (unsigned) iconSize
{
	//items for free space and other space don't have an icon
	if ( [self isSpecialItem] )
		return nil;
	
	FSItemDetails *details = [self details];
	if ( details->icons == nil )
		details->icons = [[NSMutableDictionary alloc] init];
	
	NSNumber *key = [NSNumber numberWithUnsignedInt: iconSize];
	NSImage *icon = [details->icons objectForKey: key];
	if ( icon == nil )
	{
        icon = [[NSWorkspace sharedWorkspace] iconForFile:[[self fileURL] path]];
        [icon setSize:NSMakeSize(iconSize, iconSize)];

        if ( icon == nil )
			icon = (id) [NSNull null];
		
		[details->icons setObject: icon forKey: key];
	}
	
	return (icon == (id)[NSNull null]) ? nil : icon;
}

#pragma mark -----------------child handlers-----------------------

- (NSEnumerator *) childEnumerator
{
	if ( ![self isSpecialItem] )
		return [_childs objectEnumerator];
	else
		return nil;
}

- (FSItem*) childAtIndex: (unsigned) index
{
	if ( ![self isSpecialItem] )
		return [_childs objectAtIndex: index];
	else
		return nil;
}

- (unsigned) childCount
{
	if ( ![self isSpecialItem] )
		return [_childs count];
	else
		return 0;
}

- (void) removeChild: (FSItem*) child updateParent: (BOOL) updateParent
{
	NSAssert( ![self isSpecialItem], @"removeChild is illegal call for special item" );
	
	NSUInteger index = [_childs indexOfObjectIdenticalTo: child];
	if ( index != NSNotFound )
	{
		unsigned long long myOldSize = [self sizeValue];
		unsigned long long myNewSize = myOldSize - [child sizeValue];
		
		[self setSizeValue: myNewSize];
		
		[_childs removeObjectAtIndex: index];
		
		if ( updateParent && ![self isRoot] )
			[[self parent] childChanged: self oldSize: myOldSize newSize: myNewSize];
	}
}

- (void) removeChildren: (NSArray<FSItem*>*) children updateParent: (BOOL) updateParent
{
	NSAssert( ![self isSpecialItem], @"removeChildren is illegal call for special item" );

	NSSet *childrenToRemove = [NSSet setWithArray: children];
	NSMutableIndexSet *indexes = [NSMutableIndexSet indexSet];
	unsigned long long removedSize = 0;

	NSUInteger count = [_childs count];
	for ( NSUInteger i = 0; i < count; i++ )
	{
		FSItem *child = [_childs objectAtIndex: i];
		if ( [childrenToRemove containsObject: child] )
		{
			[indexes addIndex: i];
			removedSize += [child sizeValue];
		}
	}

	if ( [indexes count] == 0 )
		return;

	unsigned long long myOldSize = [self sizeValue];
	unsigned long long myNewSize = myOldSize - removedSize;

	[self setSizeValue: myNewSize];
	[_childs removeObjectsAtIndexes: indexes];

	if ( updateParent && ![self isRoot] )
		[[self parent] childChanged: self oldSize: myOldSize newSize: myNewSize];
}

- (void) insertChild: (FSItem*) newChild updateParent: (BOOL) updateParent
{
	unsigned long long myOldSize = [self sizeValue];

	[newChild setParent: self];
	if ( _childs == nil )
		_childs = [[NSMutableArray alloc] init];

	// Sorted insert by size descending. Used to call an Omni category
	// method -insertObject:inArraySortedUsingSelector: that was removed
	// with OmniAppKitExtensions; the replacement uses NSMutableArray's
	// binary-search insertion API.
	NSUInteger insertIndex = [_childs
		indexOfObject: newChild
		inSortedRange: NSMakeRange(0, [_childs count])
		      options: NSBinarySearchingInsertionIndex
		usingComparator: ^NSComparisonResult(id a, id b) {
			return [(FSItem*)a compareSizeDescendingly: (FSItem*)b];
		}];
	[_childs insertObject: newChild atIndex: insertIndex];

	[self setSizeValue: [self sizeValue] + [newChild sizeValue]];

	if ( updateParent && ![self isRoot] )
		[[self parent] childChanged: self oldSize: myOldSize newSize: [self sizeValue]];
}

- (void) replaceChild: (FSItem*) oldChild
			 withItem: (FSItem*) newChild
		 updateParent: (BOOL) updateParent
{
	if ( oldChild != newChild )
	{
		unsigned long long myOldSize = [self sizeValue];
		
		[self removeChild: oldChild updateParent: NO];
		[self insertChild: newChild updateParent: NO];
		
		if ( updateParent && ![self isRoot] )
			[[self parent] childChanged: self oldSize: myOldSize newSize: [self sizeValue]];
	}
}

//if this is a folder, load all containing files
- (void) loadChildren
{
	BOOL usePhysicalSize = NO;
	
	id delegate = [self delegate];
	if ( [delegate respondsToSelector: @selector(fsItemShouldUsePhysicalFileSize:)] )
		usePhysicalSize = [delegate fsItemShouldUsePhysicalFileSize: self];
	
	if ( [self loadUsingBulkScannerAsOpaquePackage: NO usePhysicalSize: usePhysicalSize] )
		return;

	//use new optimized version of loadChilds
	[self loadChildrenAndSetKindStrings: YES
						usePhysicalSize: usePhysicalSize];
	
	LOG (@"package check count: %d", g_packageCheckCount);
}

- (void) loadPackageSize
{
	BOOL usePhysicalSize = NO;

	id delegate = [self delegate];
	if ( [delegate respondsToSelector: @selector(fsItemShouldUsePhysicalFileSize:)] )
		usePhysicalSize = [delegate fsItemShouldUsePhysicalFileSize: self];

	if ( [self loadUsingBulkScannerAsOpaquePackage: YES usePhysicalSize: usePhysicalSize] )
		return;

	unsigned long long packageSize = 0;
	NSDirectoryEnumerator *packageEnum =
		[[NSFileManager defaultManager] enumeratorAtURL: [self fileURL]
							 includingPropertiesForKeys: @[ NSURLTotalFileAllocatedSizeKey, NSURLTotalFileSizeKey ]
												options: 0
										   errorHandler: nil];
	NSURLResourceKey key = usePhysicalSize ? NSURLTotalFileAllocatedSizeKey : NSURLTotalFileSizeKey;
	for ( NSURL *url in packageEnum ) @autoreleasepool
	{
		if ( [delegate respondsToSelector: @selector(fsItemShouldContinueLoading)]
			 && ![delegate fsItemShouldContinueLoading] )
		{
			[NSException raise: FSItemLoadingCanceledException format: @""];
		}
		NSNumber *size = nil;
		[url getResourceValue: &size forKey: key error: nil];
		packageSize += [size unsignedLongLongValue];
	}
	[self setSizeValue: packageSize];
}

- (void) loadFileSize: (BOOL) usePhysicalSize
{
	id delegate = [self delegate];
	DIXInodeSet *inodes = [delegate respondsToSelector: @selector(fsItemHardlinkSet)]
							? (DIXInodeSet*) [delegate fsItemHardlinkSet] : NULL;

	struct stat info;
	if ( inodes != NULL && lstat( [[self fileURL] fileSystemRepresentation], &info ) == 0
		 && S_ISREG( info.st_mode ) && info.st_nlink > 1 )
	{
		_hardlinkDuplicate = !DIXInodeSetAdd( inodes, info.st_ino );
	}

	[self recalculateSize: usePhysicalSize updateParent: NO];
}

- (void) recalculateSizeFromDirectChildren
{
	UInt64 size = 0;
	for ( FSItem *child in _childs )
		size += [child sizeValue];
	[_childs sortUsingSelector: @selector(compareSizeDescendingly:)];
	[self setSizeValue: size];
}

- (void) sortChildrenBySizeRecursive
{
	if ( _childs == nil )
		return;

	for ( FSItem *child in _childs )
		[child sortChildrenBySizeRecursive];
	[_childs sortUsingSelector: @selector(compareSizeDescendingly:)];
}

#pragma mark -----------------sizes-----------------------

- (NSNumber*) size
{
	// Most items never need a boxed size. Keep only the integer on each item.
	return @(_sizeValue);
}

- (unsigned long long) sizeValue
{
	return _sizeValue;
}

- (void) purgeResourceCachesRecursive
{
    if ( _details )
        [_details->url purgeResourceValueCache];

    if ( _childs == nil )
        return;
    NSUInteger n = [_childs count];
    for ( NSUInteger i = 0; i < n; i++ )
        [[_childs objectAtIndex: i] purgeResourceCachesRecursive];
}

- (void) recalculateSize: (BOOL) usePhysicalSize updateParent: (BOOL) updateParent
{
	unsigned long long oldSize = [self sizeValue];
	UInt64 size = 0;
	
	switch ( [self type] )
	{
		case FileFolderItem:
			if ( [self isFolder] )
			{
				NSUInteger childCount = [_childs count];
				if ( _scanIsOpaquePackage )
				{
					// The bulk scanner recorded both totals.
					size = usePhysicalSize ? _scanPhysicalSize : _scanLogicalSize;
					break;
				}
				if ( childCount == 0 && _sizeValue > 0 )
				{
					// An opaque package whose total size was pre-stamped by
					// the enumeration loop's skip-descendants path. Keep it.
					size = _sizeValue;
					break;
				}
				unsigned i = (unsigned) childCount;
				while ( i-- )
				{
					FSItem *child = [_childs objectAtIndex: i];

					[child recalculateSize: usePhysicalSize updateParent: NO];

					size += [child sizeValue];
				}
				[_childs sortUsingSelector: @selector(compareSizeDescendingly:)];
			}
			else
			{
				//File. Second-or-later hardlink to an already-counted inode
				//contributes zero (du -sh semantics).
				if ( _hardlinkDuplicate )
					size = 0;
				//the bulk scanner recorded both sizes; asking the file system
				//again for every file would take long (and fail for files
				//that are protected or gone by now)
				else if ( _hasScanInfo )
					size = usePhysicalSize ? _scanPhysicalSize : _scanLogicalSize;
				else if ( usePhysicalSize )
					size = [[[self fileURL] cachedPhysicalSize] unsignedLongLongValue];
				else
					size = [[[self fileURL] cachedLogicalSize] unsignedLongLongValue];
			}
			break;
			
		case FreeSpaceItem:
            {
                NSNumber *freeSpace = [[self fileURL] getCachedNumberValue: NSURLVolumeAvailableCapacityKey];
                size = freeSpace == nil ? 0 : [freeSpace unsignedLongLongValue];
            }
			break;
			
		case OtherSpaceItem:
            {
                NSNumber *totalSpace = [[self fileURL] getCachedNumberValue: NSURLVolumeTotalCapacityKey];
                NSNumber *freeSpace = [[self fileURL] getCachedNumberValue: NSURLVolumeAvailableCapacityKey];

                UInt64 totalSpaceVal = totalSpace == nil ? 0 : [totalSpace unsignedLongLongValue];
                UInt64 freeSpaceVal = freeSpace == nil ? 0 : [freeSpace unsignedLongLongValue];

                //the root item must has finished calculating it's size, otherwise this doesn't work
                //The scanned files can add up to more than the used space (APFS clones are
                //counted once per copy), so don't let the unsigned subtraction wrap around:
                //an "other space" of ~18 EB breaks the tree map layout.
                UInt64 accountedVal = [[self root] sizeValue] + freeSpaceVal;
                size = totalSpaceVal > accountedVal ? totalSpaceVal - accountedVal : 0;
            }
			break;
	}
	
	[self setSizeValue: size];
	
	if ( updateParent && ![self isRoot])
		[[self parent] childChanged: self oldSize: oldSize newSize: size];
}

- (NSString *) kindNameIfKnown
{
	return [self isSpecialItem] ? @"" : _kindName;
}

//get display string for kind ("Application", "Simple Text Document", ...)
- (NSString *) kindName
{
	if ( ![self isSpecialItem] )
	{
	    if ( _kindName == nil )
			[self setKindString];
		
		return _kindName;
	}
	else
		return @"";
}

- (void) setKindString
{
	BOOL ignoreCreatorCode = NO;
	
	id delegate = [self delegate];
	if ( [delegate respondsToSelector: @selector(fsItemShouldIgnoreCreatorCode:)] )
		ignoreCreatorCode = [delegate fsItemShouldIgnoreCreatorCode: self];
	
	[self setKindStringIncludingChildren: NO];
}

//determines the kind of the file/folder as it is shown in the Finder's get info dialog.
//This routine tries to associate certain file criteria (type, creator, extension, ..)
//with the kind names so it can determine the kind name for similar files without asking
//the finder again and again.
- (void) setKindStringIncludingChildren: (BOOL) includingChildren
{
/*
    BOOL askLSCopyKindStringForTypeInfo = NO; //will be set to YES if file has type, creator or extension
	
	if ( [fileDesc isVolume] )
		kindNameKey = @".Volume";
	else if ( [self isAlias] )
		kindNameKey = @".Alias";
	else if (type != kLSUnknownType || creator != kLSUnknownCreator)
	{
		askLSCopyKindStringForTypeInfo = YES;
		kindNameKey = [[NSMutableString alloc] init];
		
		if (type != kLSUnknownType)
		{
			NSString *typeString = [[NSString alloc] initWithBytes:&type length:sizeof(OSType) encoding:NSMacOSRomanStringEncoding];
			[kindNameKey appendFormat:@"T:%@ ", typeString];
			[typeString release];
		}
		if (creator != kLSUnknownCreator)
		{
			NSString *creatorString = [[NSString alloc] initWithBytes:&creator length:sizeof(OSType) encoding:NSMacOSRomanStringEncoding];
			[kindNameKey appendFormat:@"C:%@ ", creatorString];
			[creatorString release];
		}
		
		if (extension)
			[kindNameKey appendString: extension];
	}
	else if ( [fileDesc isDirectory] && ( extension == nil || ![fileDesc isPackage] ) ) //regular folder (no package)
		kindNameKey = @".Folder";
	else if ( extension != nil )
	{
		askLSCopyKindStringForTypeInfo = YES;
		kindNameKey = [extension retain];
	}
	else if ( [fileDesc isExecutableBitSet] )
		kindNameKey = @".UnixExecutable";
	else
		kindNameKey = @".unknown";
	
	if ( g_kindNameDictionary == nil )
		g_kindNameDictionary = [[NSMutableDictionary alloc] init];
	
	NSString *kindName = [g_kindNameDictionary objectForKey: kindNameKey];
	
	if ( kindName != nil )
		[[self fileDesc] setKindString: kindName];
	else
	{
		if ( askLSCopyKindStringForTypeInfo )
			LSCopyKindStringForTypeInfo( type, creator, (CFStringRef)extension, (CFStringRef*) &kindName);	// kindName is retained
		
		if ( kindName == nil )
			kindName = [[fileDesc kindString] retain];
		
		if ( kindName != nil )
		{
			//remember kind name for similar files
			[g_kindNameDictionary setObject: kindName forKey: kindNameKey];
			
			[fileDesc setKindString: kindName];
			[kindName release];
		}
		else
			LOG( @"couldn't get kind name for '%@'; will use default kind", [self path]);
	}
	
	[kindNameKey release];
 */
    NSString *uti = [[self fileURL] cachedUTI];
    
    [_kindName release];
    _kindName = [CachedKindNameForUTI( uti ) retain];

    //no identifier if the file can't be asked (protected, or gone since the scan)
    if ( _kindName == nil && uti != nil )
    {
        _kindName = [[UTType typeWithIdentifier: uti].localizedDescription retain];
        
        //remember kind name for similar files
        CacheKindNameForUTI( uti, _kindName );
     }

    if ( _kindName == nil )
    {
        _kindName = [[self fileURL] getCachedStringValue: NSURLLocalizedTypeDescriptionKey];
        [_kindName retain];

        //unregistered types have no description of their own, but all of them say the same
        CacheKindNameForUTI( uti, _kindName );
    }

    //a kind left empty would be looked up again on every -kindName
    if ( _kindName == nil )
        _kindName = [UTTypeData.localizedDescription retain];
    
    //let our childs do the same
	if ( includingChildren && [self isFolder] )
	{
		unsigned i = [self childCount];
		while ( i-- )
			[[self childAtIndex: i] setKindStringIncludingChildren: YES];
	}
}

- (NSString *) name
{
	switch ( [self type] )
	{
		case FileFolderItem:
			return _hasScanInfo ? _scanName : [[self fileURL] cachedName];
		case FreeSpaceItem:
			return @"FreeSpaceItem";
		case OtherSpaceItem:
			return @"OtherSpaceItem";
	}
	
	NSAssert( NO, @"unknown item type" );
	return @"";
}

- (NSString *) path
{
	if ( ![self isSpecialItem] )
	{
		if ( [self isRoot] ) 
			return [[self fileURL] cachedPath];
		else
		{
			//parent path + "/" + name
			return [[[self parent] path] stringByAppendingPathComponent: [self name]];
		}
	}
	else
		return [self name];
}

- (NSString *) folderName
{
	if ( ![self isSpecialItem] )
	{
		FSItem *parent = [self parent];
		if ( parent == nil )
			return [[self path] stringByDeletingLastPathComponent];
		else
			return [parent path];
	}
	else
		return @"";
}

//display string for name (with or without extension; localized file names)
- (NSString *) displayName
{
	switch ( [self type] )
	{
		case FileFolderItem:
        {
            NSString *name = [[self fileURL] cachedDisplayName];
            if ( name == nil )
                name = [[self fileURL] cachedName];
            if ( name == nil )
                name = @"";
			return name;
        }
		case FreeSpaceItem:
			return NSLocalizedString( @"free space on drive", @"" );
		case OtherSpaceItem:
			return NSLocalizedString( @"space occupied by other files and folders", @"" );
	}
	
	NSAssert( NO, @"unknown item type" );
	return @"";
}

- (NSString *) displayFolderName
{
	if ( ![self isSpecialItem] )
	{
		FSItem *parent = [self parent];
		if ( parent != nil )
			return [[parent displayFolderName] stringByAppendingPathComponent: [parent displayName]];
		else
			return @"";
	}
	else
		return @"";
}

- (NSString *) displayPath
{
	if ( ![self isSpecialItem] )
		return [[self displayFolderName] stringByAppendingPathComponent: [self displayName]];
	else
		return [self displayName];
}

#pragma mark -----------------comparison helpers-----------------------

- (NSComparisonResult) compareSize: (FSItem*) other
{
	//if just one of the 2 FSItems (self xor other) is a special item, then the special item is considered to be
	//smaller (so the special items are at the end of the child array)
	if ( [self isSpecialItem] ^ [other isSpecialItem] )
		return NSOrderedDescending;
	
	UInt64 mySize = [self sizeValue];
	UInt64 otherSize = [other sizeValue];
	
	if ( mySize > otherSize )
		return NSOrderedDescending;
	if ( mySize < otherSize )
		return NSOrderedAscending;
	
	//if both FSItems have the same size, order by their names
	//(we don't use displayName here as this may result in a call to "LSCopyDisplayNameForRef")
	return [[self name] compareAsFilesystemName: [other name]];
}

- (NSComparisonResult) compareDisplayName: (FSItem*) other
{
	return [[self displayName] compareAsFilesystemName: [other displayName]];
}

#pragma mark -----------------pasteboard support-----------------------

- (NSArray<NSPasteboardType>*) supportedPasteboardTypes
{
	// NSFileContentsPboardType / -writeFileContents: are deprecated and
	// have no clean equivalent in the NSPasteboardItem flow; the modern
	// "this is the file" type is NSPasteboardTypeFileURL.
	NSMutableArray<NSPasteboardType> *types = [NSMutableArray arrayWithObjects: NSPasteboardTypeFileURL,
                                                                                NSPasteboardTypeString,
                                                                                nil ];

    NSString * uti = [[self fileURL] cachedUTI];

#define TESTTYPE( test, type ) if ( [uti isEqualToString: test] ) [types addObject: type]

	TESTTYPE( UTTypeRTF.identifier, NSPasteboardTypeRTF );
	TESTTYPE( UTTypeRTFD.identifier, NSPasteboardTypeRTFD );
	TESTTYPE( UTTypeHTML.identifier, NSPasteboardTypeHTML );
	TESTTYPE( UTTypePDF.identifier, NSPasteboardTypePDF );

#undef TESTTYPE

    // add TIFF is this is an image
    if ( (uti != nil && [[UTType typeWithIdentifier: uti] conformsToType: UTTypeImage]) )
        [types addObject: NSPasteboardTypeTIFF];

	return types;
}

- (BOOL) supportsPasteboardType: (NSString*) type
{
	NSString * uti = [[self fileURL] cachedUTI];

	return [type isEqualToString: NSPasteboardTypeFileURL]
			|| [type isEqualToString: NSPasteboardTypeString]
			|| ([type isEqualToString: NSPasteboardTypeTIFF] && (uti != nil && [[UTType typeWithIdentifier: uti] conformsToType: UTTypeImage]))
			|| ([type isEqualToString: NSPasteboardTypeRTF] && [uti isEqualToString: UTTypeRTF.identifier])
			|| ([type isEqualToString: NSPasteboardTypeRTFD] && [uti isEqualToString: UTTypeFlatRTFD.identifier])
			|| ([type isEqualToString: NSPasteboardTypeHTML] && [uti isEqualToString: UTTypeHTML.identifier])
			|| ([type isEqualToString: NSPasteboardTypePDF] && [uti isEqualToString: UTTypePDF.identifier]);
}

- (void) writeToPasteboard: (NSPasteboard*) pboard
{
	// Modern NSPasteboardItem flow: a single item with self as the data
	// provider for every supported type. Data is produced lazily via the
	// NSPasteboardItemDataProvider callback below.
	NSArray<NSPasteboardType> *types = [self supportedPasteboardTypes];
	NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
	[item setDataProvider: self forTypes: types];
	[pboard clearContents];
	[pboard writeObjects: @[ item ]];
	[item release];
}

- (void) writeToPasteboard: (NSPasteboard*) pasteboard withTypes: (NSArray*) types
{
	[NTFilePasteboardSource file: [self fileURL] toPasteboard: pasteboard types: types];
}

#pragma mark - NSPasteboardItemDataProvider

- (void) pasteboard: (NSPasteboard*) pboard
               item: (NSPasteboardItem*) item
 provideDataForType: (NSPasteboardType) type
{
    NSURL *url = [self fileURL];
    NSString *path = [url cachedPath];
    NSString *uti = [url cachedUTI];

	if ([type isEqualToString:NSPasteboardTypeFileURL])
	{
		[item setString:[url absoluteString] forType:NSPasteboardTypeFileURL];
	}
	else if ([type isEqualToString:NSPasteboardTypeString])
	{
		[item setString:path forType:NSPasteboardTypeString];
	}
    else if ([type isEqualToString:NSPasteboardTypeTIFF])
    {
        if ([uti isEqualToString: UTTypeTIFF.identifier])
            [item setData:[NSData dataWithContentsOfFile:[url path]] forType:NSPasteboardTypeTIFF];
        else if ( (uti != nil && [[UTType typeWithIdentifier: uti] conformsToType: UTTypeImage]) )
        {
            NSImage *image = [[[NSImage alloc] initWithContentsOfFile:[url path]] autorelease];
            if (image)
            {
                NSData* data = [image TIFFRepresentation];
                if (data)
                    [item setData:data forType:NSPasteboardTypeTIFF];
            }
        }
    }
	else if ([type isEqualToString:NSPasteboardTypeRTF])
	{
		if ([uti isEqualToString: UTTypeRTF.identifier])
			[item setData:[NSData dataWithContentsOfFile:path] forType:NSPasteboardTypeRTF];
	}
	else if ([type isEqualToString:NSPasteboardTypeRTFD])
	{
		if ([uti isEqualToString: UTTypeFlatRTFD.identifier])
		{
			NSFileWrapper *tempRTFDData = [[[NSFileWrapper alloc] initWithURL:url options:0 error:nil] autorelease];
			[item setData:[tempRTFDData serializedRepresentation] forType:NSPasteboardTypeRTFD];
		}
	}
	else if ([type isEqualToString:NSPasteboardTypeHTML])
	{
		if ([uti isEqualToString: UTTypeHTML.identifier])
			[item setData:[NSData dataWithContentsOfFile:path] forType:NSPasteboardTypeHTML];
	}
	else if ([type isEqualToString:NSPasteboardTypePDF])
	{
		if ([uti isEqualToString: UTTypePDF.identifier])
			[item setData:[NSData dataWithContentsOfFile:path] forType:NSPasteboardTypePDF];
	}
}

@end

//================ implementation FSItem(Private) ======================================================

@implementation FSItem(Private)

- (id) initWithURL: (NSURL*)url
            parent: (FSItem*) parent
     setKindString: (BOOL) setKindString
   usePhysicalSize: (BOOL) usePhysicalSize
{
    self = [super init];
	
	_type = FileFolderItem;
    _parent = parent;	//no retain
    
    if ( parent != nil )
        [parent->_childs addObject: self];
    
    //_hash = 0;	//will be generated on demand (see FSItem.hash)
	
    [self details]->url = [url retain];
	
	BOOL isFolder = [url isDirectory];

	if ( !isFolder )
	{
		 if ( usePhysicalSize )
			[self setSizeValue: [[url physicalSize] unsignedLongLongValue]];
		 else
			[self setSizeValue: [[url logicalSize] unsignedLongLongValue]];
	}
    else
        _childs = [[NSMutableArray<FSItem*> alloc] init];
	
	if ( setKindString )
		[self setKindStringIncludingChildren: NO];
	
    if ( isFolder )
		g_folderCount++;
    else
        g_fileCount++;
	
    return self;
}

- (void) setParent: (FSItem*) parent
{
	_parent = parent; //weak reference (parents owns us)
	
	[self setDelegate: nil]; //we use our parent's delegate
	
	//_hash = 0; //our hash is now invalid as it depends on the path
}

- (void) onParentDealloc
{
	_parent = nil;
}

- (void) loadChildrenAndSetKindStrings: (BOOL) setKindStrings
					   usePhysicalSize: (BOOL) usePhysicalSize
{
    if ( ![self isFolder] )
        return;
	
	id delegate = [self delegate];
	
    //should we cancel the loading?
    if ( [delegate respondsToSelector: @selector(fsItemEnteringFolder:)]
        && ![delegate fsItemEnteringFolder: self] )
    {
        [NSException raise: FSItemLoadingCanceledException format: @""];
    }

    [_childs release];
    _childs = [[NSMutableArray alloc] init];

    //should the kind strings of our childs should be set initially?
	//this an optimization
	if ( setKindStrings && ![self isRoot] )
	{
		if ( ![delegate respondsToSelector:@selector(fsItemShouldLookIntoPackages:)]
			|| ![delegate fsItemShouldLookIntoPackages: self] )
		{
			setKindStrings = ![self isPackage];
		}
	}
    
    NSArray<NSString*> *urlProperties = [NSArray<NSString*> arrayWithObjects:
                                        //NSURLLocalizedNameKey,
                                        NSURLNameKey,
                                        NSURLIsVolumeKey,
                                        NSURLIsPackageKey,
                                        NSURLIsDirectoryKey,
                                        //NSURLIsSymbolicLinkKey,
                                        NSURLTypeIdentifierKey,
                                        //NSURLLocalizedTypeDescriptionKey,
                                        NSURLFileSizeKey,
                                        NSURLTotalFileAllocatedSizeKey,
                                        NSURLFileSizeKey,
                                        NSURLTotalFileAllocatedSizeKey,
                                        NSURLLinkCountKey,                 // for hardlink dedup
                                        NSURLFileResourceIdentifierKey,    // unique-per-volume inode id
                                        nil];

    // Hardlink-dedup state is reset by the caller before starting a scan
    // (FileSystemDoc Stage 8.5 Wave 2 invokes +[FSItem resetHardlinkDedup]
    // once before walking all top-level subtrees). It must NOT be reset
    // per-root here, because Wave 2 walks each top-level child as its own
    // orphan FSItem with parent=nil — every orphan is isRoot=YES and a
    // per-root reset would defeat dedup across them.
    os_unfair_lock_lock(&g_seenHardlinkInodesLock);
    if ( g_seenHardlinkInodes == nil )
        g_seenHardlinkInodes = [[NSMutableSet alloc] init];
    os_unfair_lock_unlock(&g_seenHardlinkInodesLock);

    // stack of directories (Path to directory currently beeing canned)
    NSMutableArray<FSItem*> *itemStack = [[NSMutableArray alloc] init];
    
    [itemStack addObject:self];
    
    NSDirectoryEnumerator *dirEnum = [[NSFileManager defaultManager] enumeratorAtURL: [self fileURL]
                                                          includingPropertiesForKeys: urlProperties
                                                                             options: 0//NSDirectoryEnumerationSkipsSubdirectoryDescendants
                                                                        errorHandler: ^(NSURL *url, NSError *error)
                                      {
                                          // Handle the error.
                                          // Return YES if the enumeration should continue after the error.
                                          LOG(@"error listing '%@': %@", [url path], error);
                                          // stop if there is a problem with the directory itself
                                          if ( [url isEqualToURL: [self fileURL]])
                                              return NO;
                                          else
                                              return YES;
                                      }
                                      ];
    NSUInteger lastEnumLevel = 1;
    BOOL lastItemWasDir = NO;
    FSItem *lastDirItem = nil;
    NSUInteger filesSinceYield = 0;

    for ( NSURL *currentUrl in dirEnum) @autoreleasepool
    {
        // Wrapping each iteration in @autoreleasepool keeps peak memory flat
        // on large scans — NSURL/getResourceValue produces many transient
        // autoreleased objects per item and without this pool they all sit
        // on the outer pool until the entire enumeration finishes.

        // Every ~64 entries, give the runloop a chance to dispatch events.
        // Without this, a huge flat directory (e.g. node_modules, mailbox
        // stores) can hold the main thread for many seconds, producing a
        // beach-ball and making the Cancel / Quit / About menu items
        // unreachable. Use the dedicated -fsItemShouldContinueLoading hook
        // (which has no stack-state implications) rather than reusing
        // fsItemEnteringFolder: -- doing the latter pushes a duplicate of
        // the current folder onto the delegate's directory stack every
        // 64 files, which corrupts the bookkeeping (silently in Release,
        // tripping NSParameterAssert in Debug).
        if ( ++filesSinceYield >= 64 )
        {
            filesSinceYield = 0;
            if ( [delegate respondsToSelector: @selector(fsItemShouldContinueLoading)]
                 && ![delegate fsItemShouldContinueLoading] )
            {
                [NSException raise: FSItemLoadingCanceledException format: @""];
            }
        }

        // Always exclude /Volumes from any scan. On modern macOS it cross-
        // mounts back to the system volume root (/Volumes/Macintosh HD) and
        // also holds every external / network / disk-image mount, so walking
        // it from a scan of / either double-counts the boot volume or fans
        // out across unrelated disks. Skipping early avoids the cache fill
        // and the FSItem allocation entirely.
        if ( [[currentUrl path] isEqualToString: @"/Volumes"] )
        {
            [dirEnum skipDescendants];
            continue;
        }

        // macOS 26 (Tahoe) magic directories: .nofollow and .resolve appear
        // at root (and inside /System/Volumes/Data/) as symlink-resolution-
        // disabled re-rooted views of the filesystem. Walking them would
        // double-count the entire tree.
        {
            NSString *leaf = [currentUrl lastPathComponent];
            if ( [leaf isEqualToString: @".nofollow"]
                 || [leaf isEqualToString: @".resolve"] )
            {
                [dirEnum skipDescendants];
                continue;
            }
        }

        // cache all needed properties (NSURL purges all values upon next pass through the run loop)
        [currentUrl cacheResourcesInArray: urlProperties];
        
        if ( [dirEnum level] > lastEnumLevel )
        {
#ifdef DEBUG
            // we have entered a sub directory
            // we expect NSDirectoryEnumerator do do a "deep first" search, so:
            
            NSAssert(lastItemWasDir, @"if we are now one level deeper, the last item must have been a directory");
            NSAssert(lastDirItem == [[itemStack lastObject]->_childs lastObject], @"lastDirItem is supposed to be last item added as last child\n   last dir:            '%@'\n    last child:  '%@'",
                     [[lastDirItem fileURL] path], [[[[itemStack lastObject]->_childs lastObject] fileURL] path]);
            // level must be one deeper
            NSAssert( (lastEnumLevel +1) == [dirEnum level], @"not dived into dir?? current level: %lu, last level: %lu", lastEnumLevel, [dirEnum level]);
            
            NSURL *lastDirUrl = [lastDirItem fileURL];
            
            // "item" must be immediate child of "lastDir"
            NSAssert([currentUrl residesInDirectoryURL: lastDirUrl], @"current item is not child of last dir\n    current path: '%@'\n    current dir:  '%@'\n   last dir:            '%@'",
                     [currentUrl path],
                     [[currentUrl path] stringByDeletingLastPathComponent],
                     [lastDirUrl path]);
#endif
            [itemStack addObject: lastDirItem];
            
            //should we cancel the loading?
            if ( [delegate respondsToSelector: @selector(fsItemEnteringFolder:)]
                && ![delegate fsItemEnteringFolder: lastDirItem] )
            {
                [NSException raise: FSItemLoadingCanceledException format: @""];
            }
        }
        else if ([dirEnum level] < lastEnumLevel )
        {
            // level can be one or more steps higher
            NSUInteger levelsWalkedUp = lastEnumLevel - [dirEnum level];
            
            // walk n levels up
            for ( NSUInteger i = 0; i < levelsWalkedUp; i++ )
            {
                //should we cancel the loading?
                if ( [delegate respondsToSelector: @selector(fsItemExittingFolder:)]
                    && ![delegate fsItemExittingFolder: [itemStack lastObject]] )
                {
                    [NSException raise: FSItemLoadingCanceledException format: @""];
                }

                [itemStack removeLastObject];
            }
            
#ifdef DEBUG
            // .. and check whether the current url resides in that directory
            NSURL *directoryURLExpected = [[itemStack lastObject] fileURL];
            
            // "currentUrl" must be immediate child of "directoryURLExpected"
            NSAssert([currentUrl residesInDirectoryURL: directoryURLExpected], @"current item is not child of last dir\n    current path: '%@'\n    current dir:  '%@'\n   dir expected:            '%@'",
                     [currentUrl path],
                     [[currentUrl path] stringByDeletingLastPathComponent],
                     [directoryURLExpected path]);
#endif
        }
        else
        {
#ifdef DEBUG
            // "item" must be immediate child of current directory
            NSAssert([currentUrl residesInDirectoryURL: [[itemStack lastObject] fileURL]], @"current item is not child of last dir\n    current path: '%@'\n    current dir:  '%@'\n   last dir:            '%@'",
                     [currentUrl path],
                     [[currentUrl path] stringByDeletingLastPathComponent],
                     [[[itemStack lastObject] fileURL] path]);
#endif
        }
        
        FSItem *currentItem = [[FSItem alloc] initWithURL: currentUrl
                                                   parent: [itemStack lastObject]
                                            setKindString: setKindStrings
                                          usePhysicalSize: usePhysicalSize];

        // Hardlink dedup. Only test files (folders can't be hardlinked on
        // macOS) and only when link count > 1 (the vast majority of files
        // are single-link, so this avoids inflating the seen-set with junk).
        if ( ![currentUrl isDirectory] )
        {
            NSNumber *linkCount = [currentUrl getCachedNumberValue: NSURLLinkCountKey];
            if ( linkCount != nil && [linkCount intValue] > 1 )
            {
                id fileID = nil;
                [currentUrl getCachedResourceValue: &fileID
                                            forKey: NSURLFileResourceIdentifierKey
                                             error: nil];
                if ( fileID != nil )
                {
                    os_unfair_lock_lock(&g_seenHardlinkInodesLock);
                    if ( [g_seenHardlinkInodes containsObject: fileID] )
                        currentItem->_hardlinkDuplicate = YES;
                    else
                        [g_seenHardlinkInodes addObject: fileID];
                    os_unfair_lock_unlock(&g_seenHardlinkInodesLock);
                }
            }
        }

        if ( [currentUrl isFirmlink] )
        {
            // tests show that firmlinks are not followed by NSDirectoryEnumerator, but
            // Apple tends to change thinks so we tell the enumerator to not enter the directory
            [dirEnum skipDescendants];
            [currentItem loadChildrenAndSetKindStrings: setKindStrings
                                       usePhysicalSize: usePhysicalSize];
        }
        else if ( [currentUrl isVolume] )
        {
            // on 10.15 Beta 7 the mount point /System/Volume/data is followed,
            // although this should not be the case according to the docs
            [dirEnum skipDescendants];
        }
        else if ( [currentUrl isPackage]
                  && ( ![delegate respondsToSelector: @selector(fsItemShouldLookIntoPackages:)]
                       || ![delegate fsItemShouldLookIntoPackages: currentItem] ) )
        {
            // Package (.app, .photoslibrary, .keynote, etc.). Treat as opaque
            // -- don't allocate FSItems for the package's contents, but DO
            // walk it in a tight loop just to compute the package's total
            // size so the tree map shows accurate space usage.
            [dirEnum skipDescendants];

            unsigned long long packageSize = 0;
            NSDirectoryEnumerator *pkgEnum =
                [[NSFileManager defaultManager] enumeratorAtURL: currentUrl
                                     includingPropertiesForKeys: @[ NSURLTotalFileAllocatedSizeKey,
                                                                    NSURLFileAllocatedSizeKey ]
                                                        options: 0
                                                   errorHandler: nil];
            for ( NSURL *u in pkgEnum ) @autoreleasepool
            {
                NSNumber *sz = nil;
                NSURLResourceKey key = usePhysicalSize ? NSURLTotalFileAllocatedSizeKey
                                                       : NSURLFileAllocatedSizeKey;
                [u getResourceValue: &sz forKey: key error: nil];
                if ( sz != nil )
                    packageSize += [sz unsignedLongLongValue];
            }
            [currentItem setSizeValue: packageSize];
        }

        lastItemWasDir = [currentUrl isDirectory];
        
        lastDirItem = lastItemWasDir ? currentItem : nil;
        
        lastEnumLevel = [dirEnum level];
        
        [currentItem release];
    }
 
    // signal exiting of remaining folders
    for ( FSItem * stackItem in [itemStack reverseObjectEnumerator] )
    {
        //should we cancel the loading?
        if ( [delegate respondsToSelector: @selector(fsItemExittingFolder:)]
            && ![delegate fsItemExittingFolder: stackItem] )
        {
            [NSException raise: FSItemLoadingCanceledException format: @""];
        }
     }
    
    [itemStack release];

	[self recalculateSize: usePhysicalSize updateParent:NO];

	// Drop the per-URL resource caches now that every FSItem has size + kind
	// stamped onto itself. On a 1M-file scan this releases a few hundred MB
	// of dictionary chains that would otherwise stay resident until the
	// document closes.
	if ( [self isRoot] )
		[self purgeResourceCachesRecursive];
}

#pragma mark -----------------bulk scanner-----------------------

static int BulkScannerThreadCount( NSURL *url )
{
	NSInteger configured = [[NSUserDefaults standardUserDefaults] integerForKey: @"DIXScanThreads"];
	if ( configured > 0 )
		return (int) MIN( configured, 64 );

	// Network file systems answer better to a couple of connections at a time.
	// Locally, kernel time per entry keeps growing with the thread count, and
	// measurements of a 1.5M item tree show little gain past the performance cores.
	if ( ![url isLocalVolume] )
		return 2;

	int performanceCores = 0;
	size_t length = sizeof(performanceCores);
	if ( sysctlbyname( "hw.perflevel0.physicalcpu", &performanceCores, &length, NULL, 0 ) != 0 || performanceCores <= 0 )
		performanceCores = (int) [[NSProcessInfo processInfo] activeProcessorCount];
	return MAX( 2, MIN( performanceCores, 8 ) );
}

// Returns NO if the old walker has to do the job (turned off by the user, or a
// volume that cannot do bulk reads). Raises FSItemLoadingCanceledException on cancel.
- (BOOL) loadUsingBulkScannerAsOpaquePackage: (BOOL) asOpaquePackage usePhysicalSize: (BOOL) usePhysicalSize
{
	if ( [[NSUserDefaults standardUserDefaults] boolForKey: @"DIXLegacyScanner"] )
		return NO;

	NSURL *url = [self fileURL];
	id delegate = [self delegate];

	if ( ![self isFolder] )
		return YES;

	BOOL lookIntoPackages = [delegate respondsToSelector: @selector(fsItemShouldLookIntoPackages:)]
							&& [delegate fsItemShouldLookIntoPackages: self];

	DIXScanOptions options = { 0 };
	options.rootPath = [url fileSystemRepresentation];
	options.threads = BulkScannerThreadCount( url );
	options.rootIsOpaquePackage = asOpaquePackage;
	options.lookIntoPackages = lookIntoPackages;
	options.fileCounter = &g_fileCount;
	options.folderCounter = &g_folderCount;
	if ( [delegate respondsToSelector: @selector(fsItemHardlinkSet)] )
		options.inodes = (DIXInodeSet*) [delegate fsItemHardlinkSet];

	DIXScan *scan = DIXScanStart( &options );

	BOOL canceled = NO;
	BOOL reportsPath = [delegate respondsToSelector: @selector(fsItemScanningPath:)];
	BOOL polls = [delegate respondsToSelector: @selector(fsItemShouldContinueLoading)];
	while ( !DIXScanWait( scan, 50 ) )
	{
		if ( canceled )
			continue;

		@autoreleasepool
		{
			char path[1024];
			if ( reportsPath && DIXScanCopyCurrentPath( scan, path, sizeof(path) ) )
				[delegate fsItemScanningPath: [NSString stringWithUTF8String: path]];

			if ( polls && ![delegate fsItemShouldContinueLoading] )
			{
				canceled = YES;
				DIXScanCancel( scan );
			}
		}
	}

	if ( canceled || ( polls && ![delegate fsItemShouldContinueLoading] ) )
	{
		DIXScanFree( scan );
		[NSException raise: FSItemLoadingCanceledException format: @""];
	}

	if ( DIXScanIsUnsupported( scan ) )
	{
		DIXScanFree( scan );
		return NO;
	}

	DIXScanNode *root = DIXScanFinish( scan );

	if ( asOpaquePackage )
	{
		[self setSizeValue: atomic_load( usePhysicalSize ? &root->physicalSize : &root->logicalSize )];
	}
	else
	{
		@autoreleasepool
		{
			[_childs release];
			_childs = nil;

			AdoptionCache *cache = calloc( 1, sizeof(*cache) );
			cache->kinds = [NSMapTable mapTableWithKeyOptions: NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality
													  valueOptions: NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPersonality];
			[self adoptChildrenOfScanNode: root cache: cache usePhysicalSize: usePhysicalSize];
			free( cache );
			[self setSizeValue: atomic_load( usePhysicalSize ? &root->physicalSize : &root->logicalSize )];

			// The scanner sorted by physical size. The items already carry their
			// logical sizes, so only re-sort (re-reading every file is slow).
			if ( !usePhysicalSize )
				[self sortChildrenBySizeRecursive];
		}
	}

	DIXScanFree( scan );
	return YES;
}

- (void) adoptChildrenOfScanNode: (DIXScanNode*) node cache: (AdoptionCache*) cache usePhysicalSize: (BOOL) usePhysicalSize
{
	if ( _childs == nil )
		_childs = [[NSMutableArray alloc] initWithCapacity: node->childCount];

	while ( node->first != NULL )
	{
		DIXScanNode *childNode = node->first;
		FSItem *child = [[FSItem alloc] initWithScanNode: childNode
												  parent: self
												   cache: cache
										 usePhysicalSize: usePhysicalSize];
		[_childs addObject: child];
		[child release];

		if ( childNode->first != NULL )
			[child adoptChildrenOfScanNode: childNode cache: cache usePhysicalSize: usePhysicalSize];
		DIXScanDiscardFirstChild( node );
	}
}

- (id) initWithScanNode: (DIXScanNode*) node
				 parent: (FSItem*) parent
				  cache: (AdoptionCache*) cache
		usePhysicalSize: (BOOL) usePhysicalSize
{
	self = [super init];

	_type = FileFolderItem;
	_parent = parent; //no retain
	_hasScanInfo = YES;
	_scanIsFolder = node->kind != DIXNodeFile;
	_scanIsPackage = node->kind == DIXNodePackage;
	_scanIsOpaquePackage = _scanIsPackage && node->first == NULL;
	_scanIsAlias = node->isAlias;
	_hardlinkDuplicate = node->isHardlinkDuplicate;
	_scanLogicalSize = atomic_load_explicit( &node->logicalSize, memory_order_relaxed );
	_scanPhysicalSize = atomic_load_explicit( &node->physicalSize, memory_order_relaxed );
	_sizeValue = usePhysicalSize ? _scanPhysicalSize : _scanLogicalSize;

	unsigned hash = 0;
	for ( const unsigned char *p = (const unsigned char*)node->name; *p; ++p )
		hash = hash * 31 + *p;
	ScanName *slot = &cache->names[hash % ScanNameSlots];
	if ( slot->string && strcmp( slot->bytes, node->name ) == 0 )
		_scanName = [slot->string retain];
	else
	{
		_scanName = [[NSString alloc] initWithUTF8String: node->name];
		if ( _scanName == nil ) // not valid UTF-8
			_scanName = [[[NSFileManager defaultManager] stringWithFileSystemRepresentation: node->name
									length: strlen( node->name )] copy];
		if ( _scanName == nil )
			_scanName = [[NSString alloc] initWithCString: node->name encoding: NSMacOSRomanStringEncoding];
		// Copy short names. The page containing node may be unmapped next.
		size_t length = strlen( node->name );
		if ( length < sizeof(slot->bytes) )
		{
			memcpy( slot->bytes, node->name, length + 1 );
			slot->string = _scanName;
		}
	}

	// One kind name per file type, no matter how many files have that type.
	NSString *kindName = (NSString*) NSMapGet( cache->kinds, node->uti );
	if ( kindName == nil )
	{
		NSString *uti = [NSString stringWithUTF8String: node->uti];
		kindName = CachedKindNameForUTI( uti );
		if ( kindName == nil )
		{
			kindName = [UTType typeWithIdentifier: uti].localizedDescription;
			if ( kindName == nil )
				kindName = [[self fileURL] getCachedStringValue: NSURLLocalizedTypeDescriptionKey];
			CacheKindNameForUTI( uti, kindName );
		}
		if ( kindName != nil )
			NSMapInsert( cache->kinds, node->uti, kindName );
	}
	// e.g. an unregistered type on a file that can't be asked (see -setKindStringIncludingChildren:)
	if ( kindName == nil )
		kindName = UTTypeData.localizedDescription;
	_kindName = [kindName retain];

	return self;
}

//compare the size of 2 FSItems
- (NSComparisonResult) compareSizeDescendingly: (FSItem*) other
{
	//flip result of compareSize:
	switch( [self compareSize: other] )
	{
		case NSOrderedDescending:
			return NSOrderedAscending;
		case NSOrderedAscending:
			return NSOrderedDescending;
		default:
			return NSOrderedSame;
	}
}

- (void) setSize: (NSNumber*) newSize
{
	NSParameterAssert( newSize != nil );
	
	[self setSizeValue: [newSize unsignedLongLongValue]];
}

- (void) setSizeValue: (unsigned long long) newSize
{
	_sizeValue = newSize;
}

- (void) childChanged: (FSItem*) child
			  oldSize: (unsigned long long) oldSize
			  newSize: (unsigned long long) newSize
{
	if ( oldSize == newSize )
		return;
	
	unsigned long long myOldSize = [self sizeValue];
	unsigned long long myNewSize = myOldSize - oldSize + newSize;
	
	//child will be released by "removeChild", so prevent it from beeing freed
	[[child retain] autorelease];
	
	//keep childs array sorted
	[self removeChild: child updateParent: NO];
	[self insertChild: child updateParent: NO];
	
	[self setSizeValue: myNewSize];
	
	if ( ![self isRoot] )
		[[self parent] childChanged: self oldSize: myOldSize newSize: myNewSize];
}

@end

