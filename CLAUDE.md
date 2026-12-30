# PhotoCatalog

macOS app (Swift package in `app/`, AppKit + WKWebView) with the UI in `visualizer/` (plain JS, no build step).
Same architecture as BackupManager and RunLog. README.md: what it does, for users. docs/DESIGN.md: code map, data format,
how each part works; read the section you touch and keep it up to date. The Python 1.x app is in git history only.

## Rules

- Never delete photos: discards are moved (folders), put in an album (Photos) or a collection/keyword (Lightroom, must be closed).
  One exception, the user's decision: Move its photos to folders… with Move takes the originals out of a Photos library, once each is safe in its folder.
- Sources belong to a Mac (named in `/Users/Shared/.machine-name`, shared with BackupManager) or to an external drive;
  never act on photos that `Place.here` says are not reachable here.
- This repo is public. Work directly on `main` (no feature branches or PRs; the user's decision).
- Data: AppData repo, branch `photocatalog`, checkout `~/Projects/AppData/PhotoCatalogs` (follow the app-development-guidelines
  skill). It is a setting (`DataRepo`, UserDefaults `dataRepository`/`dataBranch` of `com.andreabarsanti.photocatalog`).

## Testing

- Use a scratch catalog, never the real one: `git init` a folder in the scratchpad and pass `--data <folder>` (`--api` refuses
  to run without it; in zsh pass it as two quoted words, never through one unquoted variable).
- Test Lightroom writes only on copies of a catalog in the scratchpad.
- `--api` waits for the job it starts and prints its log; `--choose <path>` answers the folder/file pickers:
  `app/.build/debug/PhotoCatalog --data <d> --choose <folder> --api /api/catalog/add-folder --post '{"id":"<local catalog>"}'`
- Backup Manager's data is the source for files. With `--data`, it is used only when `--bm <data folder>` is given: use a
  scratch copy or a made-up one, never the real one. A copy still holds the real drives' paths: don't prepare, scan, read or
  clean with it. `PC_BACKUPMANAGER=<program>` is the Backup Manager to report changes to (else the installed one).
- `PC_SPLIT_ABOVE=<bytes>` tests the split of large files.
- Views: `PC_SNAPSHOT=<png> PC_WAIT=3 [PC_EVAL=<js> PC_EVAL_WAIT=<s>] build/…/PhotoCatalog --data <d> --route '#/review'`.
  The first launch asks for this Mac's name if none is set (blocks snapshots).

## Build and release

- `scripts/build-app.sh`
- `scripts/release.sh <version> "notes"` (zip for the Swift updater + DMG for the 1.x updater)
