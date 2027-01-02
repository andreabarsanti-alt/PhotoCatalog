# PhotoCatalog design

## Code

`app/Sources/PhotoCatalog/` (Swift package, macOS 13):

| File | |
|---|---|
| `main.swift` | window, menus, data folder, this Mac's name, `photo://preview/<id>` previews, command line (`--api`, `--hash`) |
| `API.swift` | requests from the page (`window.webkit.messageHandlers.api`); one background job at a time, committed when it ends |
| `Catalogs.swift` | which photos are in which catalog (`Catalog.catalogs(of:)`), local catalogs (`LocalCatalog`, `Marks`), a catalog's content by folder and its missing files (`Content`, `FileFinder`) |
| `CatalogsAPI.swift` | requests of the Catalogs tab: list, folders, photos, missing folders and where they are now, taking photos out |
| `Explore.swift` | the Explore tab: the index of every photo in a catalog, what can be searched, its requests |
| `ExploreActions.swift`, `Tags.swift` | what is done with the photos chosen in Explore; PhotoCatalog's own tags |
| `Catalog.swift` | everything in memory and its files; `Place`: where a photo is and whether this Mac can reach it |
| `BackupManager.swift` | Backup Manager's data (read only): its drives, Mac folders, file lists and checksums; requests to its app |
| `Shared.swift` | its folders as sources: following the lists, what is left out (`Exclusions`), changes waiting to be reported |
| `Videos.swift` | videos of the same size; the comparison before one is moved; catalogs and libraries found in the lists |
| `Import.swift` | folders (listed from the file system; prepared with ImageIO), the system Photos library (PhotoKit); `Importer.prepared` |
| `Lightroom.swift` | Lightroom catalogs as an index of the folders (SQLite, read from a cached copy, never opened in place); writing: backup, marking discards, folders moved |
| `FinalCutAdded.swift` | Final Cut libraries added by hand, and all of them together (`Catalog.finalCutFound`) |
| `LibraryToLightroom.swift` | a new Lightroom catalog of a Photos library's originals, and adding to it later; albums and titles of a library |
| `LibraryOut.swift` | the photos of a Photos library to folders by date, the Lightroom catalog made from it following them; the library retired |
| `Library.swift` | a Photos library at a path (`.photoslibrary`, on a drive too): its database (a copy) and originals, without Photos |
| `Media.swift` | metadata, perceptual hashes, previews |
| `LightroomFiles.swift` | the previews and helper files beside a Lightroom catalog, moved to the Trash |
| `FinalCutOutside.swift` | the originals of a Final Cut library that are also in folders, and moving those copies out |
| `FinalCut.swift` | Final Cut libraries: what is in them, what Final Cut can make again moved to the Trash |
| `FileDuplicates.swift` | the Duplicates (File) tab: photos and videos more than once on a drive, from Backup Manager's lists |
| `Beside.swift` | the files that go with a photo (.xmp, JPG of a pair) when an identical copy takes its place |
| `Duplicates.swift` | grouping, scores, keep/discard rules, flows and sequences; `Fields`: the details shown and tested by rules |
| `Formula.swift` | formula rules: a JavaScript expression (JavaScriptCore) per photo; fields read through a proxy, so a photo lacking a field the formula uses stays undecided |
| `Actions.swift` | moving discards (never a file another folder source keeps; marked first in the Lightroom catalogs that list them), Photos album, export |
| `Coverage.swift` | photos in no catalog, pictures in several; Add to Photos |
| `Loose.swift` | "Photos in no catalog" opened like a catalog |
| `Sync.swift` | Sync, by hand and automatic |
| `Assistant.swift` | the Assistant's service: settings, key, requests (the rest is in `visualizer/assistant.js`, `assistant-tools.js`) |
| `Git.swift`, `Update.swift`, `System.swift` | as in RunLog (local commits, releases, helpers); `Machine` = this Mac's name |

`visualizer/` is the page (plain HTML/JS, no build step).

## Data

The data folder is a checkout of the `photocatalog` branch of the private data repository. Both are settings of each
installation: the folder (`dataRoot`, `~/Pictures/PhotoCatalogs` when not set) and the repository (**Data Repository…**).
All text, one record per line, sorted:

