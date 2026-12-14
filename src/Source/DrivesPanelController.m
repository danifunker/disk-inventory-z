//
//  DrivesPanelController.m
//  Disk Inventory Z
//
//  Created by Tjark Derlien on 15.11.04.
//
//  Copyright (C) 2004 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.

//

#import "DrivesPanelController.h"
#import "DIXTableView+Sizing.h"
#import "DIXAboutButton.h"
#import "DIXSnapshotInfo.h"
#import "DIXVolumeKind.h"
#import "FileSizeFormatter.h"
#import "Preferences.h"

@interface DrivesPanelController (FilterSwitches)
- (void) installFilterSwitchesInWindow: (NSWindow*) window;
- (NSView*) labeledSwitchWithTitle: (NSString*) title defaultsKey: (NSString*) key;
- (void) filterSwitchToggled: (NSSwitch*) sender;
- (BOOL) shouldShowVolumeKind: (DIXVolumeKind) kind;
- (BOOL) replaceSelectFolderButtonUnderView: (NSView*) view;
- (void) installScanSettingsButtonInWindow: (NSWindow*) window;
- (NSButton*) findFolderButtonUnderView: (NSView*) view;
@end

// Popover content for the Volume Search Settings gear button. Three
// checkboxes bound to the scan-time defaults keys; a newly opened document
// copies these in -[NSMutableDictionary(DocumentPreferences) initWithDefaults].
@interface DIXVolumeSearchSettingsPopoverVC : NSViewController
@end

// Retains the nib's top-level objects, since the modern instance-method
// -loadNibNamed:owner:topLevelObjects: hands ownership to the caller (unlike
// the deprecated +loadNibNamed:owner: which leaked them).
@interface DrivesPanelController ()
{
	NSArray *_nibTopLevelObjects;
}
@end

// NSUserDefaults keys for the filter switches at the bottom of the panel.
NSString * const DIXShowNetworkDrivesKey   = @"DIXShowNetworkDrives";
NSString * const DIXShowExternalDevicesKey = @"DIXShowExternalDevices";
NSString * const DIXShowMountedImagesKey   = @"DIXShowMountedImages";
#import "VolumeNameTransformer.h"
#import "VolumeUsageTransformer.h"
#import "NSURL-Extensions.h"

//NTStringShare is a private class in the CocoaFoundation framework; but as it is not fully thread safe,
//we need to declare it here to be accessible (see [DrivesPanelController init])
@interface NTStringShare : NSObject
+ (NTStringShare*)sharedInstance;
@end

//============ interface DrivesPanelController(Private) ==========================================================

@interface DrivesPanelController(Private)

- (void) rebuildVolumesArray;
- (void) rebuildProgressIndicatorArray;
- (void) onVolumesChanged: (NSNotification*) notification;
- (void) resizePanelToFitVolumeRowsAnimated: (BOOL) animated;

@end


@implementation DrivesPanelController

+ (void) initialize
{
	// Register the filter defaults (everything on) before any instance method
	// runs. -init calls -rebuildVolumesArray, which reads these keys via
	// -shouldShowVolumeKind: to decide which volumes to list; registering them
	// here guarantees the volume list and the filter switches agree on first
	// launch (otherwise rebuild saw unregistered NO while the switches saw YES).
	if ( self == [DrivesPanelController class] )
	{
		[[NSUserDefaults standardUserDefaults] registerDefaults: @{
			// Default: show local drives only. Network Drives default is
			// OFF so the app doesn't trigger a network-access permission
			// prompt on every launch; External Devices and Mounted Images
			// default OFF so the initial disk list is unsurprising. The
			// user can opt in via the switches at the bottom of the panel.
			DIXShowNetworkDrivesKey:   @NO,
			DIXShowExternalDevicesKey: @NO,
			DIXShowMountedImagesKey:   @NO,
		}];
	}
}

+ (DrivesPanelController*) sharedController
{
	static DrivesPanelController *controller = nil;
	
	if ( controller == nil )
		controller = [[DrivesPanelController alloc] init];
	
	return controller;
}

