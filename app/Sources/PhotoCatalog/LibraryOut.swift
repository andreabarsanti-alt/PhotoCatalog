import Foundation

/// The second half of the migration from Photos to Lightroom (`LibraryToLightroom.swift` makes the catalog): the photos leave the library for folders
/// by date, under their real names, and the Lightroom catalog follows them; then the library is retired (hidden here: the user deletes it).
/// Copied (the library stays whole) or moved (each original leaves the library once its copy is checked and the catalog points to it).
/// It runs only when every original is on this disk. Stopped anywhere, a catalog points to files that are there, and the next run goes on from there.
enum LibraryOut {
    struct File { var path: String; var size: Int64 }

    /// What the library has on this disk, by photo (its UUID): originals (`UUID.heic`, `UUID_3.mov` of a Live Photo, `UUID_4.dng` of a pair) and edited versions.
    struct Files {
        var originals: [String: [String: File]] = [:]           // photo → what follows the UUID → file
        var edited: [String: File] = [:]

        init(_ lib: String) throws {
            func go(_ dir: String, _ each: (String, String, File) -> Void) throws {
                let fm = FileManager.default
                for d in try fm.contentsOfDirectory(atPath: dir) where !d.hasPrefix(".") {
                    guard let us = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: dir + "/" + d), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { continue }
                    for u in us {
                        let n = u.lastPathComponent
                        guard n.count > 36, !n.hasPrefix("."), let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
                        each(String(n.prefix(36)).uppercased(), String(n.dropFirst(36)), File(path: dir + "/" + d + "/" + n, size: Int64(v.fileSize ?? 0)))
                    }
                }
            }
            var o: [String: [String: File]] = [:], e: [String: File] = [:]
            try go(lib + "/originals") { o[$0, default: [:]][$1] = $2 }
            // Photos' full-size version of an edited photo, or video
            try? go(lib + "/resources/renders") { k, rest, f in if rest.hasPrefix("_1_201_a.") || rest.hasPrefix("_2_0_a.") { e[k] = f } }
            originals = o; edited = e
        }
        func with(_ key: String, _ n: String) -> File? { originals[key]?.first { $0.key.hasPrefix(n + ".") && !$0.key.lowercased().hasSuffix(".aae") }?.value }
    }

    /// The photos that have a second original: the video of a Live Photo, the RAW file of a pair.
    static func seconds(_ lib: String, _ photos: [Photo]) throws -> (live: Set<String>, raw: Set<String>) {
        let db = try Library.openCopy(lib)
        var live = Set(photos.filter { $0.live == true }.map(\.key)), raw = Set<String>(), has = false
        try db.query("SELECT 1 FROM sqlite_master WHERE name = 'ZINTERNALRESOURCE'") { _ in has = true }
        if has {
            live = []
            try db.query("SELECT a.ZUUID, r.ZDATASTORESUBTYPE FROM ZINTERNALRESOURCE r JOIN ZASSET a ON a.Z_PK = r.ZASSET WHERE r.ZVERSION = 0 AND r.ZDATASTORESUBTYPE IN (17, 18) AND r.ZTRASHEDSTATE = 0") { r in
                if let k = r.text(0) { if r.int(1) == 17 { raw.insert(k) } else { live.insert(k) } } }
        }
        return (live, raw)
    }

    /// One photo and what goes with it.
    struct Item { var photo: Photo; var main: File?; var live: File?; var raw: File?; var edited: File?
        var files: [File] { [main, live, raw, edited].compactMap { $0 } } }

    struct Plan {
        var items: [Item] = []
        var away = 0                    // photos with an original that is not on this disk
        var noEdit = 0                  // edited in Photos, without the edited version here
        var editedHere = 0
        var left: [String] = []         // files of the library that belong to no photo it shows (Recently Deleted, the other frames of a burst) or that nothing here knows
    }

    static func plan(_ lib: String, _ photos: [Photo]) throws -> Plan {
        let files = try Files(lib), two = try seconds(lib, photos), fm = FileManager.default
        var p = Plan(), used = Set<String>()
        for x in photos {
            let main = files.originals[x.key]?.first { !$0.key.hasPrefix("_") && !$0.key.lowercased().hasSuffix(".aae") }?.value
            var i = Item(photo: x, main: main, live: files.with(x.key, "_3"), raw: files.with(x.key, "_4"), edited: nil)
            // one already out may have left the library
            let out = x.moved != nil || x.went.map { fm.fileExists(atPath: $0) } == true
            if !out, main == nil || (two.live.contains(x.key) && i.live == nil) || (two.raw.contains(x.key) && i.raw == nil) { p.away += 1 }
            if x.edited == true {
                i.edited = files.edited[x.key]
                if i.edited != nil { p.editedHere += 1 } else if !out { p.noEdit += 1 }
            }
            for f in i.files { used.insert(f.path) }
            p.items.append(i)
        }
        p.left = files.originals.values.flatMap { $0.values.map(\.path) }.filter { !used.contains($0) && !$0.lowercased().hasSuffix(".aae") }.sorted()
        return p
    }

    static func awayText(_ n: Int, _ all: Int) -> String {
        "\(n) of the \(all) photos have an original that is not on this disk (only in iCloud, or outside the library), so nothing was started. In Photos, choose Settings → iCloud → Download Originals to this Mac, wait until all are there, then try again."
    }

    // MARK: where it goes

    /// The disk of the folder: its free space, whether it is the library's too, and whether copies there take no space (APFS).
    struct Disk { var free: Int64; var same: Bool; var clones: Bool }
    static func disk(_ dir: String, _ lib: String) throws -> Disk {
        var a = stat(), b = stat()
        guard stat(dir, &a) == 0, stat(lib, &b) == 0 else { throw AppError("\(dir) is not there.") }
        let v = try URL(fileURLWithPath: dir).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeSupportsFileCloningKey])
        let same = a.st_dev == b.st_dev
        return Disk(free: Int64(v.volumeAvailableCapacity ?? 0), same: same, clones: same && v.volumeSupportsFileCloning == true)
    }

    /// Year/year-month, by the date taken.
    static func folder(_ p: Photo) -> String {
        let t = p.taken ?? ""
        return t.count >= 7 ? "\(t.prefix(4))/\(t.prefix(7))" : "No date"
    }

    /// The real name, with the extension of the file it is (Photos may have converted it).
    static func name(_ p: Photo, _ file: String) -> (stem: String, ext: String) {
        let real = (p.orig ?? Catalog.last(file)).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        var stem = (real as NSString).deletingPathExtension
        let e = (real as NSString).pathExtension, own = (file as NSString).pathExtension
        if stem.isEmpty || stem.hasPrefix(".") { stem = "Photo" + stem.replacingOccurrences(of: ".", with: "-") }
        let same = e.lowercased() == own.lowercased() || (Lightroom.format("x." + e) == "JPG" && Lightroom.format("x." + own) == "JPG") || (Lightroom.format("x." + e) == "TIFF" && Lightroom.format("x." + own) == "TIFF")
        return (stem, same ? e : own)
    }

    /// What goes with a photo at `main`, and where: the same names every time, so a later run finds them.
    static func beside(_ i: Item, _ main: String) -> [(what: String, from: File, to: String)] {
        let base = (main as NSString).deletingPathExtension, ext = (main as NSString).pathExtension
        func at(_ what: String, _ f: File?, _ end: String) -> [(what: String, from: File, to: String)] {
            guard let f else { return [] }
            let own = (f.path as NSString).pathExtension, e = ext == ext.uppercased() ? own.uppercased() : own
            return [(what, f, base + end + "." + e)]
        }
        func like(_ f: File?) -> Bool { f.map { ($0.path as NSString).pathExtension.lowercased() == ext.lowercased() } ?? false }
        return at("live", i.live, like(i.live) ? "-live" : "") + at("raw", i.raw, like(i.raw) ? "-raw" : "") + at("edited", i.edited, "-edited")
    }

    // MARK: files

    static func sameFile(_ a: String, _ b: String) -> Bool {
        var x = stat(), y = stat()
        return stat(a, &x) == 0 && stat(b, &y) == 0 && x.st_dev == y.st_dev && x.st_ino == y.st_ino
    }

    /// Puts the file at `to`, whole or not at all. True: made now; false: it was there already, the same.
    static func bring(_ from: String, _ to: String, move: Bool, _ d: Disk) throws -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: to) {
            guard sameFile(from, to) || Videos.identical(from, to) == true else { throw AppError("another file is at \(to)") }
            return false
        }
        // on the same disk, a second name for the same file: the first goes later, and no space is needed
        if move, d.same, link(from, to) == 0 { return true }
        let tmp = (to as NSString).deletingLastPathComponent + "/.photocatalog-" + UUID().uuidString
        do {
            try fm.copyItem(atPath: from, toPath: tmp)
            if !d.clones, Videos.identical(from, tmp) != true { throw AppError("the copy is not the same as the original") }
            let fd = open(tmp, O_RDONLY); if fd >= 0 { fsync(fd); close(fd) }
            try fm.moveItem(atPath: tmp, toPath: to)
        } catch { try? fm.removeItem(atPath: tmp); throw error }
        return true
    }

    /// Everything written so far is really on the disk, not only in its memory: before originals leave.
    static func settle(_ path: String) { let fd = open(path, O_RDONLY); if fd >= 0 { _ = fcntl(fd, F_FULLFSYNC); close(fd) } }
}

