//
//  SelectionListController.m
//  Disk Inventory Z
//
//  Created by Tjark Derlien on 31.03.05.
//
//  Copyright (C) 2005 Tjark Derlien.
//  Modifications © 2026 Dani Sarfati.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.

//

#import "SelectionListController.h"
#import "FileSystemDoc.h"
#import "FileKindsPopupController.h"
#import "Timing.h"

#include <stdatomic.h>

// Typing quickly starts one search, not one per key.
#define SEARCH_DELAY_MILLIS 150

// Shared by the main thread and the search queue. "controller" is not retained and
// only used on the main thread; it is NULL once the result isn't wanted any more.
typedef struct SearchRequest
{
	atomic_int references;
	atomic_bool cancelled;
	SelectionListController *controller;
} SearchRequest;

static void ReleaseRequest( SearchRequest *request )
{
	if ( atomic_fetch_sub( &request->references, 1 ) == 1 )
		free( request );
}

@interface SelectionListController(Privat)

- (void) windowWillClose: (NSNotification*) notification;

- (BOOL) isSearching;
- (void) startSearch;
- (void) cancelSearch;
- (void) performSearch;
- (void) searchFoundItems: (NSArray*) items;
- (NSArray*) foundItemsStillListed;
- (void) discardIndex;

- (void) startProgressAnimation;
- (void) stopProgressAnimation;
- (BOOL) progressAnimationIsRunning;

@end

@implementation SelectionListController

- (void) awakeFromNib
{
    NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];

    [_kindsPopupController addObserver: self forKeyPath: @"arrangedObjects" options: 0 context: nil];

    // register for window close event so we can remove ourself as observer from _kindsPopupController before it gets deallocated
    [notificationCenter addObserver: self
                           selector: @selector(windowWillClose:)
                               name: NSWindowWillCloseNotification
                             object: [_windowController window]];

	
	_indexToSearch = FSItemIndexAll;
	
	//we have to set the template menu propgrammatically so our "validateMenuItem:" method is called
	//(this is a known bug - see http://www.cocoabuilder.com/archive/message/cocoa/2004/4/21/104991)
	[[_searchField cell] setSearchMenuTemplate:[[_searchField cell] searchMenuTemplate]];
}

- (void) dealloc
{
	[self cancelSearch];
	[self discardIndex];
	[_foundItems release];
	[_serachString release];
	if ( _searchQueue != NULL )
		dispatch_release( _searchQueue );
	
	[super dealloc];
}

- (FileSystemDoc*) document
{
	return [_windowController document];
}

- (void) rearrangeObjects
{
	//if a large number of files are to be shown, this can take some time
	//so animate the progress indicator
	BOOL startStopPogrInd = ![self progressAnimationIsRunning];
	if ( startStopPogrInd )
		[self startProgressAnimation];
	
	[super rearrangeObjects];
	
	if ( startStopPogrInd )
		[self stopProgressAnimation];
}

- (id) collectionModel
{
	FileKindStatistic *kindStatistic = [super collectionModel];
	
	if ( NSIsControllerMarker( kindStatistic ) )
		return kindStatistic;
	
	if ( [self isSearching] )
		return [self foundItemsStillListed];
	
	if ( [kindStatistic isAllFileKindsItem] )
	{
		NSMutableSet *allFSItems = [NSMutableSet set];
		
		NSEnumerator *statEnum = [(NSArray*) [_kindsPopupController arrangedObjects] objectEnumerator];
		FileKindStatistic *stat;
		while ( (stat = [statEnum nextObject]) != nil )
		{
			if ( [stat isKindOfClass: [FileKindStatistic class]] )
				[allFSItems unionSet: [stat items]];
		}
		
		return allFSItems;
	}
	else
	{
		return [kindStatistic items];
	}
}

- (NSString*) searchString
{
	return _serachString;
}

