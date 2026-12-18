//
//  FSItemIndex.m
//  Disk Inventory Z
//
//  Created by Tjark Derlien on 01.04.05.
//
//  Copyright (C) 2005 Tjark Derlien.
//  Modifications © 2026 Dani Sarfati.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.

//

#import "FSItemIndex.h"

#include <stdatomic.h>

#define NO_FOLDER	UINT32_MAX
#define CHUNK_SIZE	2048

struct FSItemIndexFolder
{
	uint32_t parent;
	BOOL isLocalizable;		// Finder may show it under another name
	NSString *name;			// retained
	NSString *path;			// retained; starts with the name of the scanned folder or volume
	NSString *displayPath;	// retained; nil if same as path
};

static BOOL Contains( NSString *string, NSString *searchString )
{
	return string != nil && [string rangeOfString: searchString options: NSCaseInsensitiveSearch].location != NSNotFound;
}

// Nothing is cached on the item, as that would keep a URL alive for it.
static NSString *DisplayNameOfFolderAtPath( NSString *path )
{
	NSString *name = nil;
	[[NSURL fileURLWithPath: path isDirectory: YES] getResourceValue: &name forKey: NSURLLocalizedNameKey error: nil];
	return name;
}

// A colon in a file name is shown as a slash. Returns the name itself if there is none.
static NSString *NameAsShown( NSString *name )
{
	return [name rangeOfString: @":" options: NSLiteralSearch].location == NSNotFound
		   ? name : [name stringByReplacingOccurrencesOfString: @":" withString: @"/"];
}

// Finder translates folders that hold an (empty) file ".localized" or have that
// extension, and applications. Everything else is shown under its own name, at most
// without the extension, which a search in the full name finds as well.
static BOOL IsLocalizable( FSItem *folder, NSString *name )
{
	if ( [name hasSuffix: @".localized"] || [name hasSuffix: @".app"] )
		return YES;

	// biggest first, so the empty ones are at the end
	for ( unsigned i = [folder childCount]; i-- > 0; )
	{
		FSItem *child = [folder childAtIndex: i];
		if ( [child sizeValue] != 0 )
			break;
		if ( [[child name] isEqualToString: @".localized"] )
			return YES;
	}
	return NO;
}

@interface FSItemIndex(Privat)
- (uint32_t) indexOfFolder: (FSItem*) folder;
- (BOOL) prepareDisplayNamesUnlessCancelled: (BOOL (^)(void)) isCancelled;
@end

@implementation FSItemIndex

- (id) initWithKindStatistics: (NSArray<FileKindStatistic*>*) kindStatistics
{
	NSParameterAssert( [NSThread isMainThread] );

	self = [super init];

	NSUInteger capacity = 0;
	for ( FileKindStatistic *statistic in kindStatistics )
		capacity += [[statistic items] count];

	_items = calloc( MAX( capacity, 1 ), sizeof(*_items) );
	_names = calloc( MAX( capacity, 1 ), sizeof(*_names) );
	_displayNames = calloc( MAX( capacity, 1 ), sizeof(*_displayNames) );
	_itemFolders = calloc( MAX( capacity, 1 ), sizeof(*_itemFolders) );
	_itemKinds = calloc( MAX( capacity, 1 ), sizeof(*_itemKinds) );
	_kindNames = [[NSMutableArray alloc] init];
	_localizableItems = [[NSMutableIndexSet alloc] init];
	_folderIndexes = CFDictionaryCreateMutable( NULL, 0, NULL, NULL );

	for ( FileKindStatistic *statistic in kindStatistics ) @autoreleasepool
	{
		uint32_t kind = (uint32_t) [_kindNames count];
		[_kindNames addObject: [statistic kindName] ?: @""];

		for ( FSItem *item in [statistic items] )
		{
			NSString *name = [item name] ?: @"";
			_items[_itemCount] = [item retain];
			_names[_itemCount] = [name copy];
			_itemFolders[_itemCount] = [self indexOfFolder: [item parent]];
			_itemKinds[_itemCount] = kind;
			if ( [item isFolder] && IsLocalizable( item, name ) )
				[_localizableItems addIndex: _itemCount];
			_itemCount++;
		}
	}

	CFRelease( _folderIndexes );
	_folderIndexes = NULL;

	return self;
}

