//
//  FSItem.m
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

#import "TreeMapViewController.h"
#import <TreeMapView/TreeMapView.h>
#import "MainWindowController.h"
#import "FileSizeFormatter.h"
#import "FSItem-Utilities.h"
#import "DIXPieChartView.h"

@interface TreeMapViewController(Private)

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(id)object change:(NSDictionary*)change context:(void*)context;
- (void) onDocumentSelectionChanged;
- (void) selectedItemsChanged: (NSNotification*) notification;
- (void) reloadData;

@end

@implementation TreeMapViewController

- (void) awakeFromNib
{
	FileSystemDoc *doc = [self document];
	
	NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];
	
    [notificationCenter addObserver: self
						   selector: @selector(zoomedItemChanged:)
							   name: ZoomedItemChangedNotification
							 object: doc];
	
    [notificationCenter addObserver: self
						   selector: @selector(viewOptionChanged:)
							   name: ViewOptionChangedNotification
							 object: doc];
	
    [notificationCenter addObserver: self
						   selector: @selector(itemsChanged:)
							   name: FSItemsChangedNotification
							 object: doc];

    // Stage 8.5 Wave 2: treemap is the most expensive view to redraw, so
    // we skip every itemsChanged that fires during a live scan and only
    // do the full rebuild + reload when the scan finishes. That keeps
    // top-level color assignment consistent (avoids palette drift as new
    // kinds appear) and dramatically reduces scan-time overhead.
    [notificationCenter addObserver: self
						   selector: @selector(scanFinished:)
							   name: DIXScanFinishedNotification
							 object: doc];

    [notificationCenter addObserver: self
						   selector: @selector(treeWillChange:)
							   name: FSItemsWillChangeNotification
							 object: doc];

    [notificationCenter addObserver: self
						   selector: @selector(treeMapViewDidRender:)
							   name: TreeMapViewDidRenderNotification
							 object: _treeMapView];

    [notificationCenter addObserver: self
						   selector: @selector(selectedItemsChanged:)
							   name: SelectedItemsChangedNotification
							 object: doc];

    [notificationCenter addObserver: self
						   selector: @selector(windowWillClose:)
							   name: NSWindowWillCloseNotification
							 object: [_treeMapView window]];
	
    [_fileNameTextField setStringValue: @""];
    [_fileSizeTextField setStringValue: @""];
	
	//set up KVO
	[doc addObserver: self forKeyPath: DocKeySelectedItem options: NSKeyValueObservingOptionNew context: nil];
	[[NSUserDefaultsController sharedUserDefaultsController] addObserver: self
															  forKeyPath: [@"values." stringByAppendingString: ShareKindColors]
																 options: 0
																 context: ShareKindColors];
	
	//create "free space" and "other space" items
	//(don't use [self rootItem] as we want the root, not the zoomed item)
	FSItem *rootItem =  [[self document] rootItem];
	
	_otherSpaceItem = [[FSItem alloc] initAsOtherSpaceItemForParent: rootItem];
	_freeSpaceItem = [[FSItem alloc] initAsFreeSpaceItemForParent: rootItem];
	
	[self reloadData];
}

- (void) dealloc
{
	[_otherSpaceItem release];
	[_freeSpaceItem release];
	[_freeSpaceColor release];
	[_otherSpaceColor release];

    [super dealloc];
}

- (FileSystemDoc*) document
{
    if ( _document == nil && _treeMapView != nil )
        _document = [MainWindowController documentForView: _treeMapView];

    return _document;
}

- (FSItem*) rootItem
{
    return [[self document] zoomedItem];
}

#pragma mark --------TreeMapView data source-----------------

- (id) treeMapView: (TreeMapView*) view child: (NSUInteger) index ofItem: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );
	
	if ( fsItem == [self rootItem]
		 && index >= [fsItem childCount] )
	{
		if ( ( index - [fsItem childCount] ) == 0 )
			return [[self document] showOtherSpace] ? _otherSpaceItem : _freeSpaceItem;
		else
			return _freeSpaceItem;
	}
	else
		return [fsItem childAtIndex: index];
}

