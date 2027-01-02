# PhotoCatalog

**Your photo catalogs in one place (Lightroom Classic, Photos, and local ones made of folders), what is missing or doubled in
them, and a safe way to remove duplicates, on all your Macs.**

A macOS app (Swift, AppKit + WebKit, like BackupManager and RunLog). Photos belong to catalogs. It checks each one, groups the
photos of one, some or all catalogs that look like copies of each other, shows each group side by side so you can keep or
discard, and then moves the discards out of the way. It never deletes anything.

Data written by 2.x and 3.x is converted when this version opens it (folders added by hand go to a local catalog named
"Folders"; Backup Manager's drives are no longer in by themselves: add their folders to a catalog), so update every Mac.
Hidden catalogs too need every Mac updated before a Sync: an older version may drop the setting.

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

### Catalogs

- **Lightroom Classic** catalogs (`.lrcat`) and **Photos libraries** (`.photoslibrary`, on a drive too, or this account's System
  Photos library): add them, or **Read** those found in Backup Manager's lists. A Lightroom catalog is only read, without the
  drives its photos are on: its photos, ratings, labels, keywords and edits.
- **Local catalogs** are made here: give one a name and add folders, from Backup Manager's drives (connected or not) or
  from Finder. A folder inside one can be left out.
- **Lightroom's previews**: a Lightroom catalog's page shows what its previews and helper files take, and moves them to the Trash (Lightroom
  closed). The previews stay while a photo of the catalog can't be found. Smart previews, edit data and backups are only shown.
- **Final Cut libraries** (`.fcpbundle`), those in Backup Manager's lists and those you add (**Add Final Cut library…**): click one, its drive connected, to see for each event the
  missing originals, proxies, optimized media, render and analysis files. Each proxy says **original found** (same name and length, and
  readable), **only copy** or **not sure**. The proxies and optimized files whose original was found, and the render and analysis files
  of events with all their originals, can be moved to the Trash (Final Cut closed). The others always stay. It also
  lists the **originals that are elsewhere too**, and moves those copies out (compared by content first); the ones in Final Cut stay.
- **A Lightroom catalog of a Photos library**: a library's page makes a new Lightroom catalog that lists its originals where they are, inside the
  library; nothing is copied, moved or removed yet (see the next point). It gets dates, places, camera details, keywords, captions, titles, favorites (flagged) and albums
  (collections). The two are linked: a photo counts once, and new photos can be added later. Not included: photos whose original is
  only in iCloud, edits made in Photos (those photos are in a collection "Edited in Photos"), Live Photo videos and the second file of RAW + JPG pairs.
  It needs a Lightroom catalog of this Mac in PhotoCatalog, even an empty one, to know the version. While they are in the library, never move, rename or delete these photos on disk in Lightroom.
- **From Photos to Lightroom, for good**: then **Move its photos to folders…** takes the photos out of the library into a folder for each year and month,
  under their real names, with the videos of Live Photos, the RAW files of pairs and the versions edited in Photos (`-edited`) beside them. The Lightroom catalog
  follows them (edits, keywords, collections and virtual copies stay), RAW files and edited versions are added to it, and the library is retired: hidden here, for you to delete in Finder.
  **Copy** leaves the library whole (on the same APFS disk copies take no space); **Move** takes each original out once it is safe in its folder: it asks for a backup of the library first.
  It doesn't start if even one original is only in iCloud, or without enough space. Stopped, it goes on from there the next time.
- List them all, or only those of **Lightroom**, **Photos**, **Final Cut** or **Local**.
- Open a catalog to see its photos by folder (a Photos library: by month), and what to fix:
  - **Missing photos**: folders that are not where the catalog says, or on a drive nobody knows. PhotoCatalog looks for the same
    files elsewhere and proposes the place, or you choose it; the Lightroom catalog is then changed to point there
    (Lightroom closed, backed up first).
  - **Also in another catalog**: the same file, or a copy. Choose photos and take them out of this one: a local catalog
    leaves them out; in Lightroom they go to the collection "PhotoCatalog: take out" (in Photos, an album), for you to remove there.
    A picture is never taken out of the last catalog it is in.
  - **Only in this catalog**: the photos that no other catalog has, as the same file or as a copy.
- **Hide** a catalog you keep for special reasons: Explore, Duplicates (Images), Clean and Export leave it out, and its ratings and keywords
  are not used. Nothing is forgotten; it is under **Hidden**, to open or show again (then run Find duplicates again).
- **Zipped Lightroom catalogs** (`Name.lrcat.zip`, or the `.zip` of a Lightroom backup) can be read without unzipping them. They
  start hidden and are never changed.
- **Photos in no catalog** is the last of the list, made by PhotoCatalog and always up to date: open it to look through the photos that no catalog has,
  by folder like in any other. Choose a folder to add its photos to a local catalog, copy them to Photos or import them in Lightroom; they then leave it.
- **Are all photos in a catalog?** How many are in one, in none and in several.

### Explore

Find photos in all the catalogs at once, in those you choose, or in **All photos** (also those in no catalog): by file name or folder (any words, in any order), date
(from, to; a year or a month is enough), tag or keyword, and any other detail: camera, lens, rating, type, size, location… Each photo shows the drive or Mac it is on and the catalogs it is in. Drives need not be connected. Until a photo's
details are read (see Duplicates (Images)) and its capture date known, its file's date is used.
The original videos inside **Final Cut libraries** are found too (by name, library, event, file date, size or tag), so one kept only there is not lost from sight.

Choose some of the photos found, or all, and:

- give them **tags**: PhotoCatalog's own, on any photo, synced to your Macs; nothing is written in the photos or their catalogs;
- add a **Lightroom keyword**, or put them in a **collection** (Lightroom closed, backed up first);
- put them in a **Photos album** (a library must be the System Photo Library then);
- add them to a **local catalog**, or **copy** them to a folder by date.

### Assistant

A column on the right, shown or hidden with **Assistant** (⇧⌘A), where you ask a language model in your own words: "put all the TIFF files that are in no catalog in a
local catalog Tif files". It searches the catalogs, shows photos in Explore, makes local catalogs, adds to them and tags. Every change waits for your click; it can't move or delete files, or
change Lightroom or Photos.

By default it is Claude through [Claude Code](https://claude.com/claude-code), signed in on this Mac with a claude.ai plan: no key and no extra cost, it counts towards the plan's
limits. It stops if Claude Code is not signed in with a plan, and, as soon as Claude Code reports it, when going on would use paid extra usage. **Settings** in the column takes another Claude model, or instead a
model on your Mac (such as [Ollama](https://ollama.com), at `http://localhost:11434/v1`) or any other service that takes OpenAI's chat completions; a key for it is kept in the Keychain. What you ask and the names, folders, dates, details and tags found are sent to whoever answers, never the pictures.

### Duplicates (File)

Photos and videos whose file is more than once on the same physical drive, straight from Backup Manager's lists (its own
Duplicates tab has the other files too), in two lists: **Same name and folder name**, and **Other names or folders** (`photo-1`, `photo copy`, `photo (2)`,
the same photo in two folders, or another name with the same date and size). For each set choose the copies to keep, wherever they are: the page says what then happens to the others.

- Every file is compared, byte by byte, with the one that stays before it is moved. Nothing is deleted: the others go to a folder "PhotoCatalog Duplicates" where you choose.
- **Used by Lightroom**: the catalog is changed to use the copy that stays, also under another name (Lightroom closed, backed up first); edits, keywords and collections are kept.
  You can so keep the copy Lightroom didn't use, and move out the one it did. When the catalog has both, the photo that stays is the real one and the other becomes a **virtual copy** of it, with its own edits.
- What goes with a photo (its .xmp, the JPG of a RAW + JPG pair) goes with it, and is copied beside the copy that stays when that one has none. If it has a different one, the photo is left alone.
- Files in a hidden, zipped or not reachable Lightroom catalog stay, and so do hidden files and those inside libraries. Backup Manager's lists are updated right after.

### Duplicates (Images)

Choose **Photos** or **Videos**, then Find, Review, Clean & export. In all the catalogs, those chosen under **Look in**, or **All photos** (also those in no catalog),
and on all the drives, or those ticked under **Where**.
Photos in no catalog take no part.

- **1 Find** groups photos by any of nine signals. Some need the photos' details (capture date, dimensions: quick, read
  when a folder is added), some their fingerprints (pHash, the picture itself: slow; stop and continue any time).
  **Read details** and **Add fingerprints** do it by drive in Find, or for one catalog in its page.
  - Everything by content: make all the fingerprints, find by pHash.
  - Only the likely copies: choose quick signals (File name, Date, Size…) **and** pHash with AND. Only the photos the
    quick signals match are fingerprinted.
- **2 Review**: groups side by side; **Check with pHash** compares the pictures of the groups listed, or of one, and
  splits those with different pictures; keep or discard by hand or with flows of rules.
- **Videos**: those of exactly the same size, whatever their names, the biggest first; choose which place keeps its copy, no drive needed.
- **3 Clean & export**, photos and videos apart:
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

The catalog is a branch of your own private data repository; **Sync** (⌘S) commits, pulls and pushes.
It also runs by itself when you open the app, come back to it, leave it or quit, and after long tasks; **PhotoCatalog →
Automatic Sync** chooses Sends Too, Only Receives or Off. If the same item was changed on two Macs nothing is changed, and
it pauses until a Sync by hand succeeds.

Each Mac has a
name you choose (**PhotoCatalog → This Mac's Name…**), stored in `/Users/Shared/.machine-name` — shared with your
other apps and every account on the Mac, never synced. Every catalog and folder belongs to the Mac it was added on, or to an
external drive (`/Volumes/…`), which any Mac can read when it is connected. Photos on another Mac are shown with
where they are and can be decided on anywhere; only their own Mac imports them, shows their previews and moves them.
The same path on two Macs is two different sources.

## Build

```bash
scripts/build-app.sh                  # build/PhotoCatalog.app, .zip and .dmg (Command Line Tools are enough)
scripts/release.sh <version> "notes"  # version, build, tag, push, GitHub release
```

Design and data format: [docs/DESIGN.md](docs/DESIGN.md).
