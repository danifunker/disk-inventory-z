#include <stdatomic.h>
//
//  TreeMapView.h
//  TreeMapView
//
//  Created by Tjark Derlien on Mon Sep 29 2003.
//  Copyright 2003 Tjark Derlien. All rights reserved.
//

#import "TreeMapView.h"
#import "NSBitmapImageRep-CreationExtensions.h"
#import "NSView-BackingCoordsHelpers.h"
#import "ZoomInfo.h"

NSString *TreeMapViewItemTouchedNotification = @"TreeMapViewItemTouched";
NSString *TreeMapViewSelectionDidChangedNotification = @"TreeMapViewSelectionDidChangeed";
NSString *TreeMapViewSelectionIsChangingNotification = @"TreeMapViewSelectionIsChanging";
NSString *TMVTouchedItem = @"TreeMapViewTouchedItem"; //key for touched item in userInfo of a TreeMapViewItemTouchedNotification

//================ interface TreeMapView(Private) ======================================================

@interface TreeMapView(Private)

- (void) drawInCache;
- (void) setSelectedRenderer: (TMVItem*) renderer;
- (void) setTouchedRenderer: (TMVItem*) renderer;
- (void) finishBackgroundRender: (TMVItem*) root bitmap: (NSBitmapImageRep*) bitmap generation: (unsigned) generation;
- (void) allocContentCache;
- (void) deallocContentCache;
- (TMVItem*) findTMVItemByPathToDataItem: (NSArray*) path;
- (void) performZoom: (ZoomInfo*) zoomInfo;

@end

NSString *TreeMapViewDidRenderNotification = @"TreeMapViewDidRender";

//================ implementation TreeMapView ======================================================

@implementation TreeMapView

- (id)initWithFrame:(NSRect)frameRect
{
    [super initWithFrame:frameRect];
	
    if ([[self superclass] instancesRespondToSelector:@selector(awakeFromNib)])
        [super awakeFromNib];

    //we have no overlapping views
    //[[self window] useOptimizedDrawing: YES];

    [self setPostsFrameChangedNotifications: YES];

	NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
	//we want to know if we were resized
    [nc addObserver: self
		   selector: @selector(viewFrameDidChangeNotification:)
			   name: NSViewFrameDidChangeNotification
			 object: self];
	
	//these 2 notifications are sent by our window when it gains or looses focus
    [nc addObserver: self
		   selector: @selector(windowDidResignKey:)
			   name: NSWindowDidResignKeyNotification
			 object: [self window]];	
    [nc addObserver: self
		   selector: @selector(windowDidBecomeKey:)
			   name: NSWindowDidBecomeKeyNotification
			 object: [self window]];
	
    return self;
}

- (void) awakeFromNib
{
    NSTrackingArea *trackingArea = [[[NSTrackingArea alloc] initWithRect: [self bounds]
                                                                 options: NSTrackingMouseMoved | NSTrackingInVisibleRect | NSTrackingActiveInActiveApp
                                                                   owner: self
                                                                userInfo: nil] autorelease];
    [self addTrackingArea:trackingArea];
    
    //we will defer the creation fo the renderers till "reloadData" is called explicitly
    //_rootItemRenderer = [[TMVItem alloc] initWithDataSource: dataSource delegate: delegate renderedItem: nil treeMapView: self];
}

- (void) dealloc
{
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    //remove ourself as observer for the NSViewFrameDidChangeNotification
    [nc removeObserver: self];

    //remove our delegate for all our notifications
    if ( delegate != nil )
        [nc removeObserver: delegate name:nil object:self];

    [_rootItemRenderer release];
    [self deallocContentCache]; 

    [_additionalSelectedRenderers release];
    [_additionalSelectedItems release];

    [_selectedRenderer release];
    [_touchedRenderer release];
    if ( _renderGroup != NULL )
        dispatch_release( _renderGroup );

    [super dealloc];
}

- (id) delegate
{
    return delegate;
}

