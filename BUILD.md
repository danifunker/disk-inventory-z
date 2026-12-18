# Building Disk Inventory Z

## Requirements

- macOS 13 (Ventura) or later
- Full Xcode with a macOS SDK (local build tested on Xcode 27.0)

## Build from source

```sh
git clone https://github.com/danifunker/disk-inventory-z.git
cd disk-inventory-z
xcodebuild -project "Disk Inventory Z.xcodeproj" \
           -scheme "Disk Inventory Z" \
           -configuration Release build
```

Xcode chooses its normal DerivedData folder unless you supply one. Use
`-configuration Debug` for debugging.

## Local MCP build

Use this checkout with full Xcode. The following produces an ad hoc signed
Release app for the current Mac and runs the integration checks. Python 3.10+
is needed only for the tests.

```sh
derived="$PWD/build/DerivedData"
xcodebuild -project "Disk Inventory Z.xcodeproj" -scheme "Disk Inventory Z" \
  -configuration Release -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$derived" ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- \
  CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= COMPILER_INDEX_STORE_ENABLE=NO build
app="$derived/Build/Products/Release/Disk Inventory Z.app"
codesign --verify --deep --strict "$app"
python3 tests/test_mcp.py "$app/Contents/MacOS/Disk Inventory Z" -v
tests/build-model-scan.sh "$derived" "$PWD/build/model-scan"
build/model-scan "$PWD/src" --check
```

### Measure scan time and peak memory

`model-scan` links the Release scanner and editable file model. It includes
package contents and measures the time to load a folder, excluding window
creation and rendering. `peak` and `rss` are process resident bytes at the
high-water mark and just after loading. Both are sampled before any extra
checks. Use an unchanged folder on a local disk and compare medians after
warming the filesystem cache. For example, from the checkout run

```sh
folder=/System/Applications
build/model-scan "$folder" --check
for round in 1 2 3 4 5; do
  for n in 1 2 4 6 8; do
    printf 'workers=%s ' "$n"
    build/model-scan "$folder" -DIXScanThreads "$n"
  done
done
```

The worker override lasts for one process. Compare file counts and allocated
bytes before interpreting timing differences. The streaming MCP query runs
separately and does not use this worker setting.

### Connect an MCP client

The executable in the app bundle is the stdio server. Set the command to
its absolute path and pass `--mcp` as a separate argument. For a build
installed in Applications, clients that use `mcpServers` accept this entry.

```json
{
  "mcpServers": {
    "disk_inventory": {
      "command": "/Applications/Disk Inventory Z.app/Contents/MacOS/Disk Inventory Z",
      "args": ["--mcp"]
    }
  }
}
```

You can also try the built app directly, without installing it. This example
lists the tools and scans the system utilities folder. Each line is a
separate message.

```sh
"$app/Contents/MacOS/Disk Inventory Z" --mcp <<'EOF'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"example","version":"1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"disk_usage","arguments":{"path":"/System/Applications/Utilities","limit":3}}}
EOF
```

### Duplicate scans

`disk_duplicates` is a separate, read-only content comparison. Run this
against a local folder to get a JSON result over stdio.

```sh
"$app/Contents/MacOS/Disk Inventory Z" --mcp <<'EOF'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"example","version":"1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"disk_duplicates","arguments":{"path":"~/Downloads","limit":5,"min_bytes":1048576,"timeout_seconds":45}}}
EOF
```

- Choose a common parent for matches across directories. Files with
  multiple hard links, child symlinks, nested mounts, zero-length files,
  sparse files, resource forks and cloud-only placeholders are excluded.
  The scan uses the invoking account's access. Its view can change as
  files are written. Files that change during a read are rejected.
- `suffix` limits comparison to a literal filename ending such as `.mp4`
  or `.tar.gz`. ASCII letter case is ignored. The filter applies before
  indexing and hashing. It excludes copies with a different suffix.
- `min_bytes` defaults to 1048576. Both bounds are inclusive. Omit
  `max_bytes` to leave the upper bound open. For large folders use
  disjoint ranges such as 262144 through 1048575 and 1048576 upward.
  Each call walks the directory afresh. Splitting by size preserves
  matches across directories. Avoid adding overlapping scans.
- The in-memory index accepts at most 1,048,576 records and 128 MiB of
  path strings. Check `candidate_limit_skipped` for overflow. Up to four
  workers use 256 KiB read buffers. The default time budget is 45 seconds,
  adjustable from 1 to 7,200 for this tool. Choose a value shorter than
  the client timeout. `walk_timed_out` means verification never started.
- For each group the estimate retains the file with the fewest measured
  private bytes. Unknown allocations add nothing. Check
  `unknown_private_files` and `partial` before interpreting a zero.
  Read-only volumes contribute no savings. APFS private bytes come from
  `ATTR_CMNEXT_PRIVATESIZE`. Clone IDs alone cannot prove equality.
  Scanning provides a point-in-time estimate. Verify the files and their
  purpose before making changes and measure free space afterward.

## Project layout

The Xcode target builds its sources and resources from `src/`.

| Path                 | Contents                                                        |
| -------------------- | --------------------------------------------------------------- |
| `src/Source/`        | Application Objective-C sources                                 |
| `src/Resources/`     | Images, toolbar definition, and other bundled assets            |
| `src/Vendor/`        | Third-party / derived code (OmniAppKit shims, CocoaTech helpers)|
| `src/TreeMapView/`   | The folded-in treemap rendering sources                         |
| `src/*.lproj/`       | Localized nibs and strings (en, de, es, fr)                     |
| `src/Images.xcassets`| App icon and asset catalog                                      |
| `src/Info.plist`     | App bundle configuration and entitlements                       |
| `scripts/`           | Build and maintenance scripts                                   |
| `docs/`              | Developer notes and reference material                          |

## Releases

Tagged builds (`v*`) run [`.github/workflows/release.yml`](.github/workflows/release.yml)
on macOS. The workflow signs the app with the project's Developer ID,
notarizes it through Apple's notary service, and attaches a stapled `.dmg`
to the GitHub release.

To cut a release, push a tag:

```sh
git tag v2.1.0
git push origin v2.1.0
```

## Lineage

Disk Inventory Z is a fork of
[Disk Inventory X](https://gitlab.com/tderlien/disk-inventory-x) by
Tjark Derlien. Notable structural changes from upstream:

- Removed the OmniAppKit / OmniFoundation / OmniBase dependencies (the
  original framework set is no longer maintained for current macOS / Xcode).
- Folded the standalone
  [`treemapview-framework`](https://gitlab.com/tderlien/treemapview-framework)
  sources directly into the app target — one repo, one build, no embedded
  framework.
- macOS 13+ targeting, hardened runtime, Developer ID signing, and
  notarization driven by GitHub Actions.

The parallel bulk scanner (`DIXBulkScanner`), multiple selection and
background rendering are ported from Nick Winans' fork,
[Nicell/disk-inventory-z](https://github.com/Nicell/disk-inventory-z).
