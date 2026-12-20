# PhotoCatalog design

## Code

`app/Sources/PhotoCatalog/` (Swift package, macOS 13):

| File | |
|---|---|
| `main.swift` | window, menus, data folder, this Mac's name, `photo://preview/<id>` previews, command line (`--api`, `--hash`) |
| `API.swift` | requests from the page (`window.webkit.messageHandlers.api`); one background job at a time, committed when it ends |
| `Catalog.swift` | the catalog in memory and its files; `Place`: where a photo is and whether this Mac can reach it |
| `Import.swift` | folders (ImageIO), Lightroom catalogs (SQLite, read from a cached copy, never opened in place), the system Photos library (PhotoKit) |
| `Library.swift` | a Photos library at a path (`.photoslibrary`, on a drive too): its database (a copy) and originals, without Photos |
| `Legacy.swift` | importing a 1.x catalog (`PhotoCatalog.db`): sources, photos with their 1.x hashes, decisions |
| `Media.swift` | metadata, perceptual hashes, previews |
| `Duplicates.swift` | grouping, scores, keep/discard rules, flows and sequences; `Fields`: the details shown and tested by rules |
| `Formula.swift` | formula rules: a JavaScript expression (JavaScriptCore) per photo; fields read through a proxy, so a photo lacking a field the formula uses stays undecided |
| `Actions.swift` | moving discards (never a file another source keeps), Photos album, Lightroom collection/keyword, export |
| `Coverage.swift` | catalog hygiene: folder photos in no catalog or library, pictures in several; Add to Photos |
| `Git.swift`, `Update.swift`, `System.swift` | as in RunLog (sync, releases, helpers); `Machine` = this Mac's name |

`visualizer/` is the page (plain HTML/JS, no build step).

## Data

The data folder (`~/Pictures/PhotoCatalogs`) is a checkout of the `photocatalog` branch of the private data
repository (a setting: **Data Repository…**). All text, one record per line, sorted:

| File | Record |
|---|---|
| `sources.jsonl` | `id`, `kind` (folder / lightroom / library / photos), `path`, `name`, `machine` (none for an external drive), `user`, `added`, `imported`, `photos` |
| `photos/<source>.jsonl` | one photo: `key` (path relative to the folder, absolute path for Lightroom, UUID in a library, Photos identifier) and its details (`file`: the original inside a library); `hash` (256-bit pHash), `hash8` (64-bit); `size` + `mtime` to notice changes; `sent`: added to Photos by PhotoCatalog (counts as catalogued). Records of one file in several sources (a folder and a Lightroom catalog) are found by `Place.fileKey` (`Catalog.twins`) |
| `photos/*.jsonl` `v` | details version (`Media.detailsVersion`): files read by an older version (or 1.x) get their details read again on import, hashes kept; folder `added` is the file's creation date (when it arrived) |
| `decisions.jsonl` | `id` (`<source>/<key>`), `action` (keep / discard), `at`, `done` (what was done with a discard), `by` ("rule" when a rule made it; none: by hand) |
| `presets.jsonl` | Review flows: `name`, `at`, `steps` (`action`, `field`, `op`, `value`, `negate`), `signals`, `video`, `here`, `replace`, `finish`; a sequence has `presets` (names, run in order) instead of steps; `deleted` marks a deleted one, so a Sync does not bring it back |
| `groups.jsonl` | `id`, `score`, `signals` (all eight), `photos` |
| `accepted.jsonl` | **Keep all for good**: `photos` (sorted ids) accepted as not duplicates of each other, `at`; `deleted` marks an undone one, so a Sync does not bring it back. A group made only of such photos (`Catalog.isAccepted`) is hidden in Review and skipped by rules; Find duplicates still forms it, so a new copy joining it shows the group again. Its photos are kept by hand, and Clear decisions leaves them kept |

`.gitattributes` merges `*.jsonl` with `merge=union`: two Macs changing the catalog at the same time keep both
sides' lines, and the app keeps one record per id (decisions: the newest `at`), then rewrites the files
(commit "Tidy after Sync"). A deleted line can come back if the other Mac changed the same place.

## Machines

