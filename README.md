# PhotoCatalog

**Find and safely remove duplicate photos across folders, Lightroom Classic catalogs and Photos libraries,
on all your Macs.**

A macOS app (Swift, AppKit + WebKit, like BackupManager and RunLog). It reads your sources into one catalog,
groups photos that look like copies of each other, shows each group side by side so you can keep or discard,
and then moves the discards out of the way — it never deletes anything.

Version 2 replaces the Python app (1.x, still in this repository's history).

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
| **Sources** | Add folders, Photos libraries (`.photoslibrary`, on a drive too, read without Photos), Lightroom Classic catalogs (`.lrcat`) and this account's System Photos library; import them (only new and changed files are read; safe to stop and continue). **Import 1.x catalog (.db)…** brings a 1.x catalog with the hashes it already computed |
| **Find duplicates** | Group photos by any of eight signals (same picture, nearly the same picture, dimensions, date, type, size, name, blank), with OR or AND |
| **Review** | Groups side by side with previews and differences in red; Keep / Discard by hand, or a **flow**: the groups to work on (by shared signals), then rules in order (highest resolution, biggest file, on this Mac, original name, by any field: text with a regular expression, dates earlier/later than the others or before/after/on, numbers largest/smallest or more/less than, yes/no, has a value, or a **formula**: a JavaScript expression over the photo's fields and its group, e.g. `kind == "library" && added == min("added")`), each deciding only what the rules above left undecided. Flows are saved as presets in the catalog (they sync), and presets can be run in order as a **sequence** (each on its own groups, deciding what the ones before left undecided); running again replaces what rules decided before, never your own decisions. Filters: with video, on this Mac, **across drives** (copies on more than one disk), **in 2+ catalogs** |
| **Catalogs** | Catalog hygiene: folder photos in no Lightroom catalog or Photos library (as the same file, or as a copy among the duplicates), by folder, with **Add to Photos** (copied into this account's library, in an album, once per picture, never twice) and the folder paths to add in Lightroom; and the pictures in more than one catalog or library, to review and tidy |
| **Clean & export** | Folder discards are moved to a folder you choose (by date); Photos discards are added to an album (a library must be the System Photo Library then); Lightroom discards get a collection or keyword. Export copies the photos you keep into one folder by date. A file that is in a folder source and a Lightroom catalog (imported in place) is one photo: rules never discard one record of it while keeping the other, Clean never moves it out of its folder while another source keeps it, and Export copies it once |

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
