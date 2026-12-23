# PhotoCatalog

**Find and safely remove duplicate photos across folders, Lightroom Classic catalogs and Photos libraries,
on all your Macs.**

A macOS app (Swift, AppKit + WebKit, like BackupManager and RunLog). It reads your sources into one catalog,
groups photos that look like copies of each other, shows each group side by side so you can keep or discard,
and then moves the discards out of the way — it never deletes anything.

Version 2 replaced the Python app (1.x, still in this repository's history). Version 3 makes Lightroom catalogs an index
of the folders; data written by 2.x is converted when 3.0 opens it, so update every Mac.

## Install

1. Download `PhotoCatalog.zip` from the [latest release](https://github.com/andreabarsanti-alt/PhotoCatalog/releases/latest),
   unzip it and move **PhotoCatalog.app** to `/Applications`. The first time, macOS may ask you to allow it
   (System Settings → Privacy & Security → Open Anyway). The 1.x app installs version 2 by itself from its update banner.
2. At first launch the app asks for **this Mac's name** (shared with BackupManager, see below) and for the catalog's
   data folder: **Clone from GitHub…** your private data repository (branch `photocatalog`) or choose an existing checkout
   (`~/Pictures/PhotoCatalogs` unless you put it elsewhere).
3. The app checks for new releases at launch (**PhotoCatalog → Check for Updates…**) and installs them with
   **Download & Install**.

Requires macOS 13 or later; runs on Apple silicon and Intel Macs (universal).

## Use

### Photos

- With [Backup Manager](https://github.com/andreabarsanti-alt/BackupManager) on the Mac, its drives and Mac folders are
  here by themselves, with the files it listed; **Choose what to include…** leaves folders out. Photos and Final Cut
  libraries in them are found too (Final Cut: only shown).
- Otherwise add by hand folders and Photos libraries: a `.photoslibrary` (on a drive too, read without Photos) or this
  account's System Photos library.
- **Add** lists the photos at once (names, sizes, dates; no picture opened) and shows what the Lightroom catalogs have
  of them. **Refresh** lists again. **Moved…** follows a folder or library that was moved, and can repoint the Lightroom
  catalogs that list it.

### Lightroom

- Lightroom Classic catalogs (`.lrcat`) in Backup Manager's lists are found; **Read** one or all connected, or add one by hand.
- A catalog is read, not imported: it lists photos the folders hold (matched by path, no drive needed) and gives them
  Lightroom's rating, pick, label, keywords and edits. Photos it lists in folders that are no source are shown, with
  **Add this folder**.
- Are all folder photos in a catalog? In none (by folder, with **Add to Photos** or the paths to add in Lightroom), in
  one, or in more than one (copies to review, or one file several catalogs list).

### Duplicates

- **1 Prepare & find**: Prepare opens each photo once (details, fingerprints; stop and continue any time), Find groups
  photos by any of eight signals.
- **2 Review**: groups side by side; keep or discard by hand or with flows of rules.
- **Videos**: videos of exactly the same size, whatever their names; choose which place keeps its copy, no drive needed.
- **Clean & export**:
  - Folder discards are moved to a folder you choose (by date). Those a Lightroom catalog lists are first put in a
    collection or keyword there (Lightroom closed, backed up first), so you remove them in Lightroom.
  - Photos discards are added to an album (a library must be the System Photo Library then).
  - A discarded video is moved only after its content was compared with the copy that stays.
  - Export copies the photos you keep into one folder by date.

## Backup Manager

One source for files: Backup Manager's data says which files are where, PhotoCatalog keeps what it knows of them
(fingerprints, details, decisions, catalogs). What PhotoCatalog moves, copies or changes is reported to Backup Manager,
which looks at those files again; when it can't be told now, the changes wait and are sent later. After changes made in
Finder or Lightroom, scan in Backup Manager. Needs a Backup Manager with `files/recheck`. Without Backup Manager
everything works with folders added by hand.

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
scripts/release.sh <version> "notes"  # version, build, tag, push, GitHub release
```

Design and data format: [docs/DESIGN.md](docs/DESIGN.md).