- (void) setSearchString: (NSString*) newSearchString
{
    if (_serachString != newSearchString)
	{
        [_serachString autorelease];
        _serachString = [newSearchString copy];
    }
}

- (IBAction) search: (id) sender
{
    [self setSearchString:[sender stringValue]];
	
	if ( [self isSearching] )
		[self startSearch];
	else
	{
		[self cancelSearch];
		[self discardIndex];
		[_foundItems release];
		_foundItems = nil;
		[self rearrangeObjects];
	}
}

- (void)observeValueForKeyPath:(NSString*)keyPath
					  ofObject:(id)object
						change:(NSDictionary*)change
					   context:(void*)context
{
	//either the files or the selected kind changed
	[self discardIndex];
	
	//until the new search is done, this shows those of the old results that are still there
	[super observeValueForKeyPath: keyPath ofObject: object change: change context: context];
	
	if ( [self isSearching] )
		[self startSearch];
}

- (IBAction) searchInAll: (id) sender
{
	_indexToSearch = FSItemIndexAll;
	if ( [self isSearching] )
		[self startSearch];
}

- (IBAction) searchInNames: (id) sender
{
	_indexToSearch = FSItemIndexName;
	if ( [self isSearching] )
		[self startSearch];
}

- (IBAction) searchInKindNames: (id) sender
{
	_indexToSearch = FSItemIndexKind;
	if ( [self isSearching] )
		[self startSearch];
}

- (IBAction) searchInPaths: (id) sender
{
	_indexToSearch = FSItemIndexPath;
	if ( [self isSearching] )
		[self startSearch];
}

#pragma mark --------NSUserInterfaceValidations-----------------

- (BOOL) validateUserInterfaceItem: (id<NSValidatedUserInterfaceItem>) item
{
	// Only menu items have setState: — toolbar items don't expose that here.
	NSMenuItem *menuItem = [item isKindOfClass: [NSMenuItem class]] ? (NSMenuItem*) item : nil;
	SEL action = [item action];

    if ( action == @selector(searchInAll:) )
		[menuItem setState: (_indexToSearch == FSItemIndexAll) ? NSControlStateValueOn : NSControlStateValueOff];
	else if ( action == @selector(searchInNames:) )
		[menuItem setState: (_indexToSearch == FSItemIndexName) ? NSControlStateValueOn : NSControlStateValueOff];
	else if ( action == @selector(searchInKindNames:) )
		[menuItem setState: (_indexToSearch == FSItemIndexKind) ? NSControlStateValueOn : NSControlStateValueOff];
	else if ( action == @selector(searchInPaths:) )
		[menuItem setState: (_indexToSearch == FSItemIndexPath) ? NSControlStateValueOn : NSControlStateValueOff];

	return YES;
}


#pragma mark --------NSDraggingSource-----------------

- (NSDragOperation) draggingSession: (NSDraggingSession*) session
   sourceOperationMaskForDraggingContext: (NSDraggingContext) context
{
	//drag&drop within the application is not supported
	return ( context == NSDraggingContextWithinApplication )
	       ? NSDragOperationNone
	       : NSDragOperationCopy;
}

@end

@implementation SelectionListController(Privat)

- (BOOL) isSearching
{
	return [[self searchString] length] != 0;
}

- (void) startSearch
{
	[self cancelSearch];
	
	if ( _isClosing )
		return;
	
	if ( ![self progressAnimationIsRunning] )
		[self startProgressAnimation];
	
	SearchRequest *request = calloc( 1, sizeof(SearchRequest) );
	atomic_init( &request->references, 2 ); //_request and the block below
	atomic_init( &request->cancelled, false );
	request->controller = self;
	_request = request;
	
	dispatch_after( dispatch_time( DISPATCH_TIME_NOW, SEARCH_DELAY_MILLIS * NSEC_PER_MSEC ), dispatch_get_main_queue(), ^{
		[request->controller performSearch];
		ReleaseRequest( request );
	});
}

