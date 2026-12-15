//
//  NSURL-Extensions.m
//  DirectoryListingTest
//
//  Created by Doom on 11.08.19.
//
//  Copyright (C) 2019 Tjark Derlien.
//  
//  This program is free software; you can redistribute it and/or
//  modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3
//  of the License, or any later version.
//

#import "NSURL-Extensions.h"

#include <os/lock.h>

NS_ASSUME_NONNULL_BEGIN

// Guards the per-URL resource value cache (an NSMutableDictionary kept as a
// temporary resource value of the URL). The main thread and the background tree
// map render ask the same URLs for cached values (-isFolder, -isPackage, names)
// at the same time; unguarded, both could mutate one dictionary at once, or each
// create a cache for the same URL so that one of them keeps writing into the
// dictionary the other one's -setTemporaryResourceValue: just freed.
static os_unfair_lock g_resourceCacheLock = OS_UNFAIR_LOCK_INIT;

@interface NSURL (ResourceValueCacheLocked)
- (nullable NSMutableDictionary*) lockedResourceValueCache;
- (nullable id) lockedCachedObjectForKey: (NSString*) key;
- (id) lockedCacheObject: (id) value forKey: (NSString*) key;
@end

NSMutableDictionary<NSURL*, NSURL*> * g_Firmlinks = nil;
NSString *firmlinkListFile = @"/usr/share/firmlinks";

void LoadFirmlinks()
{
    if ( g_Firmlinks != nil )
        return;
    
    g_Firmlinks = [[NSMutableDictionary<NSURL*, NSURL*> alloc] init];
    
    // read everything from file
    NSString* fileContents = [NSString stringWithContentsOfFile: firmlinkListFile
                                                       encoding: NSASCIIStringEncoding
                                                          error: nil];

    // separate by new line
    NSArray<NSString*>* allLines =
          [fileContents componentsSeparatedByCharactersInSet:
          [NSCharacterSet newlineCharacterSet]];

    for ( NSString * line in allLines )
    {
        NSArray<NSString*> *LinkFromTo = [line componentsSeparatedByCharactersInSet: [NSCharacterSet characterSetWithCharactersInString:@"\t"]];
        
        if ( [LinkFromTo count] >= 2)
        {
            NSString *firmlinkSrcPath = [LinkFromTo objectAtIndex:0];
            
            NSURL *firmlinkSrcURL = [NSURL fileURLWithPath:firmlinkSrcPath];
            
            if ( [firmlinkSrcURL stillExists])
                [g_Firmlinks setObject:firmlinkSrcURL forKey:firmlinkSrcURL];
        }
    }
}


@implementation NSURL(AccessExtensions)

#pragma mark ***** functions to access NSURL resource keys (! removed after each pass through the run loop !) *****

#pragma mark ----------------- file/folder attributes -----------------------

- (BOOL) isFile
{
    return [self getBoolValue: NSURLIsRegularFileKey];
}

- (BOOL) isDirectory
{
    return [self getBoolValue: NSURLIsDirectoryKey];
}

- (BOOL) isVolume
{
    // NSURLIsVolumeKey: True for the root directory of a volume (Read-only, value type boolean NSNumber)
    return [self getBoolValue: NSURLIsVolumeKey];
}

- (BOOL) isPackage
{
    return [self getBoolValue: NSURLIsPackageKey];
}

- (BOOL) isAliasOrSymbolicLink
{
    // NSURLIsAliasFileKey: true if the resource is a Finder alias file or a symlink, false otherwise
    return [self getBoolValue: NSURLIsAliasFileKey];
}

- (BOOL) isFirmlink
{
    LoadFirmlinks();
    
    return [g_Firmlinks objectForKey:self] != nil;
}

- (NSString*) name
{
    return [self getStringValue: NSURLNameKey];
}

- (NSString*) displayName
{
    return [self getStringValue: NSURLLocalizedNameKey];
}

- (NSString*) displayPath
{
    NSArray<NSString *> *pathComponents = [[NSFileManager defaultManager] componentsToDisplayForPath: [self path]];
    
    return [NSString pathWithComponents: pathComponents];
}

- (NSString*_Nullable) UTI // uniform type identifier
{
    return [self getStringValue: NSURLTypeIdentifierKey];
}

- (NSImage*_Nullable) icon
{
    return [[NSWorkspace sharedWorkspace] iconForFile:[self path]];
}