extension Lightroom {
    private static func low(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }

    /// Every file the catalog lists, and those stacked together.
    static func listed(_ path: String) throws -> (files: Set<String>, stacks: [String: Int]) {
        let db = try SQLite(path, readOnly: true)
        var f = Set<String>(), s: [String: Int] = [:]
        try db.query("""
            SELECT rf.absolutePath || f.pathFromRoot || lf.idx_filename, (SELECT s.stack FROM AgLibraryFolderStackImage s JOIN Adobe_images i ON i.id_local = s.image WHERE i.rootFile = lf.id_local LIMIT 1)
            FROM AgLibraryFile lf JOIN AgLibraryFolder f ON lf.folder = f.id_local JOIN AgLibraryRootFolder rf ON f.rootFolder = rf.id_local
            """) { r in if let p = r.text(0) { f.insert(low(p)); if let k = r.int(1) { s[low(p)] = k } } }
        return (f, s)
    }

    /// The catalog lists these folders (relative, "a/b") of `base`, with those above them; `base` becomes a root folder unless one holds it. Returns that root folder's path.
    static func addFolders(_ path: String, _ base: String, _ dirs: Set<String>) throws -> String {
        let db = try SQLite(path, readOnly: false), full = trim(base) + "/"
        var last = 0, roots: [(Int, String)] = []
        try db.query("SELECT value FROM Adobe_variablesTable WHERE name = 'Adobe_entityIDCounter'") { last = Int($0.double(0) ?? 0) }
        guard last > 0 else { throw AppError("\(path): not a catalog PhotoCatalog can change.") }
        try db.query("SELECT id_local, absolutePath FROM AgLibraryRootFolder") { if let i = $0.int(0), let p = $0.text(1) { roots.append((i, p)) } }
        try db.query("BEGIN IMMEDIATE")
        do {
            func add(_ t: String, _ v: [(String, Any?)]) throws -> Int { last += 1; _ = try insert(db, t, [("id_local", last), ("id_global", UUID().uuidString)] + v); return last }
            var root = roots.filter { low(full).hasPrefix(low($0.1)) }.max { $0.1.count < $1.1.count }, new = false
            if root == nil { root = (try add("AgLibraryRootFolder", [("absolutePath", full), ("name", (trim(full) as NSString).lastPathComponent)]), full); new = true }
            var have = Set<String>()
            try db.query("SELECT pathFromRoot FROM AgLibraryFolder WHERE rootFolder = ?", [root!.0]) { have.insert(low($0.text(0) ?? "")) }
            let inside = String(full.precomposedStringWithCanonicalMapping.dropFirst(root!.1.precomposedStringWithCanonicalMapping.count))
            var want: [String] = [""]
            for d in [""] + dirs.sorted() {
                var at = ""
                for c in (inside + d).split(separator: "/") { at += c + "/"; want.append(at) }
            }
            for w in want where have.insert(low(w)).inserted { _ = try add("AgLibraryFolder", [("pathFromRoot", w), ("rootFolder", root!.0)]) }
            if new { try joinNested(db, [root!.0]) }
            try db.query("UPDATE Adobe_variablesTable SET value = ? WHERE name = 'Adobe_entityIDCounter'", [Double(last + 1)])
            try db.query("COMMIT")
            return root!.1
        } catch { try? db.query("ROLLBACK"); throw error }
    }