- (void) setDelegate: (id) new_delegate
{
    NSParameterAssert( new_delegate != nil );
    
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    if ( delegate != nil )
        [nc removeObserver: delegate name:nil object:self];

    delegate = new_delegate;

    // register our delegate as observer for all our notifications
#define REGISTER_DELEGATE( method, notification ) \
    if ([delegate respondsToSelector:@selector(method:)]) \
        [nc addObserver: delegate selector: @selector(method:) \
               name: notification object:self]

    REGISTER_DELEGATE( treeMapViewSelectionDidChange,	TreeMapViewSelectionDidChangedNotification );
    REGISTER_DELEGATE( treeMapViewSelectionIsChanging,	TreeMapViewSelectionIsChangingNotification );
    REGISTER_DELEGATE( treeMapViewItemTouched,		TreeMapViewItemTouchedNotification );

#undef REGISTER_DELEGATE
}

- (void) detachDataSource
{
    [self cancelBackgroundRender];

    if ( delegate != nil )
        [[NSNotificationCenter defaultCenter] removeObserver: delegate name: nil object: self];

    // -setDataSource: and -setDelegate: don't take nil
    dataSource = nil;
    delegate = nil;
}

- (void) setDataSource: (id) new_dataSource
{
    dataSource = new_dataSource;

    //check that the data source implements all the required methods of category NSObject(TreeMapViewDataSource)
#define RAISE_EXCEPTION( method ) \
        [NSException raise:NSInternalInconsistencyException \
                    format:@"data source doesn't respond to '%@'", method]

    if ( ![ dataSource respondsToSelector:@selector(treeMapView: child: ofItem:) ] )
        RAISE_EXCEPTION( @"(id) treeMapView: (TreeMapView*) view child: (unsigned) index ofItem: (id) item" );
        
    if ( ![ dataSource respondsToSelector:@selector(treeMapView: isNode:) ] )
        RAISE_EXCEPTION( @"(BOOL) treeMapView: (TreeMapView*) view isNode: (id) item" );
    
    if ( ![ dataSource respondsToSelector:@selector(treeMapView: numberOfChildrenOfItem:) ] )
        RAISE_EXCEPTION( @"(unsigned) treeMapView: (TreeMapView*) view numberOfChildrenOfItem: (id) item" );
    
    if ( ![ dataSource respondsToSelector:@selector(treeMapView: weightByItem:) ] )
        RAISE_EXCEPTION( @"(unsigned long long) treeMapView: (TreeMapView*) view weightByItem: (id) item" );
    
#undef RAISE_EXCEPTION
}