- (id) init
{
	self = [super init];
    
    _maxVolumeSize = 0;

	//register volume transformers needed in the volume tableview (before Nib is loaded!)
	[NSValueTransformer setValueTransformer:[VolumeNameTransformer transformer] forName: @"volumeNameTransformer"];
	[NSValueTransformer setValueTransformer:[VolumeUsageTransformer transformer] forName: @"volumeUsageTransformer"];

    NSNotificationCenter *wsNotiCenter = [[NSWorkspace sharedWorkspace] notificationCenter];
    [wsNotiCenter addObserver: self
                     selector: @selector(onVolumesChanged:)
                         name: NSWorkspaceDidMountNotification
                       object: nil];
    
    [wsNotiCenter addObserver: self
                     selector: @selector(onVolumesChanged:)
                         name: NSWorkspaceDidUnmountNotification
                       object: nil];
    
    [wsNotiCenter addObserver: self
                     selector: @selector(onVolumesChanged:)
                         name: NSWorkspaceDidRenameVolumeNotification
                       object: nil];

	
	[self rebuildVolumesArray];
	
	//load Nib with volume panel
	NSArray *topLevelObjects = nil;
    if ( ![[NSBundle mainBundle] loadNibNamed: @"VolumesPanel" owner: self topLevelObjects: &topLevelObjects] )
	{
		[self release];
		self = nil;
	}
	else
	{
		_nibTopLevelObjects = [topLevelObjects retain];

		//open volume on double clicked (can't be configured in IB?)
		[_volumesTableView setDoubleAction: @selector(openVolume:)];
		
		//set FileSizeFormatter for the columns displaying sizes (capacity, free)
		FileSizeFormatter *sizeFormatter = [[[FileSizeFormatter alloc] init] autorelease];
		[[[_volumesTableView tableColumnWithIdentifier: @"totalSize"] dataCell] setFormatter: sizeFormatter];
		[[[_volumesTableView tableColumnWithIdentifier: @"freeBytes"] dataCell] setFormatter: sizeFormatter];

		//columns fill the panel width; size columns fixed, name column flexible.
		[_volumesTableView dixConfigureColumnsWithNumericIdentifiers: @[ @"totalSize", @"freeBytes" ]
		                                          flexibleIdentifier: nil  /*first column = volume name*/];

		// Top-right corner of the volumes panel: a small ⓘ button that opens
		// the standard About panel. The donation/nag panel was removed in
		// v1.5.0 so this is the user's primary entry point for project info.
		DIXInstallAboutButtonInWindow( _volumesPanel );

		// The xib doesn't ship a close button on the volumes panel — enable
		// it here so the close affordance matches what ⌘W / ⌘Q already do.
		[_volumesPanel setStyleMask: [_volumesPanel styleMask] | NSWindowStyleMaskClosable];

		// The panel is a nib top-level object we own via _nibTopLevelObjects.
		// NSWindow defaults to releasedWhenClosed = YES, so closing the panel
		// (allowed by windowShouldClose: once a document is open) would free
		// the window out from under our retained outlet — the next
		// -showPanel (e.g. "Choose Another Disk") would then message a freed
		// window and crash. Opt out so close just hides/orders-out.
		[_volumesPanel setReleasedWhenClosed: NO];

		// Closing the volumes panel when nothing has been opened yet would
		// otherwise leave the app running with no visible UI (the Dock icon
		// stays, but there's no window to bring back). Treat that case as
		// Quit. If a document is already open, closing the panel just hides
		// it as before.
		[_volumesPanel setDelegate: self];

		// Volumes table now renders up to three text lines (name, format,
		// snapshot summary) — the nib's 45pt rowHeight is short by ~15pt.
		[_volumesTableView setRowHeight: 60];

		// Filter row below the table. Defaults are registered in +initialize
		// (local drives only) so the volume list and these switches stay
		// consistent on first launch.
		[self installFilterSwitchesInWindow: _volumesPanel];

		// Replace the "Select Folder: [...]" ellipsis button (xib title "...")
		// with a folder SF Symbol so the affordance reads as a file picker
		// instead of a generic overflow button. The button isn't a direct
		// child of contentView, so we recurse.
		[self replaceSelectFolderButtonUnderView: [_volumesPanel contentView]];

		// "Scan Settings" button in the bottom row, between the folder picker
		// and the Open Volume button. Opens the scan-options popover (applied
		// to the next opened volume/folder).
		[self installScanSettingsButtonInWindow: _volumesPanel];

		// Snapshot the natural frame (nib + installed switches) so we can
		// restore it every time the panel is re-shown. Without this, AppKit
		// state restoration / sibling window resizes can leave the panel
		// stretched to whatever size a doc window had last.
		_naturalFrame = [_volumesPanel frame];
	}

	[_volumesPanel makeFirstResponder: _volumesTableView];

	return self;
}

- (void) dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver: self];

    [_volumes release];
	[_progressIndicators release];
	[_nibTopLevelObjects release];
	[_searchSettingsPopover release];

    [super dealloc];
}

- (NSArray*) volumes
{
	return _volumes;
}