- (BOOL) treeMapView: (TreeMapView*) view isNode: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );

    return ![fsItem isSpecialItem] && [[self document] itemIsNode: fsItem];
}

- (unsigned) treeMapView: (TreeMapView*) view numberOfChildrenOfItem: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );

    unsigned childCount = [fsItem childCount];
	
	//items representing other space and free space
	if ( fsItem == [self rootItem] )
	{
		FileSystemDoc *doc = [self document];
		if ( [doc showFreeSpace] )
			childCount ++;
		if ( [doc showOtherSpace] )
			childCount ++;
	}
	
	return childCount;
}

- (unsigned long long) treeMapView: (TreeMapView*) view weightByItem: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );

	unsigned long long size = [fsItem sizeValue];
	
	//add sizes of items representing other space and free space
	if ( fsItem == [self rootItem] )
	{
		FileSystemDoc *doc = [self document];
		if ( [doc showFreeSpace] )
			size += [_freeSpaceItem sizeValue];
		if ( [doc showOtherSpace] )
			size += [_otherSpaceItem sizeValue];
	}
	
    return size;
}

#pragma mark --------TreeMapView delegates-----------------

- (NSString*) treeMapView: (TreeMapView*) view getToolTipByItem: (id) item
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );

    return [fsItem displayName];
}

- (void) treeMapView: (TreeMapView*) view willDisplayItem: (id) item withRenderer: (TMVItem*) renderer
{
    FSItem *fsItem = ( item == nil ? [self rootItem] : item );
	
	NSColor *color = nil;
	
	switch ( [fsItem type] )
	{
		case FileFolderItem:
			color = [[[self document] fileTypeColors] colorForItem: fsItem];
			break;
		case FreeSpaceItem:
			if ( ![NSThread isMainThread] )
			{
				color = _freeSpaceColor;
				break;
			}
			// Resolve dynamic/catalog color to concrete RGB first — normalizeColor
			// queries -colorSpace, which throws on appearance-aware catalog colors.
			color = [[DIXPieChartView freeSpaceColor] colorUsingColorSpace: [NSColorSpace genericRGBColorSpace]];
			color = [TMVCushionRenderer normalizeColor: color];
			break;
		case OtherSpaceItem:
			if ( ![NSThread isMainThread] )
			{
				color = _otherSpaceColor;
				break;
			}
			color = [[DIXPieChartView otherSpaceColor] colorUsingColorSpace: [NSColorSpace genericRGBColorSpace]];
			color = [TMVCushionRenderer normalizeColor: color];
			break;
	}
	
	[renderer setCushionColor: color];
}

- (void) treeMapView: (TreeMapView*) view willShowMenuForEvent: (NSEvent*) event
{
    if ( [event type] == NSEventTypeRightMouseDown )
    {
        //right mouse click -> context menu
        //select the item hit by the click,
        //so the user gets feedback for which item the menu is shown 
        NSPoint point = [event locationInWindow];

        // no cell if the new picture is still being rendered
        TMVCellId cell = [_treeMapView cellIdByPoint: point inViewCoords: NO];
        if ( cell == nil )
            return;
		
		FSItem *fsItem = [_treeMapView itemByCellId: cell];

		if ( ![fsItem isSpecialItem] )
		{
			// A click on part of a multiple selection keeps it, so the menu acts on all of it.
			FileSystemDoc *document = [self document];
			if ( ![[document selectedItems] containsObject: fsItem] )
				[document setSelectedItem: fsItem];
		}
		
		[self onDocumentSelectionChanged];
    }
}

#pragma mark --------TreeMapView notifications-----------------

