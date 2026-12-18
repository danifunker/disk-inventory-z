// Read-only duplicate detection. SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>

typedef struct DIXDuplicates DIXDuplicates;
DIXDuplicates *DIXDuplicatesCreate(uint64_t minimum, uint64_t maximum);
void DIXDuplicatesAdd(DIXDuplicates *scan, const char *path, uint64_t inode,
                      uint64_t size, bool hardlink);
NSDictionary *DIXDuplicatesFinish(DIXDuplicates *scan, int root, size_t prefix, unsigned limit,
                                   NSProgress *progress, uint64_t deadline, NSMutableArray *examples,
                                   uint64_t *errors, bool *stopped);
void DIXDuplicatesFree(DIXDuplicates *scan);