- (IBAction)openVolume:(id)sender
{
	NSIndexSet *selectedIndexes = [_volumesTableView selectedRowIndexes];
	NSUInteger index = [selectedIndexes firstIndex];
	
	//open volume in each of the selected rows
    while (index != NSNotFound)
    {
		NSURL *volume = [[_volumes objectAtIndex: index] objectForKey: @"volume"];
        if ( [volume stillExists] )
        {
            NSString *path = [volume path];
            
            //defer it till the next loop cycle (otherwise the "Open Volume" button stays in "pressed" mode during the loading)
            [[NSRunLoop currentRunLoop] performSelector: @selector(openDocumentWithContentsOfFile:)
                                                 target: [NSDocumentController sharedDocumentController]
                                               argument: path
                                                  order: 1
                                                  modes: [NSArray arrayWithObject: NSDefaultRunLoopMode]];
        }
        
        index = [selectedIndexes indexGreaterThanIndex: index];
    }
    // Note: we intentionally do NOT hide _volumesPanel here. The scan
    // may fail or be cancelled; hiding now would leave the user with no
    // visible window after a cancel. MyDocumentController hides the
    // panel only after a document is successfully added (which means
    // the scan completed and a doc window is about to be shown).
}

- (BOOL) panelIsVisible
{
	return [[self panel] isVisible];
}

- (void) showPanel
{
	// Always restore the natural (post-nib + filter-strip) size so the panel
	// doesn't pick up the larger frame of a doc window that just closed.
	if ( !NSEqualSizes(_naturalFrame.size, NSZeroSize) )
	{
		NSRect cur = [_volumesPanel frame];
		// Keep the current top-left position; just resize.
		NSRect tgt = _naturalFrame;
		tgt.origin.x = cur.origin.x;
		tgt.origin.y = NSMaxY(cur) - tgt.size.height;
		[_volumesPanel setFrame: tgt display: NO];
	}

	// Fit the panel to the current number of volume rows (the count can
	// differ from when _naturalFrame was last snapshotted — drives mounted
	// or unmounted, filter switches toggled). No animation: the window is
	// appearing, so a resize animation would look like a glitch.
	[self resizePanelToFitVolumeRowsAnimated: NO];

	// The nib's autosaved frame ("DrivesPlanel") brings back wherever the panel
	// ended up last time, and the resizes above grow it downwards from there,
	// so it drifts. Center it on the first show of each launch, once it has its
	// final size; later shows (Choose Another Disk) keep where the user put it.
	if ( !_didCenterPanel )
	{
		[_volumesPanel center];
		_didCenterPanel = YES;
	}

	[[self panel] orderFront: nil];
}

- (NSWindow*) panel
{
	return _volumesPanel;
}

#pragma mark --------NSWindowDelegate-----------------

// If the user closes the volumes panel before any document has been opened,
// there is no remaining window to interact with — quit the app instead of
// leaving a phantom process with only a Dock icon. If a document is open,
// fall through to the default behavior (hide the panel).
- (BOOL) windowShouldClose: (NSWindow*) sender
{
	if ( sender != _volumesPanel )
		return YES;

	if ( [[[NSDocumentController sharedDocumentController] documents] count] == 0 )
	{
		[NSApp terminate: nil];
		return NO;
	}
	return YES;
}

#pragma mark --------filter switches (programmatically injected)-----------

// Build a small row of NSSwitch + NSTextField pairs positioned just *above*
// the existing "Select Folder / Open Volume" row, in the gap between that row
// and the volumes table. The window is grown to make room and the scroll view
// (heightSizable) is slid up by the same amount so the new strip lives in the
// freed space rather than overlapping the original controls.
- (BOOL) replaceSelectFolderButtonUnderView: (NSView*) view
{
	for ( NSView *sub in [view subviews] )
	{
		if ( [sub isKindOfClass: [NSButton class]] )
		{
			NSButton *btn = (NSButton*)sub;
			BOOL matchesAction = [btn action] == @selector(openDocument:);
			BOOL matchesTitle  = [[btn title] isEqualToString: @"..."]
			                  || [[btn title] isEqualToString: @"…"];
			if ( matchesAction || matchesTitle )
			{
				NSImage *folder = [NSImage imageWithSystemSymbolName: @"folder"
				                            accessibilityDescription: NSLocalizedString(@"Select Folder", @"")];
				[btn setTitle: @""];
				[btn setImage: folder];
				[btn setImagePosition: NSImageOnly];
				[btn setToolTip: NSLocalizedString(@"Select a folder to scan", @"")];

				// The nib positions the ellipsis button below the center of the box.
				NSRect frame = [btn frame];
				frame.origin.y = NSMidY([view bounds]) - NSHeight(frame) / 2;
				[btn setFrameOrigin: frame.origin];
				return YES;
			}
		}
		if ( [self replaceSelectFolderButtonUnderView: sub] )
			return YES;
	}
	return NO;
}