- (void)treeMapViewItemTouched: (NSNotification*) notification
{
    FSItem *fsItem = [[notification userInfo] objectForKey: TMVTouchedItem];

    if ( fsItem == nil )
    {
        [_fileNameTextField setStringValue: @""];
        [_fileSizeTextField setStringValue: @""];
    }
    else
    {
        NSString *displayName = [fsItem displayName];
		FileSizeFormatter *sizeFormatter = [[[FileSizeFormatter alloc] init] autorelease];
		NSString *size = [sizeFormatter stringForObjectValue: [fsItem size]];
		
		if ( ![fsItem isSpecialItem] )
		{
			displayName = [displayName stringByAppendingFormat: @" (%@)", [fsItem displayFolderName]];        			
			
			[_fileSizeTextField setStringValue: [NSString stringWithFormat: @"%@, %@", [fsItem kindName], size]];
		}
		else
		{
			[_fileSizeTextField setStringValue: @""];
			[_fileSizeTextField setStringValue: size];
		}
			
        [_fileNameTextField setStringValue: displayName];
    }
}

- (void) treeMapViewSelectionDidChange: (NSNotification*) notification
{
    NSEventModifierFlags modifiers = [(TreeMapView*)_treeMapView takeSelectionClickModifiers];
    FSItem *item = [(TreeMapView*)_treeMapView selectedItem];

    FileSystemDoc *doc = [self document];

    if ( modifiers != 0 )
    {
        // Command or Shift-click adds the item, or takes it out again. The treemap
        // has no order that would give a Shift-click a range to select.
        if ( item != nil && ![item isSpecialItem] )
        {
            NSMutableArray *items = [[[doc selectedItems] mutableCopy] autorelease];
            if ( [items containsObject: item] )
                [items removeObject: item];
            else
                [items addObject: item];

            [doc setSelectedItems: items primary: [items containsObject: item] ? item : [items lastObject]];
        }
        // the click may have moved the highlight to something that isn't selected
        [self onDocumentSelectionChanged];
        return;
    }

    //if we are notified about the selection change after we've set the selection by ourself
    //(e.g. in 'onDocumentSelectionChanged') we don't want to post any notification
    if ( ( [doc selectedItem] != item || [[doc selectedItems] count] > 1 )
		 && ![item isSpecialItem] )
    {
        [doc setSelectedItem: item];
    }
}

- (void) selectedItemsChanged: (NSNotification*) notification
{
    FileSystemDoc *doc = [self document];

    NSMutableSet *additionalItems = [NSMutableSet setWithArray: [doc selectedItems]];
    if ( [doc selectedItem] != nil )
        [additionalItems removeObject: [doc selectedItem]];

    [_treeMapView setAdditionalSelectedItems: additionalItems];
}

#pragma mark --------document notifications-----------------

- (void) itemsChanged: (NSNotification*) notification
{
	// While a background scan is publishing top-level subtrees, skip the
	// treemap rebuild — we'd otherwise re-layout the whole tree dozens of
	// times and the kind→color palette would drift as new kinds appear.
	// -scanFinished: rebuilds once when the scan completes.
	if ( [[self document] isScanInProgress] )
		return;

	[self rebuildSpaceItemsAndReload];
}

- (void) scanFinished: (NSNotification*) notification
{
	// Bypass the isScanInProgress check above (the flag flips to NO just
	// before this fires, but be explicit either way).
	[self rebuildSpaceItemsAndReload];
}

- (void) rebuildSpaceItemsAndReload
{
	[_treeMapView cancelBackgroundRender];

	//create new "free space" and "other space" items
	//(don't use [self rootItem] as we want the root, not the zoomed item)
	FSItem *rootItem =  [[self document] rootItem];

	[_otherSpaceItem release];
	_otherSpaceItem = [[FSItem alloc] initAsOtherSpaceItemForParent: rootItem];
	[_freeSpaceItem release];
	_freeSpaceItem = [[FSItem alloc] initAsFreeSpaceItemForParent: rootItem];

	// what the render on the other thread can't work out by itself
	[[self document] fileTypeColors];
	[_freeSpaceColor release];
	_freeSpaceColor = [[TMVCushionRenderer normalizeColor: [[DIXPieChartView freeSpaceColor] colorUsingColorSpace: [NSColorSpace genericRGBColorSpace]]] retain];
	[_otherSpaceColor release];
	_otherSpaceColor = [[TMVCushionRenderer normalizeColor: [[DIXPieChartView otherSpaceColor] colorUsingColorSpace: [NSColorSpace genericRGBColorSpace]]] retain];

    [_treeMapView reloadDataInBackground];
}