- (void) cancelSearch
{
	if ( _request == NULL )
		return;
	
	atomic_store( &_request->cancelled, true );
	_request->controller = nil;
	ReleaseRequest( _request );
	_request = NULL;
	
	[self stopProgressAnimation];
}

- (void) performSearch
{
	FileKindStatistic *kindStatistic = [super collectionModel];
	if ( kindStatistic == nil || NSIsControllerMarker( kindStatistic ) )
	{
		[self searchFoundItems: [NSArray array]];
		return;
	}
	
	if ( _index == nil )
	{
		uint64_t startTime = getTime();
		_index = [[FSItemIndex alloc] initWithKindStatistics:
					[kindStatistic isAllFileKindsItem] ? [[[self document] kindStatistics] allValues]
													   : [NSArray arrayWithObject: kindStatistic]];
		LOG( @"index creation:  %.2f seconds", subtractTime( getTime(), startTime ) );
	}
	
	if ( _searchQueue == NULL )
		_searchQueue = dispatch_queue_create( "io.github.danifunker.disk-inventory-z.search",
											  dispatch_queue_attr_make_with_qos_class( DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0 ) );
	
	SearchRequest *request = _request;
	atomic_fetch_add( &request->references, 1 );
	NSString *searchString = [[self searchString] copy];
	FSItemIndexType indexToSearch = _indexToSearch;
	
	//The items may have to be freed with the index, so do that on the main thread.
	//Blocks don't retain __block variables.
	__block FSItemIndex *index = [_index retain];
	
	dispatch_async( _searchQueue, ^{
		@autoreleasepool
		{
			uint64_t startTime = getTime();
			__block NSArray *items = [[index searchItems: searchString
												 inIndex: indexToSearch
											 isCancelled: ^{ return (BOOL) atomic_load( &request->cancelled ); }] retain];
			LOG( @"perform search:  %.2f seconds", subtractTime( getTime(), startTime ) );
			
			dispatch_async( dispatch_get_main_queue(), ^{
				if ( items != nil )
					[request->controller searchFoundItems: items];
				[items release];
				[index release];
				ReleaseRequest( request );
			});
		}
	});
	[searchString release];
}

- (void) searchFoundItems: (NSArray*) items
{
	[_foundItems autorelease];
	_foundItems = [items retain];
	
	[self cancelSearch]; //it's done
	[self rearrangeObjects];
}

//The files found last may have been moved to the trash, or another kind may be selected by now.
- (NSArray*) foundItemsStillListed
{
	FileKindStatistic *selected = [super collectionModel];
	BOOL allKinds = [selected isAllFileKindsItem];
	FileSystemDoc *doc = [self document];
	
	NSMutableArray *items = [NSMutableArray arrayWithCapacity: [_foundItems count]];
	for ( FSItem *item in _foundItems )
	{
		FileKindStatistic *statistic = allKinds ? [doc kindStatisticForKind: [item kindName]] : selected;
		if ( [[statistic items] containsObject: item] )
			[items addObject: item];
	}
	return items;
}

- (void) discardIndex
{
	[_index release];
	_index = nil;
}

- (void) windowWillClose: (NSNotification*) notification
{
	_isClosing = YES;
	[self cancelSearch];
	
    [_kindsPopupController removeObserver: self forKeyPath: @"arrangedObjects"];

    [[NSNotificationCenter defaultCenter] removeObserver: self];
}

- (void) startProgressAnimation
{
	[_progressIndicator setUsesThreadedAnimation: YES];
	[_progressIndicator setHidden: NO];
	[_progressIndicator startAnimation: self];
}

- (void) stopProgressAnimation
{
	[_progressIndicator stopAnimation: self];
	[_progressIndicator setHidden: YES];
	[_progressIndicator setUsesThreadedAnimation: NO];
}

- (BOOL) progressAnimationIsRunning
{
	return ![_progressIndicator isHidden];
}

@end

