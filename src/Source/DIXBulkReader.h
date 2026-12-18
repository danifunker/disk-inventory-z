// Shared Darwin directory metadata decoder, from Nick Winans' DIXBulkScanner.
// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef DIXBulkReader_h
#define DIXBulkReader_h

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/vnode.h>
#include <unistd.h>

#define DIX_BULK_BUFFER_SIZE (64 * 1024)

typedef struct {
    const char *name;  // borrowed from the current getattrlistbulk buffer
    fsobj_type_t objectType;
    uint32_t error, accessMask;
    uint16_t finderFlags;
    uint64_t inode, hardlinkInode, logicalSize, physicalSize;
    bool isMountPoint, hasSizes;
    // Requested only by worktree measurements.
    bool hasPrivateSize, hasMtime;
    uint64_t privateSize;
    time_t modified;
} DIXBulkEntry;

static inline struct attrlist DIXBulkAttributes(bool classifyTypes)
{
    struct attrlist attributes = {0};
    attributes.bitmapcount = ATTR_BIT_MAP_COUNT;
    attributes.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME
                          | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID;
    if (classifyTypes)
        attributes.commonattr |= ATTR_CMN_FNDRINFO | ATTR_CMN_ACCESSMASK;
    attributes.dirattr = ATTR_DIR_MOUNTSTATUS;
    attributes.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE;
    return attributes;
}

// Fields are 4-byte aligned (even for 64-bit values), in attribute order.
// The kernel only packs the fields indicated by its returned bitmaps.
static inline DIXBulkEntry DIXNextBulkEntry(char **cursor)
{
    DIXBulkEntry entry = {0};
    char *field = *cursor;
    uint32_t length;
    attribute_set_t returned;
#define DIX_READ(value) do { memcpy(&(value), field, sizeof(value)); field += sizeof(value); } while (0)
    DIX_READ(length);
    *cursor += length;
    DIX_READ(returned);
    if (returned.commonattr & ATTR_CMN_ERROR)
        DIX_READ(entry.error);
    if (entry.error) return entry;
    if (!(returned.commonattr & ATTR_CMN_NAME)) {
        entry.error = EIO;
        return entry;
    }
    attrreference_t ref;
    memcpy(&ref, field, sizeof(ref));
    entry.name = field + ref.attr_dataoffset;
    field += sizeof(ref);
    if (returned.commonattr & ATTR_CMN_OBJTYPE)
        DIX_READ(entry.objectType);
    if (returned.commonattr & ATTR_CMN_MODTIME) {
        struct timespec modified;
        DIX_READ(modified);
        entry.modified = modified.tv_sec;
        entry.hasMtime = true;
    }
    if (returned.commonattr & ATTR_CMN_FNDRINFO) {
        const unsigned char *flags = (const unsigned char *)field + 8;
        entry.finderFlags = (uint16_t)((flags[0] << 8) | flags[1]);
        field += 32;
    }
    if (returned.commonattr & ATTR_CMN_ACCESSMASK)
        DIX_READ(entry.accessMask);
    if (returned.commonattr & ATTR_CMN_FILEID)
        DIX_READ(entry.inode);
    uint32_t mountStatus = 0;
    if (returned.dirattr & ATTR_DIR_MOUNTSTATUS)
        DIX_READ(mountStatus);
    entry.isMountPoint = entry.objectType == VDIR && (mountStatus & DIR_MNTSTATUS_MNTPOINT);
    uint32_t links = 1;
    if (returned.fileattr & ATTR_FILE_LINKCOUNT)
        DIX_READ(links);
    if (entry.objectType == VREG && links > 1)
        entry.hardlinkInode = entry.inode;
    if (returned.fileattr & ATTR_FILE_TOTALSIZE)
        DIX_READ(entry.logicalSize);
    if (returned.fileattr & ATTR_FILE_ALLOCSIZE)
        DIX_READ(entry.physicalSize);
    entry.hasSizes = (returned.fileattr & ATTR_FILE_TOTALSIZE) && (returned.fileattr & ATTR_FILE_ALLOCSIZE);
    if (returned.forkattr & ATTR_CMNEXT_PRIVATESIZE) {
        DIX_READ(entry.privateSize);
        entry.hasPrivateSize = true;
    }
#undef DIX_READ
    return entry;
}

static inline bool DIXSkipEntry(const char *name, bool atFilesystemRoot)
{
    // macOS magic directories re-expose the filesystem. /Volumes cross-mounts it.
    return !strcmp(name, ".nofollow") || !strcmp(name, ".resolve")
        || (atFilesystemRoot && !strcmp(name, "Volumes"));
}
#endif