- (void) treeWillChange: (NSNotification*) notification
{
	[_treeMapView cancelBackgroundRender];
}

- (void) treeMapViewDidRender: (NSNotification*) notification
{
	[self onDocumentSelectionChanged];
	[self selectedItemsChanged: nil];
}

- (void) zoomedItemChanged: (NSNotification*) notification
{
	//just do a reload if animated zooming is turned off
	if ( ![[NSUserDefaults standardUserDefaults] boolForKey: AnimatedZooming] )
	{
		[self reloadData];
	}
	else
	{
		FSItem *oldZoomedItem = [[notification userInfo] objectForKey: OldItem];
		FSItem *newZoomedItem = [[notification userInfo] objectForKey: NewItem];
		NSAssert( newZoomedItem == [self rootItem], @"invalid new zoomed item" );
		
		//did we zoom in or out?
		BOOL didZoomIn = [newZoomedItem isDescendantOf: oldZoomedItem];
		
		if ( didZoomIn )
		{
			NSArray *itemPath = [newZoomedItem fsItemPathFromAncestor: oldZoomedItem];
			[_treeMapView reloadAndPerformZoomIntoItem: itemPath];
		}
		else
		{
			NSArray *itemPath = [oldZoomedItem fsItemPathFromAncestor: newZoomedItem];
			[_treeMapView reloadAndPerformZoomOutofItem: itemPath];
		}
	}
}

- (void) viewOptionChanged: (NSNotification*) notification
{
	NSString *theOption = [[notification userInfo] objectForKey:ChangedViewOption];
	
	if ( [theOption isEqualToString: ShowPackageContents]
		 || [theOption isEqualToString: ShowPhysicalFileSize]
		 || [theOption isEqualToString: IgnoreCreatorCode]
		 || [theOption isEqualToString: ShowOtherSpace]
		 || [theOption isEqualToString: ShowFreeSpace] )
	{
		[self reloadData];
		
		//restore selection
		[self onDocumentSelectionChanged];
	}
}

#pragma mark --------window notifications-----------------

- (void) windowWillClose: (NSNotification*) notification
{
	// we (the data source and delegate) go away with the window, but the view
	// may still be drawn once more while the window closes
	[_treeMapView detachDataSource];

	[[self document] removeObserver: self forKeyPath: DocKeySelectedItem];
	
    [[NSNotificationCenter defaultCenter] removeObserver: self];
	[[NSUserDefaultsController sharedUserDefaultsController] removeObserver: self forKeyPath: [@"values." stringByAppendingString: ShareKindColors]];
}

@end

@implementation TreeMapViewController(Private)

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(id)object change:(NSDictionary*)change context:(void*)context
{
	if ( context == ShareKindColors )
	{
		[_treeMapView invalidateCanvasCache];
		[_treeMapView setNeedsDisplay: YES];
	}
	else if ( object == [self document] )
	{
		if ( [keyPath isEqualToString: DocKeySelectedItem] )
			[self onDocumentSelectionChanged];
	}
}

- (void) onDocumentSelectionChanged
{
	FSItem *item = [[self document] selectedItem];
	
	if ( item == (FSItem*) [_treeMapView selectedItem] )
		return;

	if ( item == nil )
		[_treeMapView selectItemByCellId: nil];
	else
		[_treeMapView selectItemByPathToItem: [item fsItemPathFromAncestor: [self rootItem]]];
}

- (void) reloadData;
{
	[_treeMapView reloadData];
	[self onDocumentSelectionChanged];
	[self selectedItemsChanged: nil];
}

@end