| File | Record |
|---|---|
| `sources.jsonl` | `id`, `kind` (folder / lightroom / library / photos), `path`, `name`, `machine` (none for an external drive), `user`, `added`, `imported`, `photos`; `roots` (Lightroom); `copies` (folders that are copies of a catalog's); `bm`, `excluded`, `useCopy`, `changed` (Backup Manager's folders); `hidden` (a catalog; sets `changed` too) |
| `photos/<source>.jsonl` | one photo: `key` (path relative to the folder, absolute path for Lightroom, UUID in a library, Photos identifier) and its details (`file`: the original inside a library); `hash` (256-bit pHash), `hash8` (64-bit), `tried` (they could not be made); `size` + `mtime` to notice changes; `sent`: added to Photos by PhotoCatalog (counts as catalogued). Records of one file in several folder sources (folders inside one another) are found by `Place.fileKey` (`Catalog.twins`); a Lightroom catalog's records are its index (see below) |
| `v` in `photos/<source>.jsonl` | details version (`Media.detailsVersion`): files read by an older version (or 1.x) get their details read again on import, hashes kept; folder `added` is the file's creation date (when it arrived) |
| `catalogs.jsonl` | local catalogs: `id`, `name`, `folders` (marks: `source`, `dir`, `out`), `changed` (the newest wins after a Sync), `hidden`, `deleted` |
| `finalcut.jsonl` | Final Cut libraries added by hand: `id` (made from the place), `path`, `name`, `machine`, `user`, `at` (the newest wins after a Sync), `files`, `size`, `videos` (`path`, `size`, `mtime`), `deleted` |
| `searches.jsonl` | the last Find duplicates: `at`, `signals`, `and`, `catalogs` (none: all; `everything`: all photos) |
| `decisions.jsonl` | `id` (`<source>/<key>`), `action` (keep / discard), `at`, `done` (what was done with a discard), `by` ("rule" when a rule made it; none: by hand), `loose` (made on a photo in no catalog) |
| `tags.jsonl` | the tags given in Explore: `id` (photo), `tags`, `at` (the newest wins after a Sync); an empty list is kept, so a Sync does not bring them back |
| `presets.jsonl` | Review flows: `name`, `at`, `steps` (`action`, `field`, `op`, `value`, `negate`), `signals`, `video`, `here`, `replace`, `finish`; a sequence has `presets` (names, run in order) instead of steps; `deleted` marks a deleted one, so a Sync does not bring it back |
| `groups.jsonl` | `id`, `score`, `signals` (all nine), `photos`, `match` (photos whose picture another one of the group has; none: an older search) |
| `accepted.jsonl` | **Keep all for good**: `photos` (sorted ids) accepted as not duplicates of each other, `at`; `deleted` marks an undone one, so a Sync does not bring it back. A group made only of such photos (`Catalog.isAccepted`) is hidden in Review and skipped by rules; Find duplicates still forms it, so a new copy joining it shows the group again. Its photos are kept by hand, and Clear decisions leaves them kept |

`.gitattributes` merges `*.jsonl` with `merge=union`: two Macs changing the catalog at the same time keep both
sides' lines, and the app keeps one record per id (decisions: the newest `at`), then rewrites the files
(commit "Tidy after Sync"). A deleted line can come back if the other Mac changed the same place.

Long imports write the source's photos at most once a minute (`Catalog.saveEvery`).

## Catalogs

Photos belong to catalogs: Lightroom catalogs, Photos libraries, and local ones. Folder sources are only the index of files
(ids, fingerprints and decisions are on them), so a file in two catalogs is one photo with one decision. `Catalog.catalogs(of:)`
gives the catalogs of a photo: a library's own; a folder photo's local ones (`Marks`) and the Lightroom ones listing its file.
Duplicates, Videos, Clean and Export only see photos in a catalog (`isMember`, `inScope` for the chosen ones). Leaving a folder out keeps
what is known and decided of its photos, but nothing is done with them; groups lose them (`pruneGroups`).