- (NSNumber*) logicalSize
{
    //NSURLTotalFileSizeKey: Total displayable size of the file in bytes (this may include space used by metadata), or nil if not available. (Read-only, value type NSNumber)
    NSNumber *fileSizeBytes = [self getNumberValue: NSURLTotalFileSizeKey];
    
    // fallback to NSURLFileSizeKey
    if ( fileSizeBytes == nil )
        fileSizeBytes = [self getNumberValue: NSURLFileSizeKey];
 
    return fileSizeBytes;
}

- (NSNumber*) physicalSize
{
    //NSURLTotalFileAllocatedSizeKey: Total allocated size of the file in bytes (this may include space used by metadata), or nil if not available. This can be less than the value returned by NSURLTotalFileSizeKey if the resource is compressed. (Read-only, value type NSNumber)
    NSNumber *fileSizeBytes = [self getNumberValue: NSURLTotalFileAllocatedSizeKey];
    
    // fallback to NSURLTotalFileSizeKey
    if ( fileSizeBytes == nil )
        fileSizeBytes = [self getNumberValue: NSURLTotalFileSizeKey];
    
    return fileSizeBytes;
}

- (NSDate*) creationDate
{
    return [self getDateValue: NSURLCreationDateKey];
}

- (NSDate*) modificationDate;
{
    return [self getDateValue: NSURLContentModificationDateKey];
}


- (BOOL) stillExists //works only for file URLs
{
    return [[NSFileManager defaultManager] fileExistsAtPath:[self path]];
}

- (BOOL) residesInDirectoryURL: (NSURL*) parentDir
{
    NSURL *myParentURL = [self URLByDeletingLastPathComponent];
    
    return [myParentURL isEqualToURL: parentDir];
}

- (BOOL) isEqualToURL: (NSURL*) url
{
    return [[self scheme] isEqualToString:[url scheme]]
        && [[self resourceSpecifier] isEqualToString:[url resourceSpecifier]];
}

#pragma mark ----------------- volume attributes -----------------------

- (BOOL) isLocalVolume
{
    // NSURLVolumeIsLocalKey: true if the volume is stored on a local device. (Read-only, value type boolean NSNumber)
    return [self getBoolValue: NSURLVolumeIsLocalKey];
}

- (NSNumber*_Nullable) volumeTotalCapacity
{
    // Total volume capacity in bytes (Read-only, value type NSNumber)
    return [self getNumberValue:NSURLVolumeTotalCapacityKey];
}

- (NSNumber*_Nullable) volumeAvailableCapacity
{
    // Total free space in bytes (Read-only, value type NSNumber)
    return [self getNumberValue:NSURLVolumeAvailableCapacityKey];
}

- (NSString*_Nonnull) volumeFormatName
{
    // The user-visible volume format (Read-only, value type NSString)
    return [self getStringValue:NSURLVolumeLocalizedFormatDescriptionKey];
}

#pragma mark ----------------- helper functions -----------------------

- (BOOL) getBoolValue: (NSString*) resourceName
{
    NSNumber *val = nil;
    [self getResourceValue: &val forKey: resourceName error: nil];
    
    return val == nil ? NO : [val boolValue];
}

- (NSString*_Nullable) getStringValue: (NSString*) resourceName
{
    NSString *val = nil;
    [self getResourceValue: &val forKey: resourceName error: nil];
    
    return val;
}

- (NSNumber*_Nullable) getNumberValue: (NSString*) resourceName
{
    NSNumber *val = nil;
    [self getResourceValue: &val forKey: resourceName error: nil];
    return val;
}

- (NSDate*_Nullable) getDateValue: (NSString*) resourceName
{
    NSDate *val = nil;
    [self getResourceValue: &val forKey: resourceName error: nil];
    return val;
}

#pragma mark ***** cached resource values (kept in memory as temporary resource keys *****

- (BOOL) cachedIsFile
{
    return [self getCachedBoolValue: NSURLIsRegularFileKey];
}

- (BOOL) cachedIsDirectory
{
    return [self getCachedBoolValue: NSURLIsDirectoryKey];
}

- (BOOL) cachedIsVolume
{
    // NSURLIsVolumeKey: True for the root directory of a volume (Read-only, value type boolean NSNumber)
    return [self getCachedBoolValue: NSURLIsVolumeKey];
}

- (BOOL) cachedIsPackage
{
    return [self getCachedBoolValue: NSURLIsPackageKey];
}

- (BOOL) cachedIsAliasOrSymbolicLink
{
    // NSURLIsAliasFileKey: true if the resource is a Finder alias file or a symlink, false otherwise
    return [self getCachedBoolValue: NSURLIsAliasFileKey];
}