- (NSButton*) findFolderButtonUnderView: (NSView*) view
{
	for ( NSView *sub in [view subviews] )
	{
		if ( [sub isKindOfClass: [NSButton class]]
		     && [(NSButton*)sub action] == @selector(openDocument:) )
			return (NSButton*)sub;
		NSButton *found = [self findFolderButtonUnderView: sub];
		if ( found != nil )
			return found;
	}
	return nil;
}

- (void) installScanSettingsButtonInWindow: (NSWindow*) window
{
	NSView *content = [window contentView];
	if ( content == nil || _openVolumeButton == nil )
		return;

	// The folder picker sits inside a box whose width varies by localization.
	NSView *folderGroup = [self findFolderButtonUnderView: content];
	while ( folderGroup != nil && [folderGroup superview] != content )
		folderGroup = [folderGroup superview];
	if ( folderGroup == nil )
		return;

	NSButton *btn = [[NSButton alloc] initWithFrame: NSZeroRect];
	[btn setBezelStyle: NSBezelStyleRounded];
	[btn setControlSize: NSControlSizeRegular];
	[btn setTitle: NSLocalizedString(@"Scan Settings", @"")];
	[btn setImage: [NSImage imageWithSystemSymbolName: @"gearshape"
	                         accessibilityDescription: NSLocalizedString(@"Scan Settings", @"")]];
	[btn setImagePosition: NSImageLeading];
	[btn setFont: [NSFont systemFontOfSize: [NSFont systemFontSize]]];
	[btn setTarget: self];
	[btn setAction: @selector(showScanSettings:)];
	[btn setToolTip: NSLocalizedString(@"Settings applied when you open a volume or folder", @"")];
	[btn setTranslatesAutoresizingMaskIntoConstraints: NO];
	[btn setContentCompressionResistancePriority: NSLayoutPriorityRequired
	                             forOrientation: NSLayoutConstraintOrientationHorizontal];
	[content addSubview: btn];

	// The panel can grow during its first layout. Keep the gaps equal as it resizes.
	NSLayoutDimension *leadingGap = [[folderGroup trailingAnchor] anchorWithOffsetToAnchor: [btn leadingAnchor]];
	NSLayoutDimension *trailingGap = [[btn trailingAnchor] anchorWithOffsetToAnchor: [_openVolumeButton leadingAnchor]];
	[NSLayoutConstraint activateConstraints: @[
		[leadingGap constraintEqualToAnchor: trailingGap],
		[leadingGap constraintGreaterThanOrEqualToConstant: 8],
		[[btn centerYAnchor] constraintEqualToAnchor: [_openVolumeButton centerYAnchor]],
	]];
	[btn release];
}

- (IBAction) showScanSettings: (id) sender
{
	if ( _searchSettingsPopover == nil )
	{
		_searchSettingsPopover = [[NSPopover alloc] init];
		[_searchSettingsPopover setBehavior: NSPopoverBehaviorTransient];
		[_searchSettingsPopover setContentViewController:
			[[[DIXVolumeSearchSettingsPopoverVC alloc] init] autorelease]];
	}

	NSView *anchor = [sender isKindOfClass: [NSView class]] ? (NSView*)sender : nil;
	if ( anchor == nil )
		return;

	[_searchSettingsPopover showRelativeToRect: [anchor bounds]
	                                    ofView: anchor
	                             preferredEdge: NSRectEdgeMaxY];
}

