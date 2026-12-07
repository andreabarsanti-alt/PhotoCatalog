# PhotoCatalog design

## Code

`app/Sources/PhotoCatalog/` (Swift package, macOS 13):

| File | |
|---|---|
| `main.swift` | window, menus, data folder, this Mac's name, `photo://preview/<id>` previews, command line (`--api`, `--hash`) |
| `API.swift` | requests from the page (`window.webkit.messageHandlers.api`); one background job at a time, committed when it ends |
| `Catalog.swift` | the catalog in memory and its files; `Place`: where a photo is and whether this Mac can reach it |
| `Import.swift` | folders (ImageIO), Lightroom catalogs (SQLite, read-only), the Photos library (PhotoKit) |
| `Media.swift` | metadata, perceptual hashes, previews |
| `Duplicates.swift` | grouping, scores, keep/discard rules; `Fields`: the details shown and tested by rules |
| `Actions.swift` | moving discards, Photos album, Lightroom collection/keyword, export |
| `Git.swift`, `Update.swift`, `System.swift` | as in RunLog (sync, releases, helpers); `Machine` = this Mac's name |

`visualizer/` is the page (plain HTML/JS, no build step).

## Data

The data folder (`~/Pictures/PhotoCatalogs`) is a checkout of the `photocatalog` branch of the private data
repository (a setting: **Data Repository…**). All text, one record per line, sorted:

| File | Record |
|---|---|
| `sources.jsonl` | `id`, `kind` (folder / lightroom / photos), `path`, `name`, `machine` (none for an external drive), `user`, `added`, `imported`, `photos` |
| `photos/<source>.jsonl` | one photo: `key` (path relative to the folder, absolute path for Lightroom, Photos identifier) and its details; `hash` (256-bit pHash), `hash8` (64-bit); `size` + `mtime` to notice changes |
| `decisions.jsonl` | `id` (`<source>/<key>`), `action` (keep / discard), `at`, `done` (what was done with a discard) |
| `groups.jsonl` | `id`, `score`, `signals` (all eight), `photos` |

`.gitattributes` merges `*.jsonl` with `merge=union`: two Macs changing the catalog at the same time keep both
sides' lines, and the app keeps one record per id (decisions: the newest `at`), then rewrites the files
(commit "Tidy after Sync"). A deleted line can come back if the other Mac changed the same place.

## Machines

`/Users/Shared/.machine-name` (one line, mode 664) names this Mac for every app and account; BackupManager uses the
same file. A source's `machine` is the name of the Mac it was added on, or none when its path is on an external
drive (`/Volumes/NAME/…`). `Place.here`: a photo can be shown and acted on when it is on this Mac (and, for a
Photos library, this account) or on a connected drive, and its file exists. Discards elsewhere are listed, never
forgotten. Renaming this Mac renames its sources' `machine`; a Mac that takes another Mac's name takes its sources.

## Duplicates

pHash as in Python's imagehash: grey (4n)², 2-D DCT, n×n lowest frequencies above their median (n = 16 and 8),
computed from a 256-px rendering (upright). Matches the 1.x hashes to a few bits, not exactly. Signals and scores
as in 1.x: score = 10 + others when the 256-bit hashes match, else the number of matching signals; `fuzzy` = 64-bit
hashes within 10 bits (pairs sharing one of 8 bytes are checked); `blank` = fewer than 10 bits set. "Keep settled
groups" leaves groups with exactly one kept photo as they are.

## Photos library

PhotoKit (permission asked once; ad-hoc signed builds may ask again after an update). Only the system library of the
account. Details: original file name, type, size (`PHAssetResource.fileSize`, private, checked before use), pixel size,
dates, location, favorite, burst, live, edited. No camera details, caption or keywords (PhotoKit has none). Hashes come
from Photos' own previews (original version), so photos kept only in iCloud are compared too when a preview is local.