- (void) drawRect: (NSRect) rect
{
    // detached: the window is closing and the data source may be gone already
    if ( dataSource == nil )
    {
        NSDrawWindowBackground( rect );
        return;
    }

    // a canceled render that no reload followed
    if ( _renderAbandoned && !_renderInProgress )
    {
        [self reloadData];

        // -reloadData dropped the selection frames; let the controller put
        // them back, as it does after a background render (not mid-draw)
        dispatch_async( dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName: TreeMapViewDidRenderNotification object: self];
        });
    }

    // the old picture stays up until the new one is ready
    if ( _renderInProgress )
    {
        if ( _cachedContent != nil )
        {
            NSImage *image = [_cachedContent suitableImageForView: self];
            NSSize imageSize = [image size];
            [image drawInRect: [self bounds]
                     fromRect: NSMakeRect( 0, 0, imageSize.width, imageSize.height )
                    operation: NSCompositingOperationCopy
                     fraction: 1
               respectFlipped: YES
                        hints: nil];
        }
        else
            NSDrawWindowBackground( rect );
        return;
    }

    // anything to draw?
    if ( _rootItemRenderer == nil || [dataSource treeMapView: self numberOfChildrenOfItem: nil] == 0 )
        return;
    
	//If the window is being resized, we just scale the image we have
    //and do not rebuild the tree map according to the new dimensions (would be too slow).
    if ( [self inLiveResize] )
    {
        if ( _cachedContent != nil )
        {
            // create temporay NSImage instance with the BitmapRep, so we can use NSImage's drawing function
            NSImage *image = [_cachedContent suitableImageForView: self];
            NSSize imageSize = [image size];
            
            // draw image slightly dimmed
            [image drawInRect: [self bounds]
                     fromRect: NSMakeRect( 0, 0, imageSize.width, imageSize.height )
                    operation: NSCompositingOperationCopy
                     fraction: 0.6/*requestedAlpha*/
               respectFlipped: YES
                        hints: nil];
        }
        else
            NSDrawWindowBackground( rect );
    }
    // are we currently zooming in or out?
	else if ( _zoomer != nil )
	{
		[_zoomer drawImage];
	}
    // "regular" drawing
    else
    {
        //if our size has changed, re-layout items
        NSRect viewBounds = [self bounds];
        // the tree map item renderers work in the coordinate system of the window's backing store
        viewBounds = [self convertRectToBackingRespectingFlipped: viewBounds];
        
        BOOL updateLayout = !NSEqualRects( viewBounds, [_rootItemRenderer rect] );
        if ( updateLayout )
        {
            [_rootItemRenderer calcLayout: viewBounds];
     
            [self deallocContentCache];
        }
        
        // this does nothing if the cached image already exists
        [self drawInCache];

        // create temporay NSImage instance with the BitmapRep, so we can use NSImage's drawing function
        NSImage *image = [_cachedContent suitableImageForView: self];
        
        [image drawInRect: rect
                 fromRect: rect
                operation: NSCompositingOperationCopy
                 fraction: 1/*requestedAlpha*/
           respectFlipped: YES
                    hints: nil];

        if ( _selectedRenderer != nil )
        {
            [_selectedRenderer drawHighlightFrame];
        }

        [_additionalSelectedRenderers makeObjectsPerformSelector: @selector(drawHighlightFrame)];
    }
}

// To opt-in for the OS X 10.7 focus ring drawing model, a view simply overrides the -drawFocusRingMask method
// to draw the shape whose outline should serve as the template for the focus ring ...
- (void)drawFocusRingMask
{
    NSRectFill([self bounds]);
}

// ... and -focusRingMaskBounds to return the bounding box of the entire element (expressed in the view's interior bounds coordinate space).
// For a view with a single item, that can be the entire view bounds
- (NSRect)focusRingMaskBounds
{
    return [self bounds];
}
	
- (void) mouseDown: (NSEvent*) theEvent
{
    if ( _renderInProgress )
        return;

    NSPoint point = [theEvent locationInWindow];
    point = [self convertPoint: point fromView: nil];
    point.y--;
    
    // the tree map item renderers work in the coordinate system of the window's backing store
    // so convert the point
    point = [self convertPointToBackingRespectingFlipped: point];

    //find the hitted item
    TMVItem* renderer = [_rootItemRenderer hitTest: point];

    // A click on the selected item still counts: with a multiple selection,
    // it narrows the selection down or takes the item out again.
    _selectionClickModifiers = [theEvent modifierFlags] & ( NSEventModifierFlagCommand | NSEventModifierFlagShift );
    [self setSelectedRenderer: renderer];

    //post notification
    [[NSNotificationCenter defaultCenter] postNotificationName: TreeMapViewSelectionDidChangedNotification object: self userInfo: nil];

    _selectionClickModifiers = 0;

    [self setNeedsDisplay: YES];
}

- (NSEventModifierFlags) takeSelectionClickModifiers
{
    NSEventModifierFlags modifiers = _selectionClickModifiers;
    _selectionClickModifiers = 0;
    return modifiers;
}

- (void) collectRenderersForAdditionalSelectedItems: (TMVItem*) renderer
{
    if ( [_additionalSelectedItems containsObject: [renderer item]] )
    {
        [_additionalSelectedRenderers addObject: renderer];
        return;
    }

    NSUInteger count = [renderer childCount];
    for ( NSUInteger i = 0; i < count; i++ )
        [self collectRenderersForAdditionalSelectedItems: [renderer childAtIndex: (unsigned) i]];
}

- (void) updateAdditionalSelectedRenderers
{
    [_additionalSelectedRenderers release];
    _additionalSelectedRenderers = nil;

    if ( [_additionalSelectedItems count] != 0 && _rootItemRenderer != nil )
    {
        _additionalSelectedRenderers = [[NSMutableArray alloc] init];
        [self collectRenderersForAdditionalSelectedItems: _rootItemRenderer];
    }
}