- (void) installFilterSwitchesInWindow: (NSWindow*) window
{
	NSView *content = [window contentView];
	if ( content == nil )
		return;

	const CGFloat stripVisualHeight = 28;   // visible height of the switch row
	const CGFloat gapAboveBottomRow = 10;   // distance below strip
	const CGFloat gapBelowTable     = 14;   // distance above strip
	const CGFloat addedHeight       = stripVisualHeight + gapAboveBottomRow + gapBelowTable;

	// 1. Grow the window. Keep the title bar at the same screen position by
	//    also moving origin.y down. autoresizing then enlarges the scroll view.
	NSRect frame = [window frame];
	frame.origin.y    -= addedHeight;
	frame.size.height += addedHeight;
	[window setFrame: frame display: NO];

	// 2. The scroll view (heightSizable) just absorbed the extra height — slide
	//    it back up so the gap opens *between* the table and the bottom row,
	//    not at the very bottom (where the existing controls live).
	NSScrollView *tableScroller = nil;
	for ( NSView *v in [content subviews] )
		if ( [v isKindOfClass: [NSScrollView class]] )
			{ tableScroller = (NSScrollView*) v; break; }

	if ( tableScroller != nil )
	{
		NSRect tf = [tableScroller frame];
		tf.origin.y    += addedHeight;
		tf.size.height -= addedHeight;
		[tableScroller setFrame: tf];
	}

	// 3. Find the top edge of the existing bottom row (the highest maxY of
	//    any non-scroll subview in the lower half of the content). Place the
	//    strip gapAboveBottomRow above that.
	CGFloat bottomRowTopY = 0;
	for ( NSView *v in [content subviews] )
	{
		if ( v == tableScroller ) continue;
		CGFloat maxY = NSMaxY([v frame]);
		if ( maxY > bottomRowTopY && maxY < NSMidY([content bounds]) )
			bottomRowTopY = maxY;
	}
	CGFloat stripY = bottomRowTopY + gapAboveBottomRow;

	// 4. Build a horizontal stack of (switch, label) pairs.
	NSStackView *strip = [[NSStackView alloc] initWithFrame:
		NSMakeRect( 16, stripY, [content bounds].size.width - 32, stripVisualHeight )];
	[strip setOrientation: NSUserInterfaceLayoutOrientationHorizontal];
	[strip setDistribution: NSStackViewDistributionFillEqually];
	[strip setAlignment: NSLayoutAttributeCenterY];
	[strip setSpacing: 16];
	[strip setAutoresizingMask: NSViewWidthSizable | NSViewMaxYMargin];

	NSArray<NSString*> *titles = @[
		NSLocalizedString(@"Show External Devices", @""),
		NSLocalizedString(@"Show Mounted Images",   @""),
		NSLocalizedString(@"Show Network Drives",   @""),
	];
	NSArray<NSString*> *keys = @[
		DIXShowExternalDevicesKey,
		DIXShowMountedImagesKey,
		DIXShowNetworkDrivesKey,
	];
	for ( NSUInteger i = 0; i < [titles count]; i++ )
		[strip addArrangedSubview: [self labeledSwitchWithTitle: titles[i]
													defaultsKey: keys[i]]];

	[content addSubview: strip];
	[strip release];
}

- (NSView*) labeledSwitchWithTitle: (NSString*) title
					   defaultsKey: (NSString*) key
{
	NSSwitch *sw = [[[NSSwitch alloc] initWithFrame: NSMakeRect(0,0,40,22)] autorelease];
	[sw setState: [[NSUserDefaults standardUserDefaults] boolForKey: key]
			? NSControlStateValueOn : NSControlStateValueOff];
	[sw setTarget: self];
	[sw setAction: @selector(filterSwitchToggled:)];
	[sw setIdentifier: key];

	NSTextField *label = [NSTextField labelWithString: title];
	[label setLineBreakMode: NSLineBreakByTruncatingTail];
	[label setFont: [NSFont systemFontOfSize: [NSFont smallSystemFontSize]]];

	NSStackView *row = [[[NSStackView alloc] initWithFrame: NSZeroRect] autorelease];
	[row setOrientation: NSUserInterfaceLayoutOrientationHorizontal];
	[row setAlignment: NSLayoutAttributeCenterY];
	[row setSpacing: 8];
	[row addArrangedSubview: sw];
	[row addArrangedSubview: label];
	return row;
}

- (void) filterSwitchToggled: (NSSwitch*) sender
{
	NSString *key = [sender identifier];
	if ( key == nil )
		return;
	[[NSUserDefaults standardUserDefaults] setBool: ([sender state] == NSControlStateValueOn)
											forKey: key];

	[self rebuildVolumesArray];
	[self resizePanelToFitVolumeRowsAnimated: YES];
}

// Resize the panel so the table shows every volume row without scrolling.
// Keep the top edge of the panel anchored so the title bar doesn't jump.
- (void) resizePanelToFitVolumeRowsAnimated: (BOOL) animated
{
	NSScrollView *scroller = [_volumesTableView enclosingScrollView];
	if ( scroller == nil || _volumesPanel == nil )
		return;

	NSUInteger rows = [_volumesTableView numberOfRows];
	CGFloat rowH  = [_volumesTableView rowHeight];
	CGFloat hdrH  = ( [_volumesTableView headerView] != nil )
	                ? NSHeight([[_volumesTableView headerView] frame])
	                : 0;
	CGFloat intra = [_volumesTableView intercellSpacing].height;

	// Desired scroll view content height = all rows + header + spacing, plus
	// a few points of slack so the last row never sits flush against the
	// bottom and triggers a vertical scroller.
	const CGFloat kBottomPadding = 6;
	CGFloat desiredContent = (rows * rowH) + (rows > 0 ? (rows - 1) * intra : 0) + hdrH + kBottomPadding;
	CGFloat currentContent = NSHeight([scroller frame]);
	CGFloat delta = desiredContent - currentContent;
	if ( fabs(delta) < 1 )
		return;

	NSRect pf = [_volumesPanel frame];
	NSRect target = pf;
	target.size.height += delta;
	// Keep top edge fixed → origin.y moves down by delta.
	target.origin.y -= delta;

	// Clamp so the panel stays on-screen and respects content min size.
	NSScreen *screen = [_volumesPanel screen] ?: [NSScreen mainScreen];
	NSRect vis = [screen visibleFrame];
	if ( target.size.height > NSHeight(vis) )
	{
		// Don't grow past the screen — let the scroll view take over.
		target.size.height = NSHeight(vis);
		target.origin.y = NSMaxY(pf) - target.size.height;
	}
	if ( target.origin.y < NSMinY(vis) )
		target.origin.y = NSMinY(vis);

	[_volumesPanel setFrame: target display: YES animate: animated];

	// Update the snapshot so a subsequent close → reopen lands at this size.
	_naturalFrame = target;
}

