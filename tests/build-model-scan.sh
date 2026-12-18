#!/bin/sh
# Use Xcode's Release object files so the harness measures the app's own code.
set -eu
cd "$(dirname "$0")/.."
objects=$(dirname "$(find "$1/Build/Intermediates.noindex" -path "*/Release/*/Objects-normal/$(uname -m)/FSItem.o" -print -quit)")
test -f "$objects/FSItem.o"
xcrun clang -O2 -Isrc/Source tests/model-scan.m "$objects/FSItem.o" "$objects/DIXBulkScanner.o" \
    "$objects/NSURL-Extensions.o" "$objects/NTFilePasteboardSource.o" \
    -framework Cocoa -framework UniformTypeIdentifiers -o "$2"
