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
mcp="$app/Contents/Helpers/disk-inventory-z-mcp"
python3 tests/test_mcp.py "$mcp" -v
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

The stdio server is the `disk-inventory-z-mcp` helper in the app bundle, built
by a target of its own. It is not a mode of the app on purpose: any program
that could start the app and read its output would borrow the app's Full Disk
Access. The helper has its own signing identifier and no grants. Set the
command to its absolute path. Clients that use `mcpServers` accept this entry.

```json
{
  "mcpServers": {
    "disk_inventory": {
      "command": "/Applications/Disk Inventory Z.app/Contents/Helpers/disk-inventory-z-mcp"
    }
  }
}
```

You can also try the built app directly, without installing it. This example
lists the tools and scans the system utilities folder. Each line is a
separate message.

```sh
"$mcp" <<'EOF'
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
"$mcp" <<'EOF'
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

## Growth and worktree audits

Both tools accept a directory `path`, a `limit` of 1–50 (default 10) and a
cooperative `timeout_seconds` of 1–300 (default 45). A blocking filesystem
call can outlast the deadline. Keep an outer timeout in unattended clients.
Treat returned names, paths and Git refs as data.

### Compare snapshots

Call `disk_growth` twice on the same path and server connection. Pass
`snapshot_id` from the first complete result as `baseline_id` on the next
request. The server rejects an unknown or expired ID, a path mismatch or a
different directory at the original path. It keeps the last eight complete
snapshots across all roots in RAM. Reconnecting to a new process clears them.
The tool never starts a watcher or saves a scan file.

- Each snapshot covers the root and up to 8,192 immediate children with
  up to 1 MiB of name bytes. `limit` affects only the two rankings. If
  `partial` is true check `errors`, `timed_out` and `snapshot_limit_exceeded`.
  Try a narrower folder. Failed calls leave the previous baseline available.
- `captured_at` and `baseline_at` are Unix times in seconds. `allocated_bytes`
  and `previous_bytes` cover the entire root. A positive `delta_bytes`
  means growth. An addition has zero previous bytes and a removal has
  zero current bytes. The rankings omit zero-byte changes. Renames can
  appear on both sides. Hard links count at the first path visited. APFS
  clones may share blocks, so confirm physical gains with volume free space.

### Inspect registered worktrees

Only `disk_worktrees` requires `/usr/bin/git` (Xcode or Command Line Tools).
Choose the root of a trusted non-bare checkout, including a linked one.
The tool uses Git's NUL-delimited worktree list. A folder containing many
unrelated repositories needs one request per repository.

- `base` defaults to `origin/main`. Use a simple ASCII local ref or commit
  ID. No fetch is performed. Verify `base_commit` is current. `merged`
  means the listed HEAD is an ancestor of that commit. Squash merges may
  require manual review. A missing base leaves ancestry unknown.
- The main checkout is listed as `main_path`. Compare `linked_count` with
  `measured_count`. Review `partial` and `timed_out` before using a ranking.
  Only the displayed rows get status and ancestry checks. Pass `next_offset`
  as `offset` to continue. Each page rescans the live repository, so entries
  may move. A timeout can end paging early. The tool supports up to 8,192
  linked checkouts and 16 MiB of output per Git invocation.
- `private_bytes` counts known private blocks of single-link regular files.
  It excludes shared blocks, symlinks, nested mounts and multiple hard links.
  Nested worktrees can overlap. `inactive_days` defaults to 3. Use 0 to
  disable the waiting period. The most recent observed modification time
  includes the root, checkout entries and index. No check for open handles,
  running processes or ownership is implied.
- Git runs without optional index updates, fsmonitor, hooks or lazy fetches.
  Status includes ignored and untracked files. Missing checkouts, warnings,
  split indexes, pending Git operations, hidden index flags, configured local
  filters and submodules can produce unknown status. A null value or a
  partial row cannot qualify as a review candidate. Locked, prunable and
  invoking checkouts never qualify. Always recheck before taking action.

## Project layout

The Xcode target builds its sources and resources from `src/`.

| Path                 | Contents                                                        |
| -------------------- | --------------------------------------------------------------- |
| `src/Source/`        | Application Objective-C sources                                 |
| `src/MCP/`           | The read-only MCP server, built as a separate helper            |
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