// YES if a given volume kind should be shown given the current switch state.
- (BOOL) shouldShowVolumeKind: (DIXVolumeKind) kind
{
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	switch ( kind )
	{
		case DIXVolumeKindInternal:  return YES;  // always shown
		case DIXVolumeKindNetwork:   return [defaults boolForKey: DIXShowNetworkDrivesKey];
		case DIXVolumeKindExternal:  return [defaults boolForKey: DIXShowExternalDevicesKey];
		case DIXVolumeKindDiskImage: return [defaults boolForKey: DIXShowMountedImagesKey];
	}
	return YES;
}

@end

//============ implementation DrivesPanelController(Private) ==========================================================

@implementation DrivesPanelController(Private)

//fill array "_volumes" with mounted volumes and their images
- (void) rebuildVolumesArray
{
    // Re-entry guard. -[NSTask waitUntilExit] (and other paths that pump
    // CFRunLoopRunSpecific from inside this method) can deliver another
    // NSWorkspace volume-mount notification synchronously, which would
    // re-enter this method while we are mid-mutation on _volumes and
    // _progressIndicators. The result is a torn state where the table
    // view's row count and _progressIndicators count disagree, and the
    // next draw cycle crashes with NSRangeException inside
    // -tableView:willDisplayCell:forTableColumn:row:.
    // If a reentrant call lands, queue a follow-up rebuild on the main
    // runloop and bail so the outer call can complete cleanly.
    static BOOL inRebuild = NO;
    if ( inRebuild )
    {
        dispatch_async(dispatch_get_main_queue(), ^{ [self rebuildVolumesArray]; });
        return;
    }
    inRebuild = YES;

    _maxVolumeSize = 0;

    NSArray *volProps = [NSArray arrayWithObjects:NSURLLocalizedNameKey
                                                , NSURLVolumeTotalCapacityKey
                                                , NSURLVolumeAvailableCapacityKey
                                                , NSURLVolumeSupportsVolumeSizesKey
                                                , NSURLVolumeLocalizedFormatDescriptionKey
                                                , nil];
    
    NSArray<NSURL *> *vols = [[NSFileManager defaultManager] mountedVolumeURLsIncludingResourceValuesForKeys: volProps
                                                                                                     options: NSVolumeEnumerationSkipHiddenVolumes];
    
    [self willChangeValueForKey: @"volumes"];
    
    NS_DURING
    [_volumes release];
    _volumes = [[NSMutableArray alloc] initWithCapacity: [vols count]];
    
    for ( NSURL *volumeURL in vols )
    {
        [volumeURL cacheResourcesInArray: volProps];

        // Drop volumes the user has filtered out.
        if ( ![self shouldShowVolumeKind: DIXClassifyVolume(volumeURL)] )
            continue;

        // Refresh the cached snapshot info for this volume so the name
        // transformer can show "N snapshots (~size)" without spawning a task
        // on every cell redraw.
        DIXRefreshSnapshotInfoForVolume(volumeURL);

        //put NSURL object for key "volume" in the entry dictionary
        NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithObject: volumeURL forKey: @"volume"];
        
        //put volume icon for key "image" in the entry dictionary
        NSImage *volImage = [volumeURL icon];
        [volImage setSize: NSMakeSize(32,32)];
        
        [entry setObject: ( volImage == nil ? (id)[NSNull null] : volImage )
                  forKey: @"image"];
        
        [_volumes addObject: entry];
        
        if ( [[volumeURL volumeTotalCapacity] unsignedLongLongValue] > _maxVolumeSize)
            _maxVolumeSize = [[volumeURL volumeTotalCapacity] unsignedLongLongValue];
    }
    NS_HANDLER
    NS_ENDHANDLER
    
    [self rebuildProgressIndicatorArray];

    [self didChangeValueForKey: @"volumes"];

    // On first build, seed the selection to the first visible volume so the
    // user can press Return / double-click immediately without first having
    // to click a row. Subsequent rebuilds (e.g. mount/unmount) preserve the
    // current selection.
    if ( !_didSeedInitialSelection && [_volumes count] > 0 )
    {
        [_volumesTableView selectRowIndexes: [NSIndexSet indexSetWithIndex: 0]
                       byExtendingSelection: NO];
        _didSeedInitialSelection = YES;
    }

    inRebuild = NO;
}