    /// The root folder at `base` goes from the catalog if no photo is in it any more.
    static func dropEmptyRoot(_ path: String, _ base: String) throws {
        let db = try SQLite(path, readOnly: false)
        var root: Int?, n = 0
        try db.query("SELECT id_local, absolutePath FROM AgLibraryRootFolder") { if low($0.text(1) ?? "") == low(base) { root = $0.int(0) } }
        guard let root else { return }
        try db.query("SELECT count(*) FROM AgLibraryFile WHERE folder IN (SELECT id_local FROM AgLibraryFolder WHERE rootFolder = ?)", [root]) { n = $0.int(0) ?? 1 }
        guard n == 0 else { return }
        try db.query("BEGIN IMMEDIATE")
        do {
            for (t, c) in [("AgFolderContent", "containingFolder"), ("AgLibraryFolderLabel", "folder"), ("AgLibraryFolderFavorite", "folder")] {
                var has = false
                try db.query("SELECT 1 FROM pragma_table_info(?) WHERE name = ?", [t, c]) { _ in has = true }
                if has { try db.query("DELETE FROM \(t) WHERE \(c) IN (SELECT id_local FROM AgLibraryFolder WHERE rootFolder = ?)", [root]) }
            }
            try db.query("DELETE FROM AgLibraryFolder WHERE rootFolder = ?", [root])
            try db.query("DELETE FROM AgLibraryRootFolder WHERE id_local = ?", [root])
            try db.query("COMMIT")
        } catch { try? db.query("ROLLBACK"); throw error }
    }
}

