# PhotoCatalog

**Find and safely remove duplicate photos across folders, Lightroom Classic catalogs and Photos libraries,
on all your Macs.**

A macOS app (Swift, AppKit + WebKit, like BackupManager and RunLog). It reads your sources into one catalog,
groups photos that look like copies of each other, shows each group side by side so you can keep or discard,
and then moves the discards out of the way — it never deletes anything.

Version 2 replaced the Python app (1.x, still in this repository's history). Version 3 makes Lightroom catalogs an index of the folders (catalogs written by 2.x are converted when 3.0 opens them: update every Mac).

## Install

1. Download `PhotoCatalog.zip` from the [latest release](https://github.com/andreabarsanti-alt/PhotoCatalog/releases/latest),
   unzip it and move **PhotoCatalog.app** to `/Applications`. The first time, macOS may ask you to allow it
   (System Settings → Privacy & Security → Open Anyway). The 1.x app installs version 2 by itself from its update banner.
2. At first launch the app asks for **this Mac's name** (shared with BackupManager, see below) and for the catalog's
   data folder: **Clone from GitHub…** your private data repository (branch `photocatalog`) or choose an existing checkout
   (`~/Pictures/PhotoCatalogs`).
3. The app checks for new releases at launch (**PhotoCatalog → Check for Updates…**) and installs them with
   **Download & Install**.

Requires macOS 13 or later; runs on Apple silicon and Intel Macs (universal).

## Use

| Tab | What it does |
|---|---|
| **Sources** | Add the folders with your photos and import them (only new and changed files are read; safe to stop and continue). **Moved…** follows a folder that was moved, without importing it again, and can repoint the Lightroom catalogs that list it |
| **Lightroom catalogs** | Add Lightroom Classic catalogs (`.lrcat`). A catalog is read, not imported: it lists photos the folders hold (matched by path, no drive needed) and gives them Lightroom's rating, pick, label, keywords and edits. Photos it lists in folders that are no source, with **Add this folder**. Then: are all folder photos in a catalog — in none (by folder, with **Add to Photos** or the paths to add in Lightroom), in one, or in more than one (copies to review, or one file several catalogs list) |
| **Mac Photos** | Photos libraries (`.photoslibrary`, on a drive too, read without Photos) and this account's System Photos library, imported like folders (they keep their own copies) |
| **Find duplicates** | Group photos by any of eight signals (same picture, nearly the same picture, dimensions, date, type, size, name, blank), with OR or AND |
| **Review** | Groups side by side with previews and differences in red; Keep / Discard by hand, or a **flow**: the groups to work on (by shared signals), then rules in order (highest resolution, biggest file, on this Mac, original name, by any field: text with a regular expression, dates earlier/later than the others or before/after/on, numbers largest/smallest or more/less than, yes/no, has a value, or a **formula**: a JavaScript expression over the photo's fields and its group, e.g. `kind == "library" && added == min("added")`), each deciding only what the rules above left undecided. Flows are saved as presets in the catalog (they sync), and presets can be run in order as a **sequence** (each on its own groups, deciding what the ones before left undecided); running again replaces what rules decided before, never your own decisions. Filters: with video, on this Mac, **across drives** (copies on more than one disk), **in 2+ catalogs** |
| **Clean & export** | Folder discards are moved to a folder you choose (by date); those a Lightroom catalog lists are first put in a collection or keyword there (Lightroom closed, backed up first), so you remove them in Lightroom. Photos discards are added to an album (a library must be the System Photo Library then). Export copies the photos you keep into one folder by date |

## Several Macs

The catalog is a branch of your own private data repository; **Sync** (⌘S) commits, pulls and pushes. Each Mac has a
name you choose (**PhotoCatalog → This Mac's Name…**), stored in `/Users/Shared/.machine-name` — shared with your
other apps and every account on the Mac, never synced. Every source belongs to the Mac it was added on, or to an
external drive (`/Volumes/…`), which any Mac can read when it is connected. Photos on another Mac are shown with
where they are and can be decided on anywhere; only their own Mac imports them, shows their previews and moves them.
The same path on two Macs is two different sources.

## Build

```bash
scripts/build-app.sh                  # build/PhotoCatalog.app, .zip and .dmg (Command Line Tools are enough)
scripts/release.sh 2.1.0 "notes"      # version, build, tag, push, GitHub release
```

Design and data format: [docs/DESIGN.md](docs/DESIGN.md).