- **All photos** (`Catalog.everything` in a request's `catalogs`; never the default) adds the folder photos in no catalog (`isLoose`): not
  those only in hidden catalogs, nor what is left out of PhotoCatalog or is a backup copy. Groups keep them while the last search was
  such a one (`pruneGroups`). Clean acts on their discards (`isUsed`) when they are in a group or the decision has `loose`: made knowingly
  on a photo in no catalog. An older discard of a photo that left the catalogs has neither, and is left alone. Export stays with catalogs.
- **Local**: `folders` holds marks per source; the nearest one around a file decides. `dir` is a folder ("" all), `x/.` the files
  directly in x, or one photo's key. Sources added by hand that no catalog uses are forgotten (`dropUnusedFolders`).
  Without `catalogs.jsonl` (3.x) `startCatalogs` puts the folders added by hand in one; Backup Manager's are not.
- **Missing** (`FileFinder`): a Lightroom entry with no folder photo. `missing`: its drive, Mac or list is here and it is not;
  `unknown`: drive not connected and in no list; `unlisted`: on disk but in no list; `out`: left out or another type.
  `Whole.rows` turns files into the fewest folders. `suggest` finds the place whose files have the same relative paths (a sample
  votes, then all are counted). Mapping a Lightroom folder is `lightroom-move`; a local catalog's folder changes its marks, and
  `carry` takes what was known to the files of the same name and size. Without Backup Manager, reading a catalog lists its folders.
- **Taking out**: Lightroom collection or Photos album `Lightroom.takeOut`; the entry gets `leaving` and counts as out. Reading
  the Lightroom catalog sets it again from the collection; for Photos it stays until the photo is gone or the user takes it back.
- **Only in this catalog** (`onlyHere`): in no other one, as the file or as a copy in the groups; those being taken out are left out.
- **Photos in no catalog** (`LooseCatalog`, id `loose`) is a `Content` made from `Coverage`'s `loose`; nothing is stored. Only `catalog/open`, `folders`, `photos` and
  `loose` (the folder open, and what can be done with it) know the id: it is not in `catalogIds`, nor a scope (that is All photos). `open` makes it again, since decisions
  and groups count and don't change `version`. Its folders are `<source>/<folder>`, as two Macs may have the same paths. What is done with a folder takes only what is in no
  catalog in it (`LooseCatalog.folders`; `loose` in `catalog/include`).
- `Content` is cached until `Catalog.version` or the connected drives change.

### Hidden catalogs

`hidden` on a `Source` or `LocalCatalog` (`Catalog.setHidden`) is only a flag. `catalogs(of:)` and `catalogIds` leave hidden catalogs
out, and with them Duplicates, Videos, Clean, Export, Explore, Coverage and Take out. An older version may drop the flag when it saves.

- `content` of a hidden catalog passes itself as `opened`, so that it counts for its own page.
- `Catalog.lightroom`: `folder` (ratings, keywords, what Clean marks) and `sharedEntries` are without hidden catalogs, whose entries
  are in `hidden`; `entry` has them all, or the photos of an opened one would look missing.
- `locals`, `dropUnusedFolders` and `entriesInside` include them: hiding forgets nothing. Suggestions (`findNamesakes`), a missing list
  that stops Find (`unlisted`; not for what was taken off Backup Manager's list) and Moved… (`relocate`) don't: a hidden catalog is changed only from its own page.
- `hiddenCatalogs(of:)`: those that have a file. Coverage counts photos only in them apart (`hidden`), not in `loose`; Clean says how
  many of the files to move they have (`Pending.hidden`), and does not mark them there.
- Hiding prunes the groups; showing does not bring them back: Find does.

## Explore

Finds photos in all the catalogs. `Catalog.explore()` is an index made from the catalogs' `Content`, so missing Lightroom photos and
drives not connected are in it, with the details Lightroom knows; one row per photo, whatever the catalogs that have it. Once All photos is asked for,
the photos in no catalog are in it too (`loose`, rows without catalogs), left out of the other searches. It is kept as long as
`Content` is (`contentStamp`); nothing is stored. The date is the date taken or, when not known (not prepared), the file's oldest date (`file_date`).

- `Explore.filters` says what can be searched: `id`, `label`, `kind` and `make`, which turns what was typed into a test of a row.
  The page asks for that list (`GET explore`) and draws each by its kind (`XFILTER` in `app.js`: `text`, `date`, `details`). A new filter on what
  `Photo` holds is one entry there; a new kind also needs its control in `XFILTER`.
- `POST explore`: `filters` (id → value; all must pass), `catalogs` (none: all; `everything`: all photos), `sort` (`Explore.sorts`), `offset`, `limit` → `total` and one page,
  each photo with its catalogs and its `place` (the drive or Mac, `Place.label`).
  Rows are tested in parallel; each order is sorted once per index.
- `details`: conditions on any field of `Fields` (`Explore.details`, `Explore.ops` by kind), so a field added there can be searched.
  `POST explore/values` gives what to suggest for a field (`suggested`; `tags`: tags and keywords).
- **Tags** (`Tags.swift`) belong to the photo, not the record: `tags(of:)` joins those of every id that is the same file. They follow
  a folder that moves (`carry`) and go with a photo that is forgotten. The index reads them live (`tagStamp`) and is not made again.
- **Final Cut**: the original videos of the Final Cut libraries, listed or added by hand (`Catalog.finalCutVideos`: `<event>/Original Media`, not proxies or renders) are rows too,
  since one may be the only copy. They are not in `photos`, so nothing else works on them: `photoOrVideo` makes the `Photo` from the list (name, size,
  file date; camera and capture date are not read). Their catalog is `finalcut`, all libraries together; `library` says which one.
- `POST explore/<action>` takes the photos chosen: `ids`, or `all` with the search and `except`. `selection` (what can be done with them),
  `tag`, `untag`, `lightroom` (keyword or collection, in every catalog here that lists them), `album`, `catalog`, `copy`. None moves or deletes.

## Assistant

`Assistant.swift` and `visualizer/assistant.js` are the same in PhotoCatalog, BackupManager and AudioManager (but for the app's name in the first): change all three together. What the model can do here is in
`assistant-tools.js`. The page has the conversation (in memory only) and the loop; the app only asks the service (`assistant/send`, `stop`, `settings`).

- **Tools** are the page's own requests. One that changes something has `prepare` (checks, and counts by itself) and `ask`: it runs only after the click on **Do it**, since file names come from anywhere and may
  try to steer the model. Keep it so for new ones.
- None moves or deletes files, or changes Lightroom or Photos.
- `catalogs: ["loose"]` in `explore` is the photos of Photos in no catalog; `summary` adds counts by type, year and folder.
- **Claude Code** (`cli`, the default): `claude -p` for each step, without its own tools, settings or saved sessions, answering by a JSON schema (`say`, `calls`). It gets a clean environment, so that no key in it is used.
  It must never cost extra: `Assistant.plan` refuses before each request unless Claude Code is signed in with a claude.ai plan, and `noteLimits` stops until the limit resets once extra usage is in use, or is allowed and 95 % of the
  plan is used. Claude Code tells this only with an answer, so the one that crosses the limit can't be held back.
- **A local model or another service** (`openai`): OpenAI's chat completions with tools. The key is in the Keychain, one per address, so it never goes to another service or back to the page. https only, but for this Mac; no redirects.
- The history is only added to, and every tool call gets a result, also when stopped. Saving the settings starts a new conversation.
- Test: `ASSISTANT_TEST='{"kind":"openai","base":"http://127.0.0.1:<port>/v1","model":"x"}'` (environment) uses a made-up service, without the settings and the Keychain.

## Sync

`AutoSync` (`Sync.swift`) runs for the button and by itself: a second after opening, on coming back to the app (at most once a
minute), and, when something is left to send, on leaving it, after a task and on quitting. PhotoCatalog → **Automatic Sync**
(`automaticSync` in UserDefaults, per account): `send`, `receive` (automatic syncs don't push), `off`.

- Commit, fetch, check the data version, `takeIn`, push. Fetch and push hold only `.git/photocatalog-sync.lock` (one sync at a
  time on this Mac); `DataLock` is for the local steps, so that nobody waits for the network.
- `takeIn` rebases, reads the catalog again and rewrites it with one record per id, with no task running (`API.claim`) and
  `Catalog.lock` held from the rebase until it is read: files are written whole from memory, so a save in between would undo
  what came in. That is why changes that can't be shown yet are only fetched: an automatic sync waits (asking again every
  5 seconds) while the page is in use (`canReload` in app.js: text typed in a field, a dialog, a group open in Review, the
  Review of videos, a rule being edited, photos chosen in
  Explore or in a catalog).
- Quitting (`close`): pending decisions are committed first; 5 seconds at most, and only the files are changed (they are tidied
  at the next start). Not while a task runs.
- git never asks for anything, has time limits and is stopped with its helpers (`NetGit`). Errors of automatic syncs show only
  in the status line. A conflict undoes the rebase and pauses automatic syncs until one by hand, or Discard this Mac's
  changes, succeeds.
- `.git/photocatalog-sync.json` (`SyncState`, never synced): the pause, a rebase of ours under way (undone at the next start,
  `Git.recover`, before the catalog is read; a rebase made by hand is left alone), tidying still to do.
- `data-format.json` (`{"version": N}`, missing: 1) on GitHub above `AutoSync.dataVersion`: nothing is taken or sent, by hand
  either. A change older versions can't read raises both.
- Off with `--data`, `--api` and in snapshots, unless `PC_AUTOSYNC=send|receive` (tests; used instead of the setting). With it,
  `--api /api/sync/open` (`back`, `leave`, `wait`: the page is in use) `--post '{}'` does what the app does then.

## Machines

`/Users/Shared/.machine-name` (one line, mode 664) names this Mac for every app and account; BackupManager uses the
same file. A source's `machine` is the name of the Mac it was added on, or none when its path is on an external
drive (`/Volumes/NAME/…`). `Place.here`: a photo can be shown and acted on when it is on this Mac (and, for a
Photos library, this account) or on a connected drive, and its file exists. Discards elsewhere are listed, never
forgotten. Renaming this Mac renames its sources' `machine`; a Mac that takes another Mac's name takes its sources.
**Moved…** (`API.relocate`) points a folder or Photos library source at its new place (another folder, drive or Mac):
only `path`, `machine` and a name made from the old place change; photo keys are relative to the source, so ids,
hashes, decisions and groups stay. Refused when none of a sample of up to 300 of its photos is found there.

## Backup Manager's folders (one source for files)

Backup Manager's data folder says which files exist; PhotoCatalog never writes there. Each of its drives and Mac folders
is a `folder` source (an index: its photos count only once a catalog has them) with `bm` (its id there) and an id made from it (`Catalog.sharedId`), so every Mac makes the same one.
Backup copies are not in use unless a local catalog takes one (`useCopy`). `Catalog.follow` runs at launch, when the app becomes active and
after Sync; it reads only lists whose files changed.

- `photos/<source>.jsonl` holds only photos PhotoCatalog knows something of, matched to the list by path, size and date.
  What is known of files not listed now stays (`spare`): a missing list never loses it. Above 50 MB the file is split
  into 16 (`photos/<source>/`). Counts are not stored.
- `excluded` (in `sources.jsonl`): folders left out; `x/.` is the files directly in `x`. Two Macs changing one source before
  they sync: the newest `changed` wins.
- Files PhotoCatalog moved, copied, changed or found missing (`Job.touch`) go to Backup Manager's `POST /api/files/recheck`
  through its command line. Until that is done they wait in `.git/photocatalog-waiting.json`, and those moved away are hidden.
- What both apps have: names, paths and Macs of sources, and size and date of the photos something is known of (to match them). Lists win: they
  are read again at each `follow`. The two data folders sync apart: after moving files, sync both apps, or another Mac still lists them.
- A destination of Clean or Export inside a followed folder is left out, so that discards don't come back as photos. If
  it already holds followed photos, Clean refuses it for that source.
- Find refuses to run while a folder in use has no list on this Mac: its photos would drop out of the groups.
- A folder left out of PhotoCatalog (`excluded`) is taken in again when a local catalog takes it.
- `.lrcat`, `.photoslibrary` and `.fcpbundle` in the lists are offered to read (`foundView`); Final Cut has its own page (Final Cut libraries).

## Listing and preparing

Adding a folder or Photos library lists it at once (`Importer.listFolder`, `Library.importLibrary`,
`Importer.importPhotos`): folders from the file system only (name, type, size, dates), libraries from their database
or PhotoKit; no picture is opened, so Lightroom matching and the catalog overview are there in seconds. Then, in two steps
(`API.prepare`, only photos of the chosen catalogs, each photo once, stopped and continued any time):

- **Details** (`fingerprints: false`; `Importer.detailsRead`): capture date, dimensions, camera of folder photos, from the
  start of the file (1.4 ms a photo; the pHash 35–65 ms for 1 MB). Libraries have them from the listing. Read in the same
  task after a folder is added, listed, refreshed or scanned (`API.readDetails`), only photos in a catalog. Not after
  ticking folders in a local catalog, nor when Backup Manager's lists change by themselves: Find reads them.
- **Fingerprints** (`Importer.fingerprinted`): folders `Media.read` (details too), libraries from the original or a
  rendering. A folder photo that can't be decoded gets `tried`, a library photo `v`: not tried again. Data before 4.3
  has no `tried`: those that failed are tried once more.

`API.readiness` counts both, in all and by drive or Mac (`rows`, named by `Place.label`); `/api/prepare` takes `catalogs` and
`places`. The same table (`prepCard`) is in Find and in each catalog's page. In Find its rows are ticked to search only some
drives (videos: `driveBar`, the same choice; not in Explore): they go with the catalogs as `place:<name>` (`Catalog.inScope`: in one of the catalogs and on one of the places), also in `searches.jsonl`.

Find (`API.prepareFor`, when asked to prepare) does only what its signals need (`printSignals`, `detailSignals`). With AND and
at least one quick signal, the quick ones choose the photos (`Duplicates.candidates`) and only those are fingerprinted.
The result says how many photos were not compared, for lack of details or fingerprint, and on which drive or Mac they are
(`API.notCompared`). A file changed since it was listed is listed again (details and fingerprints again). Size, type and file name signals
work on listed photos.

**Check with pHash** (Review, `/api/check`, `groups`): fingerprints only the photos of these groups, then
`Duplicates.confirm`: all the same picture: the group gets `phash`; some: each picture gets its own group and the other
photos stay together; none: the group stays, shown as different. It is not split when a photo of it is discarded, or
when the only photo left over could not be compared: that photo would silently leave Review.

## Photos library at a path (`library`)

Read without Photos, never written: SQLite rewrites a WAL database's `-shm` index even to read it, so
`database/Photos.sqlite` and its `-wal` are copied to `~/Library/Caches/com.andreabarsanti.photocatalog/libraries/`
and read there; the copy is used again while the library's database and journal keep their size and date (a big
library is copied once). Columns are looked up, so older and newer databases both work. Listed as 1.x (osxphotos) listed them:
not trashed (`ZTRASHEDSTATE = 0`), visible (`ZVISIBILITYSTATE = 0`: not the hidden frames of a burst), the library's
own (`ZBUNDLESCOPE = 0`: not shared-album photos). Key = `ZUUID`; `file` = `originals/<ZDIRECTORY>/<ZFILENAME>` when
the original is in the library, else (only in iCloud) Photos' largest rendering in `resources/derivatives/` is used
for the hash and the preview. Details from the database (`ZADDITIONALASSETATTRIBUTES`, `ZEXTENDEDATTRIBUTES`,
keywords, description); the capture time in the photo's own time zone. A photo already in the catalog with the same
original (name and size) keeps its hashes: originals do not change in Photos. Discards go to an album through
PhotoKit (identifier `<UUID>/L0/001`), so the library must be the System Photo Library at that moment.

## System Photos library (`photos`)

PhotoKit (permission asked once; ad-hoc signed builds may ask again after an update). Only the system library of the
account. Details: original file name, type, size (`PHAssetResource.fileSize`, private, checked before use), pixel size,
dates, location, favorite, burst, live, edited. No camera details, caption or keywords (PhotoKit has none). Hashes come
from Photos' own previews (original version), so photos kept only in iCloud are compared too when a preview is local.

## Lightroom catalogs (`lightroom`)

Since 3.0 a catalog is an index, not a source of photos: **Read** takes from the .lrcat (a cached copy; the drives
are not needed) each file's absolute path and what Lightroom knows (rating, pick, label, keywords, develop
adjustments, white balance, grayscale, camera details), plus its root folders (`Source.roots`). Its entries
(`photos/<catalog>.jsonl`, no hashes) are never grouped or decided on. `Catalog.lightroom` matches them to folder
photos by `Place.fileKey`; `Catalog.photo` gives a folder photo the catalogs' details (`withLightroom`: the file's
own details first; the highest rating, picked if one picked it, edited if one edited it, every keyword, the first
label) and `lightroom` (the catalogs' names: field "In Lightroom", rule `prefer_in_lightroom`).

### Zipped catalogs

A `lightroom` source whose path ends in `.zip` (`Source.isZip`): `Name.lrcat.zip`, or a Lightroom backup with other files in it.
Added hidden; once shown it is like any other, except that it is never written and never the other catalog that allows Take out.

- `Lightroom.unzip` takes only the `.lrcat` out, to the app's cache, for as long as it is read. `checkZip` refuses a zip without exactly
  one (macOS's `__MACOSX` files don't count).
- `checkClosed`, which every write goes through, refuses a zip; the flows skip them before that. In Clean a zip does not hold up
  discards, and its files count in `Pending.hidden`.
- `BackupManager.isZippedCatalog`: found in the lists are every `.lrcat.zip`, and any `.zip` in a folder of old catalogs (`backupFolders`).

### Writing

Only when asked, with Lightroom closed (`pgrep` and the `.lock` file) and after the user chose to back up
(`Lightroom.backup`: a copy in `PhotoCatalog Backups` next to the catalog) or said they have a backup:
- Clean of a folder: a discard a catalog lists, with a file of its groups that stays on the same drive and is byte for byte the same (`Actions.replacements`),
  gives its place there to that file (`repoint`). The others are put in a collection (or keyword) there first; then all are moved;
  the entries get `marked`, so they are not listed as "in no folder". A catalog this Mac can't reach: those stay.
- Moved… of a folder: `Lightroom.moveFolder` repoints the root folders at or inside the old place
  (`AgLibraryRootFolder.absolutePath`), or gives the folders inside a root a new root folder at the new place
  (`AgLibraryFolder.rootFolder`, `pathFromRoot`), as Lightroom's Find Missing Folder does; then the catalog is read.
  Folders that end up in the same place are joined (`joinNested`, `joinRoot`, `place`): a root folder inside another one
  that lists its parent becomes a folder of it, else Lightroom shows it twice. Where both list a photo of the same name
  they are left apart (or the move is refused, when they are the very same folder).
- Duplicates (File): `Lightroom.repoint` changes `AgLibraryFile.folder` of single photos (and its name columns, not `originalFilename`) to those of an identical copy. Missing folders are
  added with all those above them up to the root folder (Lightroom always has them; `parentId` stays empty), or a root folder when none holds the place.
  A folder stack goes whole or not at all: Lightroom has none across two folders.
  Where the catalog has that copy too, the photo's `Adobe_images` rows go to that file with `masterImage` set (a virtual copy has the same rows in the other
  tables as a photo, so these stay as they are) and its `AgLibraryFile` row is deleted. They are not stacked with the photo, as Lightroom would.
