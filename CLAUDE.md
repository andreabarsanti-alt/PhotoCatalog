# PhotoCatalog

macOS app (Swift package in `app/`, AppKit + WKWebView) with the UI in `visualizer/` (plain JS, no build step).
Same architecture as BackupManager and RunLog. See README.md and docs/DESIGN.md. Version 2 (Swift) replaced the
Python 1.x app on 2026-12-07; the Python code is in git history only.

- Code: this public repo. Work directly on `main` (no feature branches or PRs; the user's decision).
- Data: AppData repo, branch `photocatalog`, checkout `~/Projects/AppData/PhotoCatalogs` (follow the app-development-guidelines
  skill). Test on a scratch catalog: `git init` a folder in the scratchpad and pass `--data <folder>`; never the real one
  (`--api` refuses to run without `--data`; in zsh pass it as two quoted words, never through one unquoted variable).
  Test Lightroom writes only on copies of a catalog in the scratchpad.
  `--choose <path>` answers the folder/file pickers on the command line, e.g.
  `app/.build/debug/PhotoCatalog --data <d> --choose <folder> --api /api/add --post '{"kind":"folder"}'`;
  `--api` waits for the job it starts and prints its log.
- Backup Manager's data is the source for files (docs/DESIGN.md). With `--data`, it is used only when `--bm <data folder>` is
  given: use a scratch copy or a made-up one, never the real one. A copy still holds the real drives' paths: don't prepare,
  scan, read or clean with it. `PC_BACKUPMANAGER=<program>` is the Backup Manager to report changes to (else the installed
  one). `PC_SPLIT_ABOVE=<bytes>` tests the split of large files.
- This Mac's name: `/Users/Shared/.machine-name`, shared with BackupManager. Sources belong to a Mac (or to an
  external drive); never act on photos that `Place.here` says are not reachable here.
- Build: `scripts/build-app.sh`; check views with `PC_SNAPSHOT=<png> PC_WAIT=3 [PC_EVAL=<js> PC_EVAL_WAIT=<s>] build/…/PhotoCatalog --data <d> --route '#/review'`.
  The first launch asks for this Mac's name if none is set (blocks snapshots).
- Releases: `scripts/release.sh <version> "notes"` (zip for the Swift updater + DMG for the 1.x updater).
- The data repository is a setting (`DataRepo`, UserDefaults `dataRepository`/`dataBranch` of `com.andreabarsanti.photocatalog`).
- Never delete photos: discards are moved (folders), put in an album (Photos) or a collection/keyword (Lightroom, must be closed).