- (void) setAdditionalSelectedItems: (NSSet*) items
{
    [items retain];
    [_additionalSelectedItems release];
    _additionalSelectedItems = items;

    [self updateAdditionalSelectedRenderers];
    [self setNeedsDisplay: YES];
}

- (void)rightMouseDown:(NSEvent *)theEvent
{
	if ( [self acceptsFirstResponder]
		 && [[self window] firstResponder] != self )
	{
		[[self window] makeFirstResponder: self];
	}
	
	[super rightMouseDown: theEvent];
}

- (void) mouseMoved: (NSEvent *)theEvent
{
	//if we are not first responder, [super mouseMoved: theEvent] will call [[self window] mouseMoved: theEvent]
	if ( [[self window] firstResponder] == self )
		[super mouseMoved: theEvent];
    
    NSPoint point = [theEvent locationInWindow];
    point = [self convertPoint: point fromView: nil];
    point.y--;
    
    // the tree map item renderers work in the coordinate system of the window's backing store,
    // so convert the point coordinates
    NSPoint pointPixel = [self convertPointToBackingRespectingFlipped:point];

    //first test if the mouse is still in the same item
    if ( _touchedRenderer != nil && [_touchedRenderer hitTest: pointPixel] != nil )
        return;

    //the mouse is moved to a new item, so look for the new one
    TMVItem* renderer = [_rootItemRenderer hitTest: pointPixel];

    if ( renderer == _touchedRenderer )
    {
        NSAssert( renderer == nil, @"why this?" );
        return;
    }

    [self setTouchedRenderer: renderer];

    id touchedItem = (_touchedRenderer == nil) ? nil : [_touchedRenderer item];

    //set tooltip
    NSString *toolTip = nil;
    if ( touchedItem != nil && [delegate respondsToSelector: @selector(treeMapView: getToolTipByItem:)] )
        toolTip = [delegate treeMapView: self getToolTipByItem: touchedItem];

    [self setToolTip: toolTip];

    //post notification about the touched item
    NSDictionary *userInfo = (touchedItem == nil) ?
        [NSDictionary dictionary] : [NSDictionary dictionaryWithObject: touchedItem forKey: TMVTouchedItem];
    
    [[NSNotificationCenter defaultCenter] postNotificationName: TreeMapViewItemTouchedNotification object: self userInfo: userInfo];
}

- (NSMenu*) menuForEvent: (NSEvent*) event
{
    if ( [delegate respondsToSelector: @selector(treeMapView: willShowMenuForEvent:)] )
        [delegate treeMapView: self willShowMenuForEvent: event];

    return [super menuForEvent: event];
}


- (TMVCellId) cellIdByPoint: (NSPoint) point inViewCoords: (BOOL) viewCoords;
{
    if ( !viewCoords)
        point = [self convertPoint: point fromView: nil];

    // the tree map item renderers work in the coordinate system of the window's backing store,
    // so convert the point coordinates
    point = [self convertPointToBackingRespectingFlipped:point];

    return [_rootItemRenderer hitTest: point];
}

- (id) selectedItem
{
    return _selectedRenderer == nil ? nil : [_selectedRenderer item];
}

- (id) itemByCellId: (TMVCellId) cellId
{
    NSParameterAssert( cellId != nil );

    return [cellId item];
}

- (void) selectItemByCellId: (TMVCellId) cellId
{
    if ( cellId != _selectedRenderer )
    {
        [self setSelectedRenderer: cellId];

        //post notification
        [[NSNotificationCenter defaultCenter] postNotificationName: TreeMapViewSelectionDidChangedNotification object: self userInfo: nil];

        [self setNeedsDisplay: YES];
    }
}