`/Users/Shared/.machine-name` (one line, mode 664) names this Mac for every app and account; BackupManager uses the
same file. A source's `machine` is the name of the Mac it was added on, or none when its path is on an external
drive (`/Volumes/NAME/…`). `Place.here`: a photo can be shown and acted on when it is on this Mac (and, for a
Photos library, this account) or on a connected drive, and its file exists. Discards elsewhere are listed, never
forgotten. Renaming this Mac renames its sources' `machine`; a Mac that takes another Mac's name takes its sources.
**Moved…** (`API.relocate`) points a folder or Photos library source at its new place (another folder, drive or Mac):
only `path`, `machine` and a name made from the old place change; photo keys are relative to the source, so ids,
hashes, decisions and groups stay. Refused when none of a sample of up to 300 of its photos is found there.

## Duplicates

pHash exactly as 1.x computed it (Python imagehash on a Pillow image), so 1.x hashes stay valid: the full picture
as stored (Pillow ignores EXIF orientation; pillow-heif turns HEIC upright, so HEIC is turned upright here too), grey
as Pillow's `convert("L")` (16-bit fixed point), Pillow's LANCZOS resize to (4n)² (8-bit fixed-point coefficients,
horizontal pass first), 2-D DCT, n×n lowest frequencies above their median (n = 16 and 8). Camera raw files (which
Pillow could not open) are hashed from an upright 1024-px rendering. Checked on samples of the 1.x catalog: 97–100%
within 4 bits of the 1.x hash, most equal; HEIC differs by a few bits because Apple's decoder and libheif differ.
So `phash` (the same picture) is 256-bit hashes within 4 bits (`sameDistance`), found through 5 slices of the hash.
Signals and scores as in 1.x: score = 10 + others when the 256-bit hashes match, else the number of matching signals; `fuzzy` = 64-bit
hashes within 10 bits (pairs sharing one of 8 bytes are checked); `blank` = fewer than 10 bits set. "Keep settled
groups" leaves groups with exactly one kept photo as they are.

## Photos library at a path (`library`)

Read without Photos, never written: SQLite rewrites a WAL database's `-shm` index even to read it, so
`database/Photos.sqlite` and its `-wal` are copied to `~/Library/Caches/com.andreabarsanti.photocatalog/libraries/`
and read there; the copy is used again while the library's database and journal keep their size and date (a big
library is copied once). Columns are looked up, so older and newer databases both work. Long imports write the
source's photos at most once a minute (`Catalog.saveEvery`). Listed as 1.x (osxphotos) listed them:
not trashed (`ZTRASHEDSTATE = 0`), visible (`ZVISIBILITYSTATE = 0`: not the hidden frames of a burst), the library's
own (`ZBUNDLESCOPE = 0`: not shared-album photos). Key = `ZUUID`; `file` = `originals/<ZDIRECTORY>/<ZFILENAME>` when
the original is in the library, else (only in iCloud) Photos' largest rendering in `resources/derivatives/` is used
for the hash and the preview. Details from the database (`ZADDITIONALASSETATTRIBUTES`, `ZEXTENDEDATTRIBUTES`,
keywords, description); the capture time in the photo's own time zone. A photo already in the catalog with the same
original (name and size) keeps its hashes: originals do not change in Photos. Discards go to an album through
PhotoKit (identifier `<UUID>/L0/001`), so the library must be the System Photo Library at that moment.

## 1.x catalogs

**Import 1.x catalog (.db)…** copies the `.db` and reads it: each 1.x source becomes a source here (MacPhotos →
`library`), or matches one already here (kind and path); photos keep their 1.x details and hashes (no `hash8`: 1.x
did not compute it, so "nearly the same picture" only finds photos read by version 2); decisions come too; 1.x
groups do not (Find duplicates again). Photos from 1.x have no `mtime`: the next import of a folder keeps them when
the file's size is the same (and records the date); a library keeps them when the original's name and size match.

## System Photos library (`photos`)

PhotoKit (permission asked once; ad-hoc signed builds may ask again after an update). Only the system library of the
account. Details: original file name, type, size (`PHAssetResource.fileSize`, private, checked before use), pixel size,
dates, location, favorite, burst, live, edited. No camera details, caption or keywords (PhotoKit has none). Hashes come
from Photos' own previews (original version), so photos kept only in iCloud are compared too when a preview is local.
