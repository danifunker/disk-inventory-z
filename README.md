# Disk Inventory Z

**See where your disk space actually went.** Disk Inventory Z is a native
macOS app that scans a drive or folder and draws every file as a colored
block in a [treemap](https://en.wikipedia.org/wiki/Treemapping) — the bigger
the file, the bigger the block. Spotting the handful of giant files eating
your disk takes seconds.

It's a modern, updated fork of the classic
[Disk Inventory X](https://gitlab.com/tderlien/disk-inventory-x) by
Tjark Derlien, but rebuilt to fully support macOS 26 Tahoe.

This app is similar to [WinDirStat](https://windirstat.net/), [kDirStat](https://kdirstat.sourceforge.net/)/ [qdirstat](https://github.com/shundhammer/qdirstat) but for macOS.

## Download

Grab the latest signed, notarized build from the
[**Releases**](https://github.com/danifunker/disk-inventory-z/releases) page.

1. Download the `.dmg` from the newest release.
2. Open it and drag **Disk Inventory Z** to your Applications folder.
3. Launch it. The first time you scan certain locations, macOS may ask you
   to grant **Full Disk Access** — the app will point you to the right pane
   in System Settings.

Requires macOS 13 (Ventura) or later.

## Features

- **Treemap view** — every file and folder drawn to scale, colored by kind,
  so the space hogs jump out visually.
- **Kind statistics** — a sortable breakdown of how much space each file
  type (documents, disk images, videos, …) is using, with matching colors
  across the treemap and the list.
- **Disk usage pie** — for a whole-volume scan, a quick scanned / other /
  free overview of the drive.
- **Drill in and out** — zoom into any folder to focus the treemap, then
  zoom back out.
- **Acts on files** — reveal in Finder, open, or move to Trash straight from
  the app.
- **Scan settings** — choose before you scan whether to look inside
  packages, use physical vs. logical sizes, and how to treat creator codes.
- **Fast scans** — folders are walked on a background engine so the window
  stays responsive, with live progress and the ability to cancel.
- **[Read-only MCP server](#read-only-mcp-server)** — let a local client
  find the largest folders and files without opening a window.

## Screenshots

<!--
  Screenshots live in docs/screenshots/. Replace the images below once you've
  captured them (see docs/screenshots/README.md for the recommended shot list
  and capture tips). Until then these links will show as broken on GitHub.
-->

<p align="center">
  <img src="docs/screenshots/treemap-main.png" alt="Treemap of a scanned volume" width="800">
</p>

|  |  |
| --- | --- |
| ![Kind statistics](docs/screenshots/kind-statistics.png) | ![Disk usage pie](docs/screenshots/disk-usage-pie.png) |
| ![Disk selection with Scan Settings](docs/screenshots/scan-settings.png) | ![Treemap zoomed in](docs/screenshots/treemap-zoom.png) |

## Read-only MCP server

[Connect your client](BUILD.md#connect-an-mcp-client) using the
Model Context Protocol over stdio. The server is a small program of its own
inside the app. With the app installed in Applications, use this command in
the client configuration. It takes no arguments.

```sh
"/Applications/Disk Inventory Z.app/Contents/Helpers/disk-inventory-z-mcp"
```

### Find the largest items in your caches

1. Call `disk_overview` with `{}` to see volume capacity and suggested
   starting folders. Skip this step if you already know the path.
2. Call `disk_usage` with `{"path":"~/Library/Caches","limit":5}`.
   Check `children` for the largest immediate entries, `nested_directories`
   for folders further down and `largest_files` for individual files.
3. Pick a directory in `children` or `nested_directories`. Pass its `path`
   back to `disk_usage` to see what accounts for its size. Each call scans
   the selected directory afresh.

### Reading the results

* Results include allocated and logical bytes. By default, rankings use
  allocated bytes. Set `rank_by` to `"logical"` to rank by file length.
  `limit` defaults to 10 and accepts 1–50 entries per list. The rankings
  overlap. A parent already includes its descendants.
* Check `partial`, `errors`, `error_examples` and `timed_out` before using a
  total. A partial scan may miss the largest items. Narrow the path or raise
  `timeout_seconds` (default 45, range 1–300) within the client's time limit.
  This is a cooperative budget checked between directory batches.
* The tool includes regular files inside hidden directories and packages.
  Each hardlinked file contributes bytes at its first encountered path. It
  excludes symlinks, special files, nested mounts, filesystem metadata and
  snapshots. APFS clones can share blocks, so a size is **not** an estimate
  of how much space deleting an item would free.

### Estimate how much space duplicate files use

Call `disk_duplicates` on a folder whose **file contents** you want compared.
For example, to check files of 1 MiB or more in Downloads, use

```json
{"path":"~/Downloads","min_bytes":1048576,"limit":5,"timeout_seconds":45}
```

Add `"suffix":".mp4"` to restrict the search to video files with that
extension, even if a copy was renamed. The scanner groups files by size,
reads matching candidates locally and compares full SHA-256 digests.
It never replaces or deletes files. Two separate 1 GiB copies can cost an
extra 1 GiB. If they are already APFS clones, the same logical duplication
may cost no additional space.

* `potential_savings_bytes` estimates the private storage beyond one copy
  of each match. `duplicate_bytes` counts logical bytes beyond one copy,
  including data that macOS already shares.
* `groups` ranks matches by potential savings. Each group gives the file
  size, number of copies and up to five `examples` with paths and private
  bytes. The first is a reference for the estimate, followed by the
  largest private copies. Totals include groups outside the result limit.
  Identical bytes can belong to applications or independent backups.
* Check `partial`, `errors`, `timed_out` and `candidate_limit_skipped`.
  No verified groups during a timeout can simply mean the directory walk
  ran out of time. For large scans, [split the search by file size](BUILD.md#duplicate-scans).

### See which folders grew

Before a build, call `disk_growth` with `{"path":"~/Projects/example"}`
and keep the returned `snapshot_id`. After the build, call it again in
the same server process, passing that ID as `baseline_id`.

```json
{"path":"~/Projects/example","baseline_id":"<first snapshot_id>","limit":5}
```

`delta_bytes` is the net change in allocated bytes. `increases` and
`decreases` rank the direct children that changed, including additions
and removals. A formerly small folder can become the largest increase
even if it never appeared in a previous ranking. Each complete call
creates a fresh snapshot. The last eight live in memory until the
server exits. A partial scan produces no snapshot or comparison.

### Review linked Git worktrees

Call `disk_worktrees` on a **trusted local checkout**. For example, to
review worktrees with no observed modifications in the last seven days,
use

```json
{"path":"~/Projects/example","base":"origin/main","inactive_days":7,"limit":10}
```

The server uses local Git to list registered checkouts, which can be
outside the supplied folder. It reports the main checkout separately and
ranks linked worktrees by private storage on APFS. A `review_candidate`
requires a clean, inactive, unlocked checkout whose HEAD is an ancestor
of the local base commit. The invoking checkout is excluded from that
shortlist. Check for active users and processes, ignored or uncommitted
work and a stale base before considering removal. The server never
fetches, prunes or removes worktrees.

See [comparison limits and Git checks](BUILD.md#growth-and-worktree-audits)
for paging, incomplete results and supported checkouts.

## Scan memory and performance

The GUI releases temporary scan data as it builds the editable tree. The
`disk_usage` tool keeps a 16 KiB buffer per active directory level, hardlink IDs
and the highest-ranked results. It builds no treemap.

| Folder | Entries | Original GUI scan | Updated GUI scan | MCP query |
| --- | ---: | ---: | ---: | ---: |
| Homebrew Cellar | 270,287 | 89.3 MiB | 57.2 MiB | 9.6 MiB |
| uv cache | 178,484 | 63.3 MiB | 42.3 MiB | 9.6 MiB |

These are median peak resident memory measurements on an M1 Ultra running
macOS 26.6.2. The GUI measurements cover the scanner and editable model
with packages expanded, excluding windows and rendering. Six runs at eight
workers showed **33–36% lower peak memory** than the baseline
[8c97f44](https://github.com/danifunker/disk-inventory-z/commit/8c97f44c211bbb651816a33dae1ec42752fdc526).
The MCP column measures five fresh server processes per folder. Each
returned the same allocated byte total as the GUI scan.

More workers can slow a scan down. The best setting varied by folder.
[Measure scan time and peak memory](BUILD.md#measure-scan-time-and-peak-memory)
to compare worker counts on your own Mac.

## Privacy

The GUI scanner, `disk_overview`, `disk_usage` and `disk_growth` use
metadata. `disk_duplicates` hashes matching-size files locally.
`disk_worktrees` invokes local Git, which may read tracked files to
check their status. The server returns paths, sizes, counts, Git refs,
commit IDs and errors to the client, which may send them to a model.
It returns no file contents or duplicate digests. There is no network
listener, persistent index or cleanup action.
Connect only trusted clients. The server is separate from the app and does
not use the app's Full Disk Access. It sees what the client that started it
may see, and accepts any accessible directory. It tells macOS to
leave cloud-only items online. If a folder cannot be enumerated, check
the reported errors and partial results. Protected folders may be
skipped. The GUI checks for access before scanning protected locations
and retains its separate Finder and Trash actions.

## Building from source

Developers: see [BUILD.md](BUILD.md) for build instructions, the project
layout, the release process, and the fork's lineage.

## Use of AI
AI was used to help update this fork. That said, a lot of testing has been done to ensure it works correctly. If you encounter any issues, please submit a github issue.

## License

GPL v3 — same as the upstream project. See [COPYING](COPYING).

Original copyright © Tjark Derlien. Fork maintained by Dani Sarfati.

The faster scanner, multiple selection and background rendering are based on
work by Nick Winans in his fork,
[Nicell/disk-inventory-z](https://github.com/Nicell/disk-inventory-z).