- A file has one entry here whatever its virtual copies: the photo's, with the copies' keywords, highest rating and edited flag. `mark` marks the photo.

A keyword goes under the catalog's root keyword (the one without a name, parent of all the top ones), or is the only one of that name anywhere.
Rows are written with only the columns the catalog's version has (`Lightroom.insert`; version 13 has no
`id_global` in collections), dates as Lightroom writes them (seconds since 2001).

### Made from a Photos library

`catalog/to-lightroom` (`API.libraryToLightroom`), `Source.library` on the Lightroom source links the two. The library is only read; the catalog's one root folder is
`<library>/originals/`, so names on disk are Photos' UUIDs and `originalFilename` is the real one.
- `createEmpty`: the tables, indexes and triggers of another catalog of this Mac (the one changed last), with only its version variables, a root
  keyword and the quick collection. Lightroom adds the rest (smart collections, plugins' settings, `.lrcat-data`) when it first opens it. `AgMetadata_autoWriteXmp` is off: Lightroom must not write to the originals.
- `fill`: one transaction. Each photo has all the rows Lightroom gives one (without them it shows no date or camera), with ids from the catalog's one counter
  (`Adobe_entityIDCounter`). `xmp` is the file's own metadata (ImageIO) with Photos' date, place, caption, title and keywords: 4 bytes of length, then zlib. Aperture and shutter speed are APEX
  values. `orientation` names the corners: 1 AB, 3 CD, 6 BC, 8 DA. Develop settings are the few that matter: Lightroom completes them when it opens the photo.
- Again on a linked catalog: closed and backed up first, adds the photos and album members it doesn't have; nothing is changed or removed. A photo removed in Lightroom comes back.
- `Catalog.index` matches an entry inside a library to the library's photo by its file name (the key), also when the original is only in iCloud by now: one photo in
  Explore, and the library doesn't count as another catalog on the Lightroom page. Folders inside a library are never listed as folder sources.

`catalog/move-out` (`API.moveOut`, `LibraryOut.swift`) ends the migration. Without `to` it checks, asks for the folder and answers what would happen; with `to` and `how`
(`copy`, or `move` with `backed: true`) it does it. In a move the originals are deleted from the library: the one place where PhotoCatalog removes a photo's file, on the user's request, and only
when its copy is there.
- Nothing starts if a photo the library shows has an original that is not on disk: the photo, the video of a Live Photo (`UUID_3`, resource subtype 18), the RAW file of a pair (`UUID_4`, 17).
  Files are looked for, the database's availability is not trusted. Edited versions (`resources/renders`, `_1_201_a`, `_2_0_a`) that are missing are only counted.
- First `fill`, so the catalog has every photo; `addFolders` lists the new folders with ids from the catalog's counter. Then batches of 500 (a stack is never split, and goes to one folder):
  each photo's place is written (`Photo.went`); files are made (same disk: a second link when moving, a clone when copying on APFS; else a copy under a temporary name, compared, then renamed);
  `repoint`; edited versions and RAW files are added by `fill` as photos of their own; only then are the originals removed, and `Photo.moved` says it is done.
- Again after a stop: a photo is out when the catalog no longer lists it inside the library and its file is at `went`; one still listed there is done again, at the same place.
- At the end the empty root folder leaves the catalog, tags and open decisions go to the new files (`Catalog.follow`), `Source.out` is set and the library is hidden. Not if a photo failed.

### Folders found by name

A catalog may list a folder at a place where it no longer is (moved), or at a place that still has it while a folder
source holds a copy. `Lightroom.namesakes` matches a folder source's subfolder whose photos no catalog lists by path
with a catalog folder of the same name holding the same file names (at least 80% of the subfolder's, or 80% of the
catalog folder's when 10 or more). The page of Photos in no catalog offers **It's a copy** (stored in the source's
`copies`; those photos count as catalogued, nothing is written to the catalog) and **Lightroom's folder moved here**
(`lightroom-move` with `new`: the catalog folder is repointed, after a backup).

### Data of 2.x

When 3.0 opens it (`Catalog.migrateLightroom`, also after a Sync) the entries lose their hashes, groups
lose them, and decisions on them go to the folder photos that are their files (`adoptLightroomDecisions`, again
after every import). A 2.x Mac must not Sync with it: update every Mac.

## Duplicates (Images)

pHash exactly as 1.x computed it (Python imagehash on a Pillow image), so 1.x hashes stay valid: the full picture
as stored (Pillow ignores EXIF orientation; pillow-heif turns HEIC upright, so HEIC is turned upright here too), grey
as Pillow's `convert("L")` (16-bit fixed point), Pillow's LANCZOS resize to (4n)² (8-bit fixed-point coefficients,
horizontal pass first), 2-D DCT, n×n lowest frequencies above their median (n = 16 and 8). Camera raw files (which
Pillow could not open) are hashed from an upright 1024-px rendering. Checked on samples of the 1.x catalog: 97–100%
within 4 bits of the 1.x hash, most equal; HEIC differs by a few bits because Apple's decoder and libheif differ.
So `phash` (the same picture) is 256-bit hashes within 4 bits (`sameDistance`), found through 5 slices of the hash.
Signals (`Duplicates.signals`): `phash`, `fuzzy`, `dims`, `date`, `type`, `size`, `name`, `samename`, `blank`; they and the scores are
as in 1.x, but for `samename` (file name whatever the date; the original name in a library), which counts once with `name`: score = 10 + others when the 256-bit hashes match, else the number of matching signals; `fuzzy` = 64-bit
hashes within 10 bits (pairs sharing one of 8 bytes are checked); `blank` = fewer than 10 bits set. "Keep settled
groups" leaves groups with exactly one kept photo as they are.

## Duplicates (File)

`FileDuplicates.swift`, `#/files`. Backup Manager's duplicates: its lists are read when the page is opened (kept in memory while
their dates don't change) and nothing is stored here. The rule is a copy of its own (`SuperTree.copyKey`, `Duplicates.swift` there:
name, parent folder's name, size, date; per physical drive, without obsolete volumes): **change both together**. Its request
`duplicates` is not used: it is cut at 1,000 files. Only photos and videos (`Media` extensions) and the .xmp of one in the same group
are kept (`FileDuplicates.media`), without those whose copies are all hidden or in a library: the totals are lower than Backup Manager's.

`other: true` asks for the second list (`FileDuplicates.others`), made only then: files of the same type and size (from 20 KB) whose name is the same without
what tells a copy (`base`: "copy", "copia", -1, (2)), or whose date is the same, in any folder; only a guess until compared. Files named and placed alike are one
group (`labels`: how those of each folder are named), so a folder can be in it twice. `File.each` has the name and date in each place.

`file-duplicates/move` takes `keep`: the copies in that folder stay, the others go to `PhotoCatalog Duplicates/<volume>/<path>` in a folder chosen (that
name is left out of the count). Each must be as listed and byte for byte the same as the one that stays, which is as listed too,
another file (no hard link) and not a waiting discard. Files hidden or in a library stay. `standings` says what can be done with each file:
those listed by a Lightroom catalog (hidden and zipped too), and those of the same name beside them (.xmp, the JPG of a RAW + JPG pair, which
Lightroom does not list), are moved only with `lightroom: true`, and only if every catalog that lists them can be changed (here, not hidden,
not zipped). One that lists the copy that stays too (`merge`) gets a virtual copy. What is beside a photo (`Beside`) is copied beside the one that stays when
missing there; when different, the photo stays. Order, a folder at a time: all compared; `Lightroom.prepare`, then `Lightroom.repoint` (one transaction a
catalog); then the files are moved, those beside them last. At the end the catalogs are read again. Stopped anywhere, a catalog points to files that are there. Tags go to the copy that stays; the photo moved is forgotten. All moved files, and those found not as listed, are told
to Backup Manager (`Job.touch`).

## Lightroom's previews

`LightroomFiles.swift`, in the page of a Lightroom catalog that is here and not zipped. Only `<name> Previews.lrdata` and `<name> Helper.lrdata` are
offered, whole. Previews only when no photo of the catalog is `missing` or `unknown`, and the catalog was read after it last changed. Smart previews
(which photo each belongs to is not read), `.lrcat-data` and `Backups` are only shown. `lightroom-files/trash` checks it all again, and that Lightroom is closed.

## Final Cut libraries

`FinalCut.swift`, `#/finalcut/<path>`, from Catalogs. The libraries are those of `foundView`; nothing read by the page is stored: it reads the
library on its drive (lengths are kept in memory while a file doesn't change). **A proxy may be the only copy of a video, on purpose:
one without an original is never removed.**

- **Added by hand** (`FinalCutAdded.swift`, `finalcut.jsonl`), for those not in Backup Manager's lists: what the lists would say of one is kept, and read again
  when its page opens. `Catalog.finalCutFound` gives both kinds, the listed one first when a library is both; `AddedLibrary.source` stands for the folder it
  is in (`sourceOrLibrary`), never in `sources`: an older version would drop a kind of source it doesn't know. Only these have Remove.
- A proxy or optimized file is `found` only with an original in the same event, of the same name, the same length (`tolerance`), with a
  picture and a sound if the copy has them, a picture not smaller, and that is another file outside any `Transcoded Media` (`isOther`: a
  link back to the proxy is no original). `only`: no original of that name. `unsure`: anything else, links not reachable from here too.
- Render and analysis files are offered only when every original of the event is there and all its proxies and optimized files are `found`
  (music as the only original is not enough).
- `finalcut/clean` takes paths but moves only what `event` offers then, each file compared once more just before; stops if Final Cut is open.
- **Originals also elsewhere** (`FinalCutOutside.swift`): `Videos.sets` over All photos (same size, from the lists), by event and folder outside.
  `outside-move` moves the copies outside to `PhotoCatalog Duplicates`, each byte for byte the same as the regular file in the library; never one that Lightroom
  lists, that has tags, or that a connected Final Cut library uses through a link (`linked`). Obsolete volumes
  and anything at a backup's path are left out, and a drive counts as here by its id, not its name. Libraries not connected can't be asked: the dialog says so.
- `PC_TRASH=<folder>` is the Trash for tests: only on made-up libraries, never real ones.

## Videos

Their own steps (`#/videos`, `#/videos/review`, `#/clean/videos`); Clean and Export take `videos` (`Actions.wanted`): photos and videos apart.
Listed by size, the biggest first. Videos of exactly the same size are a set (`Videos.sets`), whatever their names; empty files are ignored, one
file in several sources counts once. Only videos in a catalog (or the chosen ones), and those of Final Cut libraries. It needs only the lists. One copy outside Final Cut always stays. **Keep the first**
decides by an order of places (`by: rule`), never over a decision by hand. Before Clean moves a discarded video,
`Videos.Checker` compares it byte by byte with a copy that stays, or its SHA-256 with Backup Manager's when that copy is not
connected: the same: moved; different: kept, and said; can't be compared: left for later. A hard link is not a copy.