//keeps array of progress indicators (for graphical usage display) in sync with volumes array
- (void) rebuildProgressIndicatorArray
{
	if ( _progressIndicators == nil )
		_progressIndicators = [[NSMutableArray alloc] initWithCapacity: [_volumes count]];
	
	unsigned i;
	for ( i = 0; i < [_volumes count]; i++ )
	{
		NSProgressIndicator *progrInd = nil;
		if ( i >= [_progressIndicators count] )
		{
			progrInd = [[[NSProgressIndicator alloc] init] autorelease];
			[progrInd setStyle: NSProgressIndicatorStyleBar];
			[progrInd setIndeterminate: NO];
			
			[_progressIndicators addObject: progrInd];
		}
		else
			//reuse existing progress indicator
			progrInd = [_progressIndicators objectAtIndex: i];
		
		NSURL *vol = [[_volumes objectAtIndex: i] objectForKey : @"volume"];
        
        if ( [vol getCachedBoolValue: NSURLVolumeSupportsVolumeSizesKey] )
        {
            double totalBytes = [[vol volumeTotalCapacity] doubleValue];
            double freeBytes = [[vol volumeAvailableCapacity] doubleValue];

            [progrInd setMinValue: 0];
            [progrInd setMaxValue: totalBytes];
            [progrInd setDoubleValue: (totalBytes - freeBytes)];
        }
        else
        {
            [progrInd setMinValue: 0];
            [progrInd setMaxValue: 0];
            [progrInd setDoubleValue: 0];
        }
	}
	
	while ( [_progressIndicators count] > [_volumes count] )
	{
		[[_progressIndicators lastObject] removeFromSuperviewWithoutNeedingDisplay];
		[_progressIndicators removeLastObject];
	}
}

#pragma mark --------NTVolumeMgr notifications-----------------

- (void) onVolumesChanged: (NSNotification*) notification
{
    [self rebuildVolumesArray];
}

#pragma mark --------NSTableView notifications-----------------

- (void) tableViewSelectionDidChange: (NSNotification*) notification
{
}

#pragma mark --------NSTableView delegates-----------------

- (void) tableView:(NSTableView *) tableView willDisplayCell:(id) cell forTableColumn:(NSTableColumn *) tableColumn row:(int) row
{
	if ( [[tableColumn identifier] isEqualToString: @"usagePercent"] )
	{
		NSProgressIndicator *progrInd = [_progressIndicators objectAtIndex: row];
		
		//add progress indicator as subview of table view
		if ( [progrInd superview] != tableView )
			[tableView addSubview: progrInd];
		
		int colIndex = [tableView columnWithIdentifier: [tableColumn identifier]];
		NSRect cellRect = [tableView frameOfCellAtColumn: colIndex row: row];
		
		const float progrIndThickness = 18; //was NSProgressIndicatorPreferredLargeThickness (deprecated); keep exact geometry
		const float extraSpace = 16; //space before and after progress indicator (relative to left and right side of cell)
		
		//center it vertically in cell
		NSAssert( NSHeight(cellRect) > progrIndThickness, @"rows need to be higher than progress indicator thickness" );
		cellRect.origin.y += (NSHeight(cellRect) - progrIndThickness) / 2;
		cellRect.size.height = progrIndThickness;

		//add space before and after
		cellRect.origin.x += extraSpace;
		cellRect.size.width -= 2*extraSpace;
        
        NSURL *volURL = [[_volumes objectAtIndex: row] objectForKey : @"volume"];
        if ( [volURL getCachedBoolValue: NSURLVolumeSupportsVolumeSizesKey] )
        {
            double fraction = [[volURL cachedVolumeTotalCapacity] doubleValue] / (double)_maxVolumeSize;
            // each volume should at least be shown as 20% of the available space as it would be shown as too narrow (or not at all) otherwise
            cellRect.size.width *= fmax(fraction, 0.2);
        }
        else
            cellRect.size.width = 0; //no size information available; hide progress indicator
        
		[progrInd setFrame: cellRect];
		[progrInd stopAnimation: nil];
	}
}



@end

#pragma mark -----------------DIXVolumeSearchSettingsPopoverVC-----------------

@implementation DIXVolumeSearchSettingsPopoverVC