- (void) dealloc
{
	for ( NSUInteger i = 0; i < _itemCount; i++ )
	{
		[_items[i] release];
		[_names[i] release];
		[_displayNames[i] release];
	}
	free( _items );
	free( _names );
	free( _displayNames );
	free( _itemFolders );
	free( _itemKinds );
	for ( NSUInteger i = 0; i < _folderCount; i++ )
	{
		[_folders[i].name release];
		[_folders[i].path release];
		[_folders[i].displayPath release];
	}
	free( _folders );
	[_kindNames release];
	[_localizableItems release];
	[_rootPath release];
	[_rootName release];

	[super dealloc];
}

- (NSArray<FSItem*>*) searchItems: (NSString*) searchString
						  inIndex: (FSItemIndexType) indexesToSearch
					  isCancelled: (BOOL (^)(void)) isCancelled
{
	const BOOL searchNames = ( indexesToSearch & (FSItemIndexName | FSItemIndexPath) ) != 0;
	const BOOL searchPaths = ( indexesToSearch & FSItemIndexPath ) != 0;
	// only such a string can match across the end of the folder's path
	const BOOL spansPath = searchPaths && [searchString rangeOfString: @"/"].location != NSNotFound;

	if ( searchNames && ![self prepareDisplayNamesUnlessCancelled: isCancelled] )
		return nil;

	BOOL *kindMatches = calloc( [_kindNames count] + 1, sizeof(BOOL) );
	if ( ( indexesToSearch & FSItemIndexKind ) != 0 )
		for ( NSUInteger i = 0; i < [_kindNames count]; i++ )
			kindMatches[i] = Contains( [_kindNames objectAtIndex: i], searchString );

	BOOL *folderMatches = calloc( _folderCount + 1, sizeof(BOOL) );
	BOOL *itemMatches = calloc( _itemCount + 1, sizeof(BOOL) );
	dispatch_queue_t queue = dispatch_get_global_queue( QOS_CLASS_USER_INITIATED, 0 );

	if ( searchPaths )
	{
		dispatch_apply( (_folderCount + CHUNK_SIZE - 1) / CHUNK_SIZE, queue, ^( size_t chunk ) {
			if ( isCancelled() )
				return;
			@autoreleasepool
			{
				NSUInteger end = MIN( (chunk + 1) * CHUNK_SIZE, _folderCount );
				for ( NSUInteger i = chunk * CHUNK_SIZE; i < end; i++ )
					folderMatches[i] = Contains( _folders[i].path, searchString )
									   || Contains( _folders[i].displayPath, searchString );
			}
		});
	}

	dispatch_apply( (_itemCount + CHUNK_SIZE - 1) / CHUNK_SIZE, queue, ^( size_t chunk ) {
		if ( isCancelled() )
			return;
		@autoreleasepool
		{
			NSUInteger end = MIN( (chunk + 1) * CHUNK_SIZE, _itemCount );
			for ( NSUInteger i = chunk * CHUNK_SIZE; i < end; i++ )
			{
				const uint32_t folder = _itemFolders[i];
				BOOL matches = kindMatches[_itemKinds[i]]
							   || ( folder != NO_FOLDER && folderMatches[folder] )
							   || ( searchNames && ( Contains( _names[i], searchString )
													 || Contains( _displayNames[i], searchString ) ) );
				if ( !matches && spansPath && folder != NO_FOLDER )
				{
					NSString *displayName = _displayNames[i] ?: _names[i];
					matches = Contains( [_folders[folder].path stringByAppendingPathComponent: _names[i]], searchString );
					if ( !matches && ( _folders[folder].displayPath != nil || _displayNames[i] != nil ) )
						matches = Contains( [_folders[folder].displayPath ?: _folders[folder].path
												stringByAppendingPathComponent: displayName], searchString );
				}
				itemMatches[i] = matches;
			}
		}
	});

	NSMutableArray *found = nil;
	if ( !isCancelled() )
	{
		found = [NSMutableArray array];
		for ( NSUInteger i = 0; i < _itemCount; i++ )
			if ( itemMatches[i] )
				[found addObject: _items[i]];
	}

	free( kindMatches );
	free( folderMatches );
	free( itemMatches );

	return found;
}