- (void) selectItemByPathToItem: (NSArray*) path
{
    //path must at least contain one item (the root item)
	NSAssert( [path count] > 0, @"path must contain at least 1 component" );
    
	TMVItem *rendererToSelect = [self findTMVItemByPathToDataItem: path];

	if ( rendererToSelect != nil )
		[self selectItemByCellId: rendererToSelect];
	else if ( _selectedRenderer != nil )
	{
		// The item is too small to have a renderer, so there is nothing to
		// highlight. Its selection is still valid, so post no notification.
		[self setSelectedRenderer: nil];
		[self setNeedsDisplay: YES];
	}
}

- (NSRect) itemRectByCellId: (TMVCellId) cellId
{
	NSParameterAssert( cellId != nil );
	
    if ( cellId != nil )
        // the tree map item renderers work in the coordinate system of the window's backing store,
        // so convert the rect coordinates
        return [self convertRectFromBackingRespectingFlipped:[cellId rect]];
	else
		return NSZeroRect;
}

//rect in view coords; item is identified by path from root to item in question
- (NSRect) itemRectByPathToItem: (NSArray*) path
{
    //path must at least contain one item (the root item)
	NSAssert( [path count] > 0, @"path must contain at least 1 component" );
    
	TMVItem *renderer = [self findTMVItemByPathToDataItem: path];
	
	if ( renderer != nil )
        // the tree map item renderers work in the coordinate system of the window's backing store,
        // so convert the rect coordinates
        return [self convertRectFromBackingRespectingFlipped:[renderer rect]];
	else
		return NSZeroRect;
}

- (void) invalidateCanvasCache //just delete the cached view content
{
    [self cancelBackgroundRender];
    [self deallocContentCache];
}

- (CGFloat) backingScaleForLayout
{
    if ( [NSThread isMainThread] )
    {
        CGFloat scale = [self convertSizeToBacking: NSMakeSize( 1, 1 )].width;
        atomic_store( &_layoutScale, scale > 0 ? scale : 1 );
    }
    return atomic_load( &_layoutScale );
}

- (BOOL) backgroundRenderCancelled
{
    return atomic_load_explicit( &_renderCancelled, memory_order_relaxed );
}

- (void) setSelectedRenderer: (TMVItem*) renderer
{
    [renderer retain];
    [_selectedRenderer release];
    _selectedRenderer = renderer;
}

- (void) setTouchedRenderer: (TMVItem*) renderer
{
    [renderer retain];
    [_touchedRenderer release];
    _touchedRenderer = renderer;
}

- (void) cancelBackgroundRender
{
    if ( !_renderInProgress )
        return;

    atomic_store( &_renderCancelled, YES );
    dispatch_group_wait( _renderGroup, DISPATCH_TIME_FOREVER );
    atomic_store( &_renderCancelled, NO );

    _renderGeneration++;
    _renderInProgress = NO;
    _renderAbandoned = YES;
    [self setNeedsDisplay: YES];
}

- (void) reloadDataInBackground
{
    NSAssert( [NSThread isMainThread], @"call this on the main thread" );

    NSRect backingBounds = [self convertRectToBackingRespectingFlipped: [self bounds]];
    if ( [self zoomingInProgress] || NSIsEmptyRect( backingBounds ) )
    {
        [self reloadData];
        return;
    }

    [self cancelBackgroundRender];
    _renderAbandoned = NO;

    [self setSelectedRenderer: nil];
    [self setTouchedRenderer: nil];
    [_additionalSelectedRenderers release];
    _additionalSelectedRenderers = nil;
    [self removeAllToolTips];

    // These renderers point to items that may be gone already, so nothing
    // may reach them any more. Taking them away now also makes cell lookups
    // come up empty until the new ones are ready.
    TMVItem *oldRoot = _rootItemRenderer;
    _rootItemRenderer = nil;

    [self backingScaleForLayout];

    NSBitmapImageRep *bitmap = [[NSBitmapImageRep imageRepCompatibleWithView: self] retain];

    const unsigned generation = ++_renderGeneration;
    _renderInProgress = YES;

    if ( _renderGroup == NULL )
        _renderGroup = dispatch_group_create();

    dispatch_group_async( _renderGroup, dispatch_get_global_queue( QOS_CLASS_USER_INITIATED, 0 ), ^{
        @autoreleasepool
        {
            [oldRoot release];

            TMVItem *root = [[TMVItem alloc] initWithDataSource: dataSource
                                                       delegate: delegate
                                                   renderedItem: nil
                                                    treeMapView: self];
            [root calcLayout: backingBounds];
            [root drawCushionInBitmap: bitmap];

            if ( [self backgroundRenderCancelled] )
            {
                [root release];
                [bitmap release];
                return;
            }

            dispatch_async( dispatch_get_main_queue(), ^{
                [self finishBackgroundRender: root bitmap: bitmap generation: generation];
                [root release];
                [bitmap release];
            });
        }
    });
}