extension API {
    /// `catalog/move-out`. Without `to`: checks, asks for the folder and says what would happen. With it (`how`: copy or move): does it.
    func moveOut(_ body: [String: Any]) throws -> String {
        guard !busy else { throw AppError("Wait until the running task ends.") }
        guard let sid = body["id"] as? String, let s = cat.sources[sid], s.kind == .library else { throw AppError("Unknown Photos library.") }
        guard Place.sourceHere(s), FileManager.default.fileExists(atPath: s.path) else { throw AppError("\(s.name) is on \(Place.label(s, nil)): do this where it is.") }
        guard let l = lightroomOf(sid) else { throw AppError("Make its Lightroom catalog first.") }
        guard Place.sourceHere(l), FileManager.default.fileExists(atPath: l.path) else { throw AppError("\(l.name) is not at \(l.path) now: connect its drive, or choose where it is on its page.") }
        // the library as it is now, with what is known of each photo here
        func now() throws -> [Photo] {
            let mine = cat.photos[sid] ?? [:]
            return try Library.list(s.path).map { var p = $0; p.went = mine[p.key]?.went; p.moved = mine[p.key]?.moved; return p }
        }
        func outside(_ dir: String) throws {
            let real = URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
            guard !(dir + "/").lowercased().contains(".photoslibrary/"), !(real + "/").lowercased().contains(".photoslibrary/") else { throw AppError("Choose a folder outside the Photos library.") }
            guard FileManager.default.isWritableFile(atPath: dir) else { throw AppError("\(dir) can't be written.") }
        }
        func room(_ d: LibraryOut.Disk, _ bytes: Int64, move: Bool) -> Bool { d.clones || (move && d.same) || d.free > bytes + max(bytes / 50, 1 << 30) }

        guard let to = body["to"] as? String else {
            let photos = try now(), p = try LibraryOut.plan(s.path, photos)
            guard p.away == 0 else { throw AppError(LibraryOut.awayText(p.away, photos.count)) }
            let todo = p.items.filter { $0.photo.moved == nil }
            // none, and not retired: a run stopped at the very end has still to finish
            guard !todo.isEmpty || s.out == nil else { throw AppError("All its photos are already out" + (s.out.map { ", in \($0)" } ?? "") + ".") }
            guard let u = choose("Choose the folder where the photos of \(s.name) go, in a folder for each year and month", "Choose", true, [], true) else { return #"{"cancelled":true}"# }
            let dir = u.standardizedFileURL.path
            try outside(dir)
            let d = try LibraryOut.disk(dir, s.path), bytes = todo.reduce(Int64(0)) { $0 + $1.files.reduce(0) { $0 + $1.size } }
            return try json(["to": dir, "photos": todo.count, "done": photos.count - todo.count, "bytes": bytes, "free": d.free, "clones": d.clones, "same": d.same, "copy": room(d, bytes, move: false), "move": room(d, bytes, move: true),
                             "edited": p.editedHere, "no_edit": p.noEdit, "left": p.left.count, "lightroom": l.name])
        }
        let move = body["how"] as? String == "move"
        guard move || body["how"] as? String == "copy" else { throw AppError("Copy or move?") }
        guard !move || body["backed"] as? Bool == true else { throw AppError("Moving takes the originals out of the Photos library: make a backup of it first.") }
        try outside(to)
        try Lightroom.checkClosed(l.path)
        func photosClosed() throws {
            if move, !((try? runCommand("/usr/bin/pgrep", ["-x", "Photos"]).output) ?? "").isEmpty { throw AppError("Quit Photos first: its originals are about to leave the library.") }
        }
        try photosClosed()
        let backup = body["backup"] as? Bool ?? true
        return try start("\(move ? "Moving" : "Copying") the photos of \(s.name) out of the library", commit: { "\(s.name) to folders: \($0)" }) { [self] job in
            _ = try Library.importLibrary(s, cat: cat, task: job)
            let photos = (cat.photos[sid] ?? [:]).values.sorted { ($0.taken ?? "", $0.key) < ($1.taken ?? "", $1.key) }
            job.detail = "Looking for the originals…"
            let plan = try LibraryOut.plan(s.path, photos), d = try LibraryOut.disk(to, s.path)
            guard plan.away == 0 else { throw AppError(LibraryOut.awayText(plan.away, photos.count)) }
            let bytes = plan.items.filter { $0.photo.moved == nil }.reduce(Int64(0)) { $0 + $1.files.reduce(0) { $0 + $1.size } }
            guard room(d, bytes, move: move) else { throw AppError("Not enough space on the disk of \(to): \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) are needed (and some to spare), \(ByteCountFormatter.string(fromByteCount: d.free, countStyle: .file)) are free. Nothing was started.") }
            _ = try Lightroom.prepare(l.path, backup: backup, job: job)
            // every photo is in the catalog first
            let known = try Library.albums(s.path)
            let f = try Lightroom.fill(l.path, base: s.path + "/originals/", photos, file: { p in p.file.map { s.path + "/" + $0 } }, titles: known.titles, albums: known.albums, job: job)
            if f.added > 0 { job.say("\(f.added) photos added to \(l.name) first") }
            return try moveOut(s, l, plan, known, to: to, move: move, d, job: job, photosClosed: photosClosed)
        }
    }

    private func moveOut(_ s: Source, _ l: Source, _ plan: LibraryOut.Plan, _ known: (albums: [Library.Album], titles: [String: String]), to: String, move: Bool, _ d: LibraryOut.Disk, job: Job, photosClosed: () throws -> Void) throws -> String {
        let fm = FileManager.default, low = { (p: String) in p.precomposedStringWithCanonicalMapping.lowercased() }
        let (listed, stacks) = try Lightroom.listed(l.path)
        // what it lists inside the library, by photo: also one that left it, when an older copy of the catalog was put back
        let inside = low(s.path + "/originals/")
        let byKey = Dictionary(listed.filter { $0.hasPrefix(inside) }.map { (String(Catalog.last($0).prefix(36)).uppercased(), $0) }, uniquingKeysWith: { a, _ in a })
        func old(_ i: LibraryOut.Item) -> String? { i.main?.path ?? byKey[i.photo.key] }
        func inCatalog(_ i: LibraryOut.Item) -> Bool { old(i).map { listed.contains(low($0)) } ?? false }
        func out(_ i: LibraryOut.Item) -> Bool { !inCatalog(i) && (i.photo.moved != nil || i.photo.went.map { fm.fileExists(atPath: $0) } == true) }

        var todo = plan.items.filter { !out($0) }
        let before = plan.items.count - todo.count
        // Lightroom's stacks are of one folder: their photos go together
        var dirOf: [Int: String] = [:]
        func stack(_ i: LibraryOut.Item) -> Int? { old(i).flatMap { stacks[low($0)] } }
        func dir(_ i: LibraryOut.Item) -> String {
            let f = LibraryOut.folder(i.photo)
            guard let k = stack(i) else { return f }
            if dirOf[k] == nil { dirOf[k] = f }
            return dirOf[k]!
        }
        var order: [String: Int] = [:]
        for (n, i) in todo.enumerated() { let k = stack(i).map(String.init) ?? i.photo.key; if order[k] == nil { order[k] = n } }
        func rank(_ i: LibraryOut.Item) -> Int { order[stack(i).map(String.init) ?? i.photo.key]! }
        todo = todo.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        var batches: [[LibraryOut.Item]] = []
        for i in todo {
            if let last = batches.last, last.count < 500 || rank(last.last!) == rank(i) { batches[batches.count - 1].append(i) } else { batches.append([i]) }
        }
        if !todo.isEmpty { _ = try Lightroom.addFolders(l.path, to, Set(todo.map(dir))) }

        var m = cat.photos[s.id] ?? [:], done = 0, failed = 0, inRow = 0, taken = listed, kept = 0
        func save() throws { cat.setPhotos(s.id, m); try cat.savePhotos(s.id) }
        /// The places of a photo and of what goes with it: the first name free for all of them.
        func places(_ i: LibraryOut.Item) -> [(from: LibraryOut.File, to: String)] {
            guard let main = i.main else {
                // it is out already: only the catalog has to follow
                return i.photo.went.flatMap { w in fm.fileExists(atPath: w) && !taken.contains(low(w)) ? [(LibraryOut.File(path: w, size: 0), w)] : nil } ?? []
            }
            let (stem, ext) = LibraryOut.name(i.photo, main.path), folder = to + "/" + dir(i) + "/"
            func at(_ base: String) -> [(from: LibraryOut.File, to: String)] {
                let first = base + (ext.isEmpty ? "" : "." + ext)
                return [(main, first)] + LibraryOut.beside(i, first).map { ($0.from, $0.to) }
            }
            // where an interrupted run was putting it
            if let w = i.photo.went {
                let p = at((w as NSString).deletingPathExtension)
                if p.allSatisfy({ x in !taken.contains(low(x.to)) && (!fm.fileExists(atPath: x.to) || LibraryOut.sameFile(x.from.path, x.to) || Videos.identical(x.from.path, x.to) == true) }) { return p }
            }
            var n = 1
            while true {
                let p = at(folder + stem + (n == 1 ? "" : "-\(n)"))
                if Set(p.map { low($0.to) }).count == p.count, p.allSatisfy({ !taken.contains(low($0.to)) && !fm.fileExists(atPath: $0.to) }) { return p }
                n += 1
                if n > 100_000 { return [] }
            }
        }
        func leave(_ from: LibraryOut.File, _ to: String) {
            // only once the other one is there, whole
            guard from.path.hasPrefix(s.path + "/"), from.path != to, fm.fileExists(atPath: from.path) else { return }
            guard let a = try? fm.attributesOfItem(atPath: to), (a[.size] as? NSNumber)?.int64Value == from.size else { kept += 1; return }
            do { try fm.removeItem(atPath: from.path); job.touch(from.path, gone: true) } catch { kept += 1; job.say("Still in the library too: \(from.path) (\(error.localizedDescription))") }
        }

        // the edited versions and the RAW files of pairs are photos of their own in Lightroom, in the same albums
        var extra = 0
        func addExtras(_ items: [(LibraryOut.Item, String)]) throws {
            var more: [Photo] = [], where_: [String: String] = [:], titles = known.titles, also: [String: [String]] = [:], edited: [String] = []
            for (i, w) in items {
                for x in LibraryOut.beside(i, w) where x.what != "live" && fm.fileExists(atPath: x.to) {
                    var p = i.photo; p.key += "#" + x.what; p.orig = Catalog.last(x.to); p.edited = nil; p.went = nil; p.moved = nil; p.w = nil; p.h = nil
                    more.append(p); where_[p.key] = x.to; also[i.photo.key, default: []].append(p.key); titles[p.key] = known.titles[i.photo.key]
                    if x.what == "edited" { edited.append(p.key) }
                }
            }
            guard !more.isEmpty else { return }
            let quiet = Job("")            // Stop waits for the end of these photos
            let base = try Lightroom.addFolders(l.path, to, [])
            let albums = known.albums.compactMap { a -> Library.Album? in let k = a.photos.flatMap { also[$0] ?? [] }; return k.isEmpty ? nil : .init(name: a.name, folders: a.folders, photos: k) }
            extra += try Lightroom.fill(l.path, base: base, more, file: { where_[$0.key] }, titles: titles, albums: albums + (edited.isEmpty ? [] : [.init(name: "Edited in Photos", folders: [], photos: edited)]), job: quiet).added
            for x in quiet.log { job.say(x) }
        }

        for b in batches {
            if job.isCancelled { break }
            try Lightroom.checkClosed(l.path); try photosClosed()
            // where each goes is written before anything is made there
            var ways: [(item: LibraryOut.Item, files: [(from: LibraryOut.File, to: String)])] = []
            for i in b {
                let p = places(i)
                guard !p.isEmpty else { failed += 1; job.say("Left in the library: \(i.photo.orig ?? i.photo.key)"); continue }
                for x in p { taken.insert(low(x.to)) }
                m[i.photo.key]?.went = p[0].to
                ways.append((i, p))
            }
            try save()
            var made: [String: [String]] = [:], ready: [(item: LibraryOut.Item, files: [(from: LibraryOut.File, to: String)])] = []
            func undo(_ k: String) { for f in made[k] ?? [] { try? fm.removeItem(atPath: f) }; made[k] = nil; m[k]?.went = nil }
            for (n, w) in ways.enumerated() {
                let k = w.item.photo.key
                job.step(before + done + n, plan.items.count, w.item.photo.orig ?? "")
                do {
                    try fm.createDirectory(atPath: (w.files[0].to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                    for x in w.files { if try LibraryOut.bring(x.from.path, x.to, move: move, d) { made[k, default: []].append(x.to) } }
                    ready.append(w); inRow = 0
                } catch {
                    undo(k); failed += 1; inRow += 1
                    job.say("Left in the library: \(w.item.photo.orig ?? k): \(error.localizedDescription)")
                    if inRow == 10 {
                        for r in ready { undo(r.item.photo.key) }
                        try save()
                        throw AppError("Stopped after 10 photos in a row could not be written (\(error.localizedDescription)). \(before + done) photos are out, the others are still in the library, and \(l.name) finds them all.")
                    }
                }
            }
            if let x = ready.last { LibraryOut.settle(x.files[0].to) }
            // then the catalog points to them
            let mine = ready.filter { inCatalog($0.item) }
            let now: [String: (old: String, new: String, copy: Bool)]
            do {
                try Lightroom.checkClosed(l.path)
                now = try Lightroom.repoint(l.path, mine.map { (old($0.item)!, $0.files[0].to, false) })
            } catch { for r in ready { undo(r.item.photo.key) }; try? save(); throw error }
            var there: [(item: LibraryOut.Item, files: [(from: LibraryOut.File, to: String)])] = []
            for w in ready {
                let k = w.item.photo.key
                guard !inCatalog(w.item) || now[old(w.item)!] != nil else { undo(k); failed += 1; job.say("Left in the library, Lightroom's catalog could not be changed for it: \(w.item.photo.orig ?? k)"); continue }
                there.append(w)
            }
            do { try addExtras(there.map { ($0.item, $0.files[0].to) }) } catch { try? save(); throw error }
            // only now the originals can go
            for w in there {
                let k = w.item.photo.key
                for x in w.files { job.touch(x.to); if move { leave(x.from, x.to) } }
                m[k]?.moved = isoNow(); done += 1
                if move { m[k]?.file = nil }
            }
            try save()
        }
        // an interrupted run: those out already, with what was still to do for them
        if !job.isCancelled { try addExtras(plan.items.filter { out($0) && $0.photo.moved == nil }.compactMap { i in i.photo.went.map { (i, $0) } }) }
        if move, !job.isCancelled {
            for i in plan.items where out(i) {
                guard let w = i.photo.went, let main = i.main, Videos.identical(main.path, w) == true || LibraryOut.sameFile(main.path, w) else { continue }
                leave(main, w)
                for x in LibraryOut.beside(i, w) where LibraryOut.sameFile(x.from.path, x.to) || Videos.identical(x.from.path, x.to) == true { leave(x.from, x.to) }
            }
        }

        try Lightroom.dropEmptyRoot(l.path, s.path + "/originals/")

        for i in plan.items where !job.isCancelled && out(i) && m[i.photo.key]?.moved == nil { m[i.photo.key]?.moved = isoNow() }
        try save()

        // PhotoCatalog's own tags and decisions follow
        try cat.follow(library: s.id, to: l.id, m.compactMapValues { $0.moved != nil ? $0.went : nil })
        job.say(try Lightroom.read(l, cat: cat, task: job)); try cat.updateSource(l.id) { $0.imported = isoNow() }
        let lists = try listFolders(of: l, job)
        let unopened = plan.items.filter { m[$0.photo.key]?.moved != nil && Lightroom.format(m[$0.photo.key]?.went ?? "") == nil }.count
        let whole = !job.isCancelled && failed == 0
        if whole {
            try cat.updateSource(s.id) { $0.out = to }
            try cat.setHidden(s.id, true)
        }
        if !plan.left.isEmpty {
            job.say("\(plan.left.count) other file\(plan.left.count == 1 ? " stays" : "s stay") only in the library (Recently Deleted, the other frames of bursts and the like):")
            for f in plan.left.prefix(20) { job.say("  " + f) }
        }
        return "\(done) photos \(move ? "moved" : "copied") to \(to)" + (before > 0 ? ", \(before) were there already" : "") + (extra > 0 ? "; also edited versions and RAW files of pairs: \(extra)" : "")
            + (unopened > 0 ? "; not in \(l.name), of types Lightroom doesn't open: \(unopened)" : "")
            + (failed > 0 ? "; \(failed) could not be, and are still in the library (see Details)" : "") + (kept > 0 ? "; \(kept) files are still in the library too" : "")
            + (plan.noEdit > 0 ? "; edited in Photos but without the edited version there, so only the original went: \(plan.noEdit)" : "") + lists
            + (whole ? ". \(l.name) uses them there now; \(s.name) is retired (under Hidden)" : "")
    }
}

extension Catalog {
    /// Photos of a library are now files a Lightroom catalog lists: the tags given here and the decisions not carried out go to those (photo's key → its file).
    func follow(library: String, to lightroom: String, _ files: [String: String]) throws {
        lock.lock(); defer { lock.unlock() }
        var changed = false
        for (k, f) in files {
            let a = Self.id(library, k), b = Self.id(lightroom, f)
            if let t = tags[a], tags[b] == nil { tags[b] = Tagged(id: b, tags: t.tags, at: t.at); changed = true }
            if let d = decisions[a], d.done == nil, decisions[b] == nil { decisions[b] = Decision(id: b, action: d.action, at: d.at, done: nil, by: d.by, loose: d.loose); decisions[a] = nil; changed = true }
        }
        if changed { try saveTags(); try saveDecisions() }
    }
}
