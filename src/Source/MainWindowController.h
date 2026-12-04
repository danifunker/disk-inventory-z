/* MainWindowController */

#import <Cocoa/Cocoa.h>
#import "FileSystemDoc.h"
#import <TreeMapView/TreeMapView.h>
#import "OAToolbarWindowControllerEx.h"
#import "OASplitView.h"

@class SelectionListPanelController;
@class DiskUsagePieController;

@interface MainWindowController : OAToolbarWindowControllerEx
{
    IBOutlet NSSplitView *_kindsTopSplit;       // top half of main split: files outline | kinds table
    IBOutlet NSView *_kindsPaneView;            // right side of _kindsTopSplit (kinds-table host view)
    IBOutlet NSView *_selectionListPaneView;    // loose view in TreeMap.xib that becomes the selection-list panel's contentView
	IBOutlet OASplitView *_splitter;            // outer split: (files+kinds) on top | treemap on bottom. "Split Vertically" flips this to L/R.
	IBOutlet NSOutlineView *_filesOutlineView;
	IBOutlet TreeMapView *_treeMapView;
	IBOutlet NSMenu *_openWithSubMenu;

	// Programmatically-injected status bar at the bottom of the window.
	NSTextField *_statusBar;

	// Stage 8.5 Wave 2: inline scan overlay (replaces the old loading sheet).
	// Installed on scan-start, removed on scan-finish. The doc window stays
	// fully responsive because there is no sheet attached.
	NSView *_scanOverlay;
	NSTextField *_scanOverlayPathLabel;
	NSTextField *_scanOverlayCountLabel;
	NSTextField *_scanOverlayElapsedLabel;
	NSProgressIndicator *_scanOverlaySpinner;
	NSButton *_scanOverlayCancelButton;
	NSDate *_scanOverlayStartedAt;
	NSTimer *_scanOverlayClockTimer;

	// Lazily created on first show.
	SelectionListPanelController *_selectionListPanel;

	// Created in awakeFromNib if the doc's scan root is a full volume.
	// nil for folder-only scans.
	DiskUsagePieController *_diskUsagePiePanel;

	// Lazily created when the treemap-settings toolbar button is first hit.
	NSPopover *_treeMapSettingsPopover;

	// Items passed through by "Select Parent Folder", oldest first; the last one is
	// the current selection. "Step Back Down" walks it backwards. Any other selection
	// change empties it.
	NSMutableArray *_parentWalkTrail;
	BOOL _walkingParentTrail;
}

+ (FileSystemDoc*) documentForView: (NSView*) view;

+ (void) poofEffectInView: (NSView*)view inRect: (NSRect) rect; //rect in view coords

// Brings up the selection-list floating panel (creating it on first call).
// Called by FileKindsTableController's "Show Files in Selection List" action.
- (void) showSelectionListPanel;

- (IBAction) openFile:(id)sender;
- (IBAction) toggleFileKindsDrawer:(id)sender;
- (IBAction) toggleSelectionListDrawer:(id)sender;
- (IBAction) zoomIn:(id)sender;
- (IBAction) zoomOut:(id)sender;
- (IBAction) zoomOutTo:(id)sender;
- (IBAction) showInFinder:(id)sender;
- (IBAction) refresh:(id)sender;
- (IBAction) refreshAll:(id)sender;
- (IBAction) moveToTrash:(id)sender;
- (IBAction) showPackageContents:(id)sender;
- (IBAction) showFreeSpace:(id)sender;
- (IBAction) showOtherSpace:(id)sender;
- (IBAction) selectParentItem:(id)sender;
- (IBAction) stepBackDown:(id)sender;
- (IBAction) changeSplitting:(id)sender;
- (IBAction) showInformationPanel:(id)sender;
- (IBAction) showPhysicalSizes:(id) sender;
- (IBAction) ignoreCreatorCode:(id) sender;

- (IBAction) showTreeMapSettingsPopover:(id)sender;

- (IBAction) performRenderBenchmark:(id)sender;
- (IBAction) performLayoutBenchmark:(id)sender;
@end