- (void) finishBackgroundRender: (TMVItem*) root bitmap: (NSBitmapImageRep*) bitmap generation: (unsigned) generation
{
    if ( generation != _renderGeneration || !_renderInProgress )
        return;

    _renderInProgress = NO;

    [_rootItemRenderer release];
    _rootItemRenderer = [root retain];

    [_cachedContent release];
    _cachedContent = [bitmap retain];

    [self addToolTipRect: [self bounds] owner: self userData: nil];
    [self setNeedsDisplay: YES];

    [[NSNotificationCenter defaultCenter] postNotificationName: TreeMapViewDidRenderNotification object: self];
}

- (void) reloadData
{
    NSAssert(![self zoomingInProgress], @"cannot reload tree map while zooming is in progress");

    [self cancelBackgroundRender];
    _renderAbandoned = NO;
    
    [self deallocContentCache];

    [self setSelectedRenderer: nil];
    [self setTouchedRenderer: nil];
    [_additionalSelectedRenderers release];
    _additionalSelectedRenderers = nil;

	if ( _rootItemRenderer == nil )
	{
		 _rootItemRenderer = [[TMVItem alloc] initWithDataSource: dataSource
														delegate: delegate
													renderedItem: nil
													 treeMapView: self];
	}
	else
		[_rootItemRenderer refreshWithItem: nil];

    [self removeAllToolTips];
    [self addToolTipRect: [self bounds] owner: self userData: nil];
    
    [self setNeedsDisplay: YES];
}

- (void) reloadAndPerformZoomIntoItem: (NSArray*) path
{
    NSAssert(![self zoomingInProgress], @"cannot reload tree map while zooming is in progress");

    [self cancelBackgroundRender];
    
    //path must at least contain one item (the root item)
	NSAssert( [path count] > 0, @"path must contain at least 1 component" );
	
	NSRect viewBounds = [self bounds];
    // the tree map item renderers work in the coordinate system of the window's backing store,
    // so convert the rect coordinates
    viewBounds = [self convertRectToBackingRespectingFlipped: viewBounds];

	//just reload if item to zoom in is too small
	TMVItem *renderer = [self findTMVItemByPathToDataItem: path];
	if ( renderer == nil
		 || NSEqualRects( viewBounds, [renderer rect] )
		 || NSWidth([renderer rect]) <= 4 || NSHeight([renderer rect]) <= 4 )
	{
		if ( renderer == nil )
			NSLog( @"item to zoom in wasn't found" );
		[self reloadData];
		return;
	}
	
	NSBitmapImageRep *oldImageRep = nil;
	if ( _cachedContent == nil )
	{
        oldImageRep = [NSBitmapImageRep imageRepCompatibleWithView: self];
		
		[_rootItemRenderer calcLayout: viewBounds];
		[_rootItemRenderer drawCushionInBitmap: oldImageRep];
	}
	else
        oldImageRep = [[_cachedContent retain] autorelease];
	
	NSRect zoomStartRect = [renderer rect]; 
	
	//before we animate the zooming, make sure the new content is loaded and rendered,
	//so the new content can be drawn immediately after the zooming has finished
	[self reloadData];
	[_rootItemRenderer calcLayout: viewBounds];
	[self deallocContentCache];
	[self drawInCache];
	
	//was set to YES in reloadData
	[self setNeedsDisplay: NO];
	
	_zoomer = [[ZoomInfo alloc] initWithImage: [oldImageRep suitableImageForView: self]
									 delegate: self
									 selector: @selector(performZoom:)];
	[_zoomer calculateZoomFromRect: zoomStartRect toRect: viewBounds];
}

