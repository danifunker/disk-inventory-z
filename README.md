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

Launch the executable with `--mcp` to use the Model Context Protocol over
stdio without opening a window. Normal launches still open the app.
See [build and client setup](BUILD.md#local-mcp-build).

* Use **disk_overview** with no arguments for available capacity and existing
  starting folders, including hidden caches.
* Use **disk_usage** with a folder to find its largest immediate children,
  nested directories and individual files. For example, pass
  `{"path":"~/Library/Caches","limit":5}`. Pass any returned directory path
  back to the same tool to drill down. Each call scans afresh.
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

## Privacy

Scans use file sizes and metadata. The MCP process has no network listener,
stored index, file-content tool or cleanup action. It returns paths, sizes
and errors to the requesting client, which may send them to a model.
Connect only trusted clients. The server runs with the launching user's
macOS access and accepts any accessible directory. Protected folders may
be skipped. The GUI checks for access before scanning protected locations and retains its separate Finder and Trash actions.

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