- (NSString*) cachedName
{
    return [self getCachedStringValue: NSURLNameKey];
}

- (NSString*) cachedPath
{
    // URL does not provide the path as a resource value, so we cannot use the "getCachedStringValue" function
    
    static NSString *key = @"URLFilePathKey";

    id cachedVal = [self lockedCachedObjectForKey: key];

    if ( cachedVal == nil )
    {
        // resource not cached, so load the resource from NSURL ...
        cachedVal = [self path];

        if ( cachedVal == nil )
            cachedVal = [NSNull null]; // mark resource as not present

        // ... and cache it for next time
        cachedVal = [self lockedCacheObject: cachedVal forKey: key];
    }

    return (cachedVal == (id)[NSNull null]) ? @"" : cachedVal;
}

- (NSString*) cachedDisplayName
{
    return [self getCachedStringValue: NSURLLocalizedNameKey];
}

- (NSString*_Nullable) cachedUTI // uniform type identifier
{
    return [self getCachedStringValue: NSURLTypeIdentifierKey];
}

- (NSNumber*) cachedLogicalSize
{
    //NSURLTotalFileSizeKey: Total displayable size of the file in bytes (this may include space used by metadata), or nil if not available. (Read-only, value type NSNumber)
    NSNumber *fileSizeBytes = [self getCachedNumberValue: NSURLTotalFileSizeKey];
    
    // fallback to NSURLFileSizeKey
    if ( fileSizeBytes == nil )
        fileSizeBytes = [self getCachedNumberValue: NSURLFileSizeKey];
    
    return fileSizeBytes;
}

- (NSNumber*) cachedPhysicalSize
{
    //NSURLTotalFileAllocatedSizeKey: Total allocated size of the file in bytes (this may include space used by metadata), or nil if not available. This can be less than the value returned by NSURLTotalFileSizeKey if the resource is compressed. (Read-only, value type NSNumber)
    NSNumber *fileSizeBytes = [self getCachedNumberValue: NSURLTotalFileAllocatedSizeKey];
    
    // fallback to NSURLTotalFileSizeKey
    if ( fileSizeBytes == nil )
        fileSizeBytes = [self getCachedNumberValue: NSURLTotalFileSizeKey];
    
    return fileSizeBytes;
}

- (NSDate*) cachedCreationDate
{
    return [self getCachedDateValue: NSURLCreationDateKey];
}

- (NSDate*) cachedModificationDate
{
    return [self getCachedDateValue: NSURLContentModificationDateKey];
}

- (BOOL) cachedIsLocalVolume
{
    return [self getCachedBoolValue: NSURLVolumeIsLocalKey];
}

- (NSNumber*_Nullable) cachedVolumeTotalCapacity
{
   return [self getCachedNumberValue: NSURLVolumeTotalCapacityKey];
}

- (NSNumber*_Nullable) cachedVolumeAvailableCapacity
{
   return [self getCachedNumberValue: NSURLVolumeAvailableCapacityKey];
}

- (NSString*_Nonnull) cachedVolumeFormatName
{
    return [self getCachedStringValue: NSURLVolumeLocalizedFormatDescriptionKey];
}

- (void) cacheResourcesInArray: (NSArray<NSURLResourceKey>*) resourceKeys
{
    for (NSString *key in resourceKeys)
    {
        id val = nil;
        [self getResourceValue: &val forKey: key error: nil];

        if ( val == nil )
            val = (id)[NSNull null]; // mark as "resource not present"

        os_unfair_lock_lock( &g_resourceCacheLock );
        [[self lockedResourceValueCache] setObject: val forKey: key];
        os_unfair_lock_unlock( &g_resourceCacheLock );
    }
}

// Drop the *contents* of the per-URL NSMutableDictionary that holds cached
// resource values. Once an FSItem has stamped size + kind name onto itself,
// the cached values are dead weight retained for the lifetime of the URL.
//
// We empty the dict in place rather than detaching it (via
// setTemporaryResourceValue:nil) because NSURL's temporary-value store on
// recent macOS keeps an NSNull sentinel when you try to clear a slot — the
// next read would then return NSNull instead of an NSMutableDictionary and
// crash callers with -[NSNull objectForKey:]. An empty dict shell is ~32B
// per URL (vs ~300-500B full), still ~90% memory saved on a 1M-file scan,
// and the get-path will repopulate entries on demand for the few files the
// user actually inspects.
- (void) purgeResourceValueCache
{
    static NSString* cacheKey = @"io.github.danifunker.disk-inventory-z.URLResourceValueCacheKey";
    os_unfair_lock_lock( &g_resourceCacheLock );
    id cache = nil;
    if ( [self getResourceValue: &cache forKey: cacheKey error: nil]
         && [cache isKindOfClass: [NSMutableDictionary class]] )
        [(NSMutableDictionary*)cache removeAllObjects];
    os_unfair_lock_unlock( &g_resourceCacheLock );
}