- (NSView*) makeRowWithTitle: (NSString*) title
                 defaultsKey: (NSString*) key
                 description: (NSString*) desc
{
	NSView *row = [[[NSView alloc] initWithFrame: NSZeroRect] autorelease];
	[row setTranslatesAutoresizingMaskIntoConstraints: NO];

	NSButton *check = [NSButton checkboxWithTitle: title target: nil action: NULL];
	[check setTranslatesAutoresizingMaskIntoConstraints: NO];
	[check bind: NSValueBinding
	   toObject: [NSUserDefaultsController sharedUserDefaultsController]
	withKeyPath: [@"values." stringByAppendingString: key]
	    options: nil];
	[row addSubview: check];

	NSArray *constraints = @[
		[[check topAnchor] constraintEqualToAnchor: [row topAnchor]],
		[[check leadingAnchor] constraintEqualToAnchor: [row leadingAnchor]],
		[[check trailingAnchor] constraintLessThanOrEqualToAnchor: [row trailingAnchor]],
	];

	if ( [desc length] > 0 )
	{
		NSTextField *descLabel = [NSTextField wrappingLabelWithString: desc];
		[descLabel setFont: [NSFont systemFontOfSize: [NSFont smallSystemFontSize]]];
		[descLabel setTextColor: [NSColor secondaryLabelColor]];
		[descLabel setTranslatesAutoresizingMaskIntoConstraints: NO];
		[row addSubview: descLabel];

		constraints = [constraints arrayByAddingObjectsFromArray: @[
			[[descLabel topAnchor] constraintEqualToAnchor: [check bottomAnchor] constant: 2],
			[[descLabel leadingAnchor] constraintEqualToAnchor: [check leadingAnchor] constant: 18],
			[[descLabel trailingAnchor] constraintEqualToAnchor: [row trailingAnchor]],
			[[descLabel bottomAnchor] constraintEqualToAnchor: [row bottomAnchor]],
		]];
	}
	else
	{
		constraints = [constraints arrayByAddingObject:
			[[check bottomAnchor] constraintEqualToAnchor: [row bottomAnchor]]];
	}

	[NSLayoutConstraint activateConstraints: constraints];
	return row;
}

- (void) loadView
{
	NSView *root = [[[NSView alloc] initWithFrame: NSMakeRect(0, 0, 380, 240)] autorelease];
	[self setView: root];

	NSStackView *stack = [[[NSStackView alloc] initWithFrame: NSZeroRect] autorelease];
	[stack setOrientation: NSUserInterfaceLayoutOrientationVertical];
	[stack setAlignment: NSLayoutAttributeLeading];
	[stack setSpacing: 14];
	[stack setEdgeInsets: NSEdgeInsetsMake(16, 16, 16, 16)];
	[stack setTranslatesAutoresizingMaskIntoConstraints: NO];
	[root addSubview: stack];

	[NSLayoutConstraint activateConstraints: @[
		[[stack topAnchor] constraintEqualToAnchor: [root topAnchor]],
		[[stack leadingAnchor] constraintEqualToAnchor: [root leadingAnchor]],
		[[stack trailingAnchor] constraintEqualToAnchor: [root trailingAnchor]],
		[[stack bottomAnchor] constraintEqualToAnchor: [root bottomAnchor]],
		[[root widthAnchor] constraintEqualToConstant: 380],
	]];

	NSView *pkgRow = [self makeRowWithTitle: NSLocalizedString(@"Show Package Contents", @"")
	                            defaultsKey: ShowPackageContents
	                            description: NSLocalizedString(@"Treat application and document packages as folders so their contents appear in the scan.", @"")];

	NSView *creatorRow = [self makeRowWithTitle: NSLocalizedString(@"Ignore Creator Code", @"")
	                                defaultsKey: IgnoreCreatorCode
	                                description: NSLocalizedString(@"If set, e.g. PDF files opened by the Finder with Acrobat or Preview are regarded to have the same kind.", @"")];

	NSView *physicalRow = [self makeRowWithTitle: NSLocalizedString(@"Show Physical File Size", @"")
	                                 defaultsKey: ShowPhysicalFileSize
	                                 description: NSLocalizedString(@"The physical size is the space that a file occupies on a drive. Many applications show the logical size, which is the size of a file's content.", @"")];

	NSTextField *footer = [NSTextField wrappingLabelWithString:
		NSLocalizedString(@"These settings apply to the next volume or folder you open.", @"")];
	[footer setFont: [NSFont systemFontOfSize: [NSFont smallSystemFontSize]]];
	[footer setTextColor: [NSColor tertiaryLabelColor]];
	[footer setTranslatesAutoresizingMaskIntoConstraints: NO];

	[stack addArrangedSubview: pkgRow];
	[stack addArrangedSubview: creatorRow];
	[stack addArrangedSubview: physicalRow];
	[stack addArrangedSubview: footer];

	for ( NSView *row in @[pkgRow, creatorRow, physicalRow, footer] )
	{
		[[row widthAnchor] constraintEqualToAnchor: [stack widthAnchor]
		                                  constant: -32].active = YES;
	}
}

@end