- (void) reloadAndPerformZoomOutofItem: (NSArray*) path
{
    NSAssert(![self zoomingInProgress], @"cannot reload tree map while zooming is in progress");

    [self cancelBackgroundRender];
    
    //path must at least contain one item (the root item)
	NSAssert( [path count] > 0, @"path must contain at least 1 component" );
	
	NSRect viewBounds = [self bounds];
	
	//reload and render content
	[self reloadData];
	[_rootItemRenderer calcLayout: viewBounds];
	[self deallocContentCache];
	[self drawInCache];
	
	//do nothing if item to zoom in is too small
	TMVItem *renderer = [self findTMVItemByPathToDataItem: path];
	if ( renderer == nil
		 || NSEqualRects( viewBounds, [renderer rect] )
		 || NSWidth([renderer rect]) <= 4 || NSHeight([renderer rect]) <= 4 )
	{
		if ( renderer == nil )
			NSLog( @"item to zoom out wasn't found" );
		return;
	}
	
	//was set to YES in reloadData
	[self setNeedsDisplay: NO];
	
	_zoomer = [[ZoomInfo alloc] initWithImage: [_cachedContent suitableImageForView: self]
									 delegate: self
									 selector: @selector(performZoom:)];
	[_zoomer calculateZoomFromRect: viewBounds toRect: [renderer rect]];
}

- (BOOL) zoomingInProgress
{
    return _zoomer != nil;
}

- (NSString *) view: (NSView *) view stringForToolTip: (NSToolTipTag) tag point: (NSPoint) point userData: (void *) userData
{
	//tooltips don't work satisfyingly, so disable them
	return nil;
/*
	if ( delegate != nil && [delegate respondsToSelector: @selector(treeMapView: getToolTipByItem:)] )
    {
        TMVItem *childRenderer = [self cellIdByPoint: point inViewCoords: YES];

        return [delegate treeMapView: self getToolTipByItem: [childRenderer item]];
    }
    else
        return @"";
 */
}
- (void) viewDidEndLiveResize
{
    [self addToolTipRect: [self bounds] owner: self userData: nil];
    
    [self setNeedsDisplay: YES];
}

- (void) viewWillStartLiveResize
{
    [self removeAllToolTips];
}

- (void) viewFrameDidChangeNotification: (NSNotification*) notification
{
	if ( ![self inLiveResize] )
	{
	    [self removeAllToolTips];
		[self addToolTipRect: [self bounds] owner: self userData: nil];
	}
}

- (BOOL) isFlipped
{
    return YES;
}

- (BOOL) acceptsFirstResponder
{
    return YES;
}

//we're about to get the input focus, so invalidate the area of the focus rect
- (BOOL) becomeFirstResponder
{
	if ( ![super resignFirstResponder] )
		return NO;

	[self setKeyboardFocusRingNeedsDisplayInRect: [self visibleRect]];

	return YES;
}

//we're about to loose the input focus, so invalidate the area of the focus rect
- (BOOL) resignFirstResponder
{
	if ( ![super resignFirstResponder] )
		return NO;

	[self setKeyboardFocusRingNeedsDisplayInRect: [self visibleRect]];

	return YES;
}

//our window is no longer key, so invalidate the area of our focus rect
- (void) windowDidResignKey: (NSNotification *)aNotification
{
	if ( [[self window] firstResponder] == self )
		[self setKeyboardFocusRingNeedsDisplayInRect: [self visibleRect]];
}

//our window has become key, so invalidate the area of our focus rect
- (void) windowDidBecomeKey: (NSNotification *) aNotification
{
	if ( [[self window] firstResponder] == self )
		[self setKeyboardFocusRingNeedsDisplayInRect: [self visibleRect]];
}

- (BOOL) canBecomeKeyView
{
	return YES;
}

- (BOOL) isOpaque
{
    return YES;
}