#pragma mark ----------------- helper functions -----------------------

// Call with g_resourceCacheLock held. The dictionary is owned by the URL; it
// stays alive while the lock is held, as only lock holders replace it.
- (nullable NSMutableDictionary*) lockedResourceValueCache
{
    // we keep the cached values in a seperate NSMutableDictionary object, as keeping them individually as "temporary resource values" (see NSURL docs) takes about 50% more memory.
    // The NSMutableDictionary is then kept as the single URL's temporary resource value.
    
    static NSString* cacheKey = @"io.github.danifunker.disk-inventory-z.URLResourceValueCacheKey";
    
    NSMutableDictionary* cache = nil;
    
    // first, try to get the cached resource value
    // (return value 'NO' does NOT mean resource is not present, but that an error occured)
    if ( ![self getResourceValue: &cache forKey: cacheKey error: nil] )
        return nil;
    
    // Defensively reject anything that isn't actually an NSMutableDictionary
    // — historically, an earlier bug here could leave an NSNull sentinel in
    // the temporary-value slot, which would crash callers in -objectForKey:.
    if ( ![cache isKindOfClass: [NSMutableDictionary class]] )
    {
        cache = [[NSMutableDictionary alloc] init];
        [self setTemporaryResourceValue:cache forKey:cacheKey];
        [cache release];
    }

    return cache;
}

// Returns the cached value (autoreleased, so it outlives a concurrent purge), or nil.
- (nullable id) lockedCachedObjectForKey: (NSString*) key
{
    os_unfair_lock_lock( &g_resourceCacheLock );
    id cachedVal = [[[self lockedResourceValueCache] objectForKey: key] retain];
    os_unfair_lock_unlock( &g_resourceCacheLock );
    return [cachedVal autorelease];
}

// Caches the value unless another thread cached one first; returns the value in the cache.
- (id) lockedCacheObject: (id) value forKey: (NSString*) key
{
    os_unfair_lock_lock( &g_resourceCacheLock );
    NSMutableDictionary *cache = [self lockedResourceValueCache];
    id cachedVal = [cache objectForKey: key];
    if ( cachedVal == nil )
    {
        cachedVal = value;
        [cache setObject: value forKey: key];
    }
    [cachedVal retain];
    os_unfair_lock_unlock( &g_resourceCacheLock );
    return [cachedVal autorelease];
}

- (BOOL)getCachedResourceValue:(out id _Nullable * _Nonnull)value forKey:(NSURLResourceKey)key error:(out NSError ** _Nullable)error
{
    id cachedVal = [self lockedCachedObjectForKey: key];

    if ( cachedVal == nil )
    {
        // resource not cached, so load the resource from NSURL ...
        // (return value "NO" does not mean resource is not present, but that an error occured)
        // The lock isn't held here: this may go to the disk.
        if ( ![self getResourceValue: &cachedVal forKey: key error: error] )
            return NO;

        if ( cachedVal == nil )
            cachedVal = [NSNull null]; // mark resource as not present

        // cache it for next time
        cachedVal = [self lockedCacheObject: cachedVal forKey: key];
    }
    
    *value = (cachedVal == [NSNull null]) ? nil : cachedVal;
    
    return YES;
}

- (BOOL) getCachedBoolValue: (NSString*) resourceName
{
    NSNumber *val = nil;

    [self getCachedResourceValue: &val forKey: resourceName error: nil];
    
    return (val == nil) ? NO : [val boolValue];
}

- (NSString*_Nullable) getCachedStringValue: (NSString*) resourceName
{
    NSString *val = nil;
    
    [self getCachedResourceValue: &val forKey: resourceName error: nil];
    
    return val;
}

- (NSNumber*_Nullable) getCachedNumberValue: (NSString*) resourceName
{
    NSNumber *val = nil;
    
    [self getCachedResourceValue: &val forKey: resourceName error: nil];

    return val;
}

- (NSDate*_Nullable) getCachedDateValue: (NSString*) resourceName
{
    NSDate *val = nil;
    
    [self getCachedResourceValue: &val forKey: resourceName error: nil];

    return val;
}


@end

NS_ASSUME_NONNULL_END