@end

@implementation FSItemIndex(Privat)

- (uint32_t) indexOfFolder: (FSItem*) folder
{
	if ( folder == nil )
		return NO_FOLDER;

	const void *known = NULL;
	if ( CFDictionaryGetValueIfPresent( _folderIndexes, folder, &known ) )
		return (uint32_t) (uintptr_t) known;

	uint32_t parent = [self indexOfFolder: [folder parent]];

	if ( _folderCount == _folderCapacity )
	{
		_folderCapacity = MAX( _folderCapacity * 2, 256 );
		_folders = realloc( _folders, _folderCapacity * sizeof(*_folders) );
	}

	FSItemIndexFolder *entry = &_folders[_folderCount];
	memset( entry, 0, sizeof(*entry) );
	entry->parent = parent;
	entry->name = [[folder name] ?: @"" copy];
	if ( parent == NO_FOLDER )
	{
		_rootPath = [[folder path] copy];
		_rootName = [[folder displayName] copy];
	}
	else
		entry->isLocalizable = IsLocalizable( folder, entry->name );

	CFDictionarySetValue( _folderIndexes, folder, (const void*) (uintptr_t) _folderCount );
	return (uint32_t) _folderCount++;
}

// Puts the paths together and asks for the names Finder translates. Goes on where
// a cancelled search stopped.
- (BOOL) prepareDisplayNamesUnlessCancelled: (BOOL (^)(void)) isCancelled
{
	for ( ; _foldersPrepared < _folderCount; _foldersPrepared++ ) @autoreleasepool
	{
		if ( _foldersPrepared % 256 == 0 && isCancelled() )
			return NO;

		FSItemIndexFolder *folder = &_folders[_foldersPrepared];
		if ( folder->parent == NO_FOLDER )
		{
			folder->path = [_rootName copy];
			continue;
		}

		const FSItemIndexFolder *parent = &_folders[folder->parent];
		folder->path = [[parent->path stringByAppendingPathComponent: folder->name] retain];

		NSString *displayName = nil;
		if ( folder->isLocalizable )
			displayName = DisplayNameOfFolderAtPath( [_rootPath stringByAppendingPathComponent:
														[folder->path substringFromIndex: [_rootName length]]] );
		if ( displayName == nil )
			displayName = NameAsShown( folder->name );
		if ( parent->displayPath != nil || ![displayName isEqualToString: folder->name] )
			folder->displayPath = [[parent->displayPath ?: parent->path stringByAppendingPathComponent: displayName] retain];
	}

	for ( ; _itemsPrepared < _itemCount; _itemsPrepared += CHUNK_SIZE ) @autoreleasepool
	{
		if ( isCancelled() )
			return NO;

		for ( NSUInteger i = _itemsPrepared; i < MIN( _itemsPrepared + CHUNK_SIZE, _itemCount ); i++ )
		{
			NSString *shown = NameAsShown( _names[i] );
			if ( shown != _names[i] )
				_displayNames[i] = [shown retain];
		}
	}

	while ( [_localizableItems count] != 0 ) @autoreleasepool
	{
		if ( isCancelled() )
			return NO;

		NSUInteger i = [_localizableItems firstIndex];
		if ( _itemFolders[i] != NO_FOLDER )
		{
			NSString *folderPath = [_rootPath stringByAppendingPathComponent:
										[_folders[_itemFolders[i]].path substringFromIndex: [_rootName length]]];
			NSString *displayName = DisplayNameOfFolderAtPath( [folderPath stringByAppendingPathComponent: _names[i]] );
			if ( displayName != nil && ![displayName isEqualToString: _names[i]] )
			{
				[_displayNames[i] release];
				_displayNames[i] = [displayName copy];
			}
		}
		[_localizableItems removeIndex: i];
	}

	return YES;
}

@end