// Is invoked when the view’s backing properties change. The default implementation does nothing.
- (void) viewDidChangeBackingProperties
{
    // just invalidate; our drawing function will detect the change and will reallocate the cache bitmap
    [self setNeedsDisplay: YES];
}

- (void) benchmarkLayoutCalculationWithImageSize: (NSSize) size count: (unsigned) count
{
	TMVItem *tmvItem = [[TMVItem alloc] initWithDataSource: dataSource delegate: delegate renderedItem: nil treeMapView: self];
	
	count /= 2;
	
	NSSize size2 = NSMakeSize( size.width * 2, size.height *2 );

	for ( ; count > 0; count-- )
	{
		[tmvItem calcLayout: NSMakeRect(0, 0, size.width, size.height)];
		[tmvItem calcLayout: NSMakeRect(0, 0, size2.width, size2.height)];
	}
	
	[tmvItem release];
}

- (void) benchmarkRenderingWithImageSize: (NSSize) size count: (unsigned) count
{
	//creates a Bitmap with 24 bit color depth and no alpha component							 
    NSBitmapImageRep *bitmap = [[ NSBitmapImageRep alloc]
								initRGBBitmapWithWidth: size.width height: size.height];
	
	TMVItem *tmvItem = [[TMVItem alloc] initWithDataSource: dataSource delegate: delegate renderedItem: nil treeMapView: self];
	[tmvItem calcLayout: NSMakeRect(0, 0, size.width, size.height)];
	
	for ( ; count > 0; count-- )
	{
		[tmvItem drawCushionInBitmap: bitmap];
	}
	
	[tmvItem release];
	[bitmap release];
}

@end

//================ implementation TreeMapView(Private) ======================================================

@implementation TreeMapView(Private)

- (void) drawInCache
{
    if ( _cachedContent != nil )
        return;

    [self allocContentCache];

	if ( _rootItemRenderer != NULL )
	{
		[_rootItemRenderer drawCushionInBitmap: _cachedContent];
	}
}

- (void) allocContentCache
{
    [_cachedContent release];

    _cachedContent = [[NSBitmapImageRep imageRepCompatibleWithView: self] retain];
}

- (void) deallocContentCache
{
    if ( _cachedContent != nil )
    {
        [_cachedContent release];
        _cachedContent = nil;
    }
}

- (TMVItem*) findTMVItemByPathToDataItem: (NSArray*) path
{
	if ( _rootItemRenderer == nil )
		return nil;
	
	NSAssert( [path count] > 0, @"path must contain at least 1 component" );
	
	TMVItem *parent = _rootItemRenderer;
	TMVItem *child = _rootItemRenderer;
	
	NSEnumerator *pathEnum = [path objectEnumerator];
	[pathEnum nextObject]; //we start with the second item, as the first corresponds to our root
	
	id dataItem;
	while( (dataItem = [pathEnum nextObject]) != nil )
	{
		NSEnumerator *childEnum = [parent childEnumerator];
		
		//find renderer displaying "dataItem"
		while ( (child = [childEnum nextObject]) != nil && [child item] != dataItem );
		
		if ( child == nil )
			return nil; //not found
		
		parent = child;
	}
	
	return child;
}
/*
- (void) onZoomTimer: (NSTimer*) timer
{
	NSAssert( timer == _zoomTimer, @"unknown timer" );
	NSAssert( [timer isValid], @"invalid timer" );
	
	ZoomInfo *zoomInfo = [_zoomTimer userInfo];
	
	[zoomInfo decrementStepCount];
	[zoomInfo calculateNewRect];
	
	[self display];
	
	if ( [zoomInfo zoomStepsLeft] <= 0 )
	{
		[_zoomTimer invalidate];
		[_zoomTimer release];
		_zoomTimer = nil;
		
		[self setNeedsDisplay: YES];
	}	
}
*/
- (void) performZoom: (ZoomInfo*) zoomInfo
{
	NSParameterAssert( _zoomer == zoomInfo );

	[self display];
		
	if ( [zoomInfo hasFinished] )
	{
		[_zoomer release];
		_zoomer = nil;
		
		[self setNeedsDisplay: YES];
	}
}

@end
