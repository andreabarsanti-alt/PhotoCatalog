import Foundation

/// Lightroom Classic catalogs. A catalog is an index of files the folder sources hold: reading it needs only the
/// .lrcat (a cached copy, never opened in place), not the drives its photos are on. Its entries are matched to
/// folder photos by path (`Place.fileKey`) and give them Lightroom's details (`Catalog.withLightroom`).
/// Writing (marking discards, folders moved) needs Lightroom closed, and the user is asked to back the catalog up.
enum Lightroom {
    static let query = """
        SELECT rf.absolutePath || f.pathFromRoot || lf.baseName || '.' || lf.extension,
               i.fileWidth, i.fileHeight, i.captureTime, i.rating, i.colorLabels, i.pick,
               cam.value, lens.value, exif.focalLength, exif.aperture, exif.isoSpeedRating, exif.shutterSpeed,
               exif.gpsLatitude, exif.gpsLongitude,
               (SELECT GROUP_CONCAT(kw.name, char(31)) FROM AgLibraryKeywordImage kwi JOIN AgLibraryKeyword kw ON kwi.tag = kw.id_local
                 WHERE kwi.image = i.id_local),
               dev.whiteBalance, dev.grayscale, dev.hasDevelopAdjustments
        FROM Adobe_images i
        JOIN AgLibraryFile lf ON i.rootFile = lf.id_local
        JOIN AgLibraryFolder f ON lf.folder = f.id_local
        JOIN AgLibraryRootFolder rf ON f.rootFolder = rf.id_local
        LEFT JOIN AgHarvestedExifMetadata exif ON i.id_local = exif.image
        LEFT JOIN AgInternedExifCameraModel cam ON exif.cameraModelRef = cam.id_local
        LEFT JOIN AgInternedExifLens lens ON exif.lensRef = lens.id_local
        LEFT JOIN Adobe_imageDevelopSettings dev ON i.id_local = dev.image
        WHERE rf.absolutePath IS NOT NULL AND lf.baseName IS NOT NULL
        """

    /// Reads the catalog's list of files and what Lightroom knows of them. No photo file is opened.
    static func read(_ s: Source, cat: Catalog, task: Job) throws -> String {
        guard Place.sourceHere(s) else { throw AppError("\(s.path) can't be read from here (it is on \(Place.label(s, nil))).") }
        task.detail = "Reading the Lightroom catalog…"
        let db = try SQLite.cachedCopy(s.path, folder: "lightroom", key: s.path)
        var m: [String: Photo] = [:]
        try db.query(query) { r in
            guard let path = r.text(0) else { return }
            var p = Photo(key: path)
            p.name = (path as NSString).lastPathComponent
            p.type = Media.type(ofExtension: (path as NSString).pathExtension)
            p.video = Media.videoTypes.contains(p.type ?? "") ? true : nil
            p.w = r.int(1); p.h = r.int(2)
            p.taken = r.text(3).map { String($0.prefix(19)) }
            p.rating = r.int(4); p.color = r.text(5).flatMap { $0.isEmpty ? nil : $0 }; p.pick = r.int(6)
            p.model = r.text(7); p.lens = r.text(8); p.focal = r.double(9); p.fnum = r.double(10)
            p.iso = r.int(11); p.exposure = r.double(12); p.lat = r.double(13); p.lon = r.double(14)
            p.keywords = r.text(15).map { $0.split(separator: "\u{1F}").map(String.init) }
            p.wb = r.text(16); p.gray = r.int(17).map { $0 != 0 }; p.edited = r.int(18).map { $0 != 0 }
            m[path] = p
        }
        var roots: [String] = []
        try db.query("SELECT absolutePath FROM AgLibraryRootFolder ORDER BY absolutePath") { if let p = $0.text(0) { roots.append(p) } }
        try cat.setLightroom(s.id, m, roots: roots)
        let matched = m.keys.filter { cat.lightroom.entry[Catalog.id(s.id, $0)] != nil }.count
        let adopted = cat.adoptLightroomDecisions()
        if adopted > 0 { try cat.saveDecisions() }
        return "\(m.count) photos in the catalog, \(matched) of them in folder sources"
            + (m.count > matched ? "; \(m.count - matched) in no folder source" : "")
            + (adopted > 0 ? "; \(adopted) earlier decisions moved to their folder photos" : "")
    }

    // MARK: writing

    /// Lightroom keeps its catalog open (and a .lock file next to it) while it runs.
    static func checkClosed(_ path: String) throws {
        let running = !((try? runCommand("/usr/bin/pgrep", ["-x", "Adobe Lightroom Classic"]).output) ?? "").isEmpty
        if running || FileManager.default.fileExists(atPath: path + ".lock") {
            throw AppError("Quit Lightroom Classic first: it keeps \((path as NSString).lastPathComponent) open.")
        }
    }

    /// A copy of the catalog next to it, in "PhotoCatalog Backups", named with the date. Returns its path.
    static func backup(_ path: String) throws -> String {
        let dir = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent("PhotoCatalog Backups")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HHmmss"
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let dest = (dir as NSString).appendingPathComponent("\(stem) \(f.string(from: Date())).lrcat")
        try FileManager.default.copyItem(atPath: path, toPath: dest)
        for ext in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: path + ext) { try? FileManager.default.copyItem(atPath: path + ext, toPath: dest + ext) }
        return dest
    }

    /// Opens the catalog to change it: Lightroom closed, backed up first when asked. Returns the backup's path.
    static func prepare(_ path: String, backup wanted: Bool, job: Job) throws -> String? {
        try checkClosed(path)
        job.touch(path)         // about to change
        guard wanted else { return nil }
        let b = try backup(path)
        job.touch(b)
        job.say("Backed up \((path as NSString).lastPathComponent) to \(b)")
        return b
    }

    /// Puts the photos at these paths in a collection (or gives them a keyword) of that name. Returns how many of
    /// the paths the catalog has.
    static func mark(_ catalogPath: String, paths: [String], name: String, keyword: Bool) throws -> Int {
        let db = try SQLite(catalogPath, readOnly: false)
        var ids: [String: Int] = [:]
        try db.query("""
            SELECT rf.absolutePath || f.pathFromRoot || lf.baseName || '.' || lf.extension, i.id_local FROM Adobe_images i
            JOIN AgLibraryFile lf ON i.rootFile = lf.id_local JOIN AgLibraryFolder f ON lf.folder = f.id_local
            JOIN AgLibraryRootFolder rf ON f.rootFolder = rf.id_local
            """) { r in if let p = r.text(0), let i = r.int(1) { ids[p] = i } }
        let targets = paths.compactMap { ids[$0] }
        try db.query("BEGIN")
        do {
            // rows as Lightroom writes them; only the columns this catalog's version has (they change between versions)
            let now = Date().timeIntervalSinceReferenceDate
            if keyword {
                var kw: Int?
                try db.query("SELECT id_local FROM AgLibraryKeyword WHERE name = ? AND parent IS NULL", [name]) { kw = $0.int(0) }
                if kw == nil {
                    kw = try insert(db, "AgLibraryKeyword", [("id_global", UUID().uuidString), ("dateCreated", now), ("genealogy", ""), ("imageCountCache", -1),
                                                             ("lastApplied", now), ("lc_name", name.lowercased()), ("name", name), ("parent", nil)])
                    try db.query("UPDATE AgLibraryKeyword SET genealogy = ? WHERE id_local = ?", [genealogy(kw!), kw!])
                }
                var already = Set<Int>()
                try db.query("SELECT image FROM AgLibraryKeywordImage WHERE tag = ?", [kw!]) { if let i = $0.int(0) { already.insert(i) } }
                for img in targets where !already.contains(img) { _ = try insert(db, "AgLibraryKeywordImage", [("image", img), ("tag", kw!)]) }
            } else {
                var col: Int?
                try db.query("SELECT id_local FROM AgLibraryCollection WHERE name = ? AND parent IS NULL AND creationId = 'com.adobe.ag.library.collection'", [name]) { col = $0.int(0) }
                if col == nil {
                    col = try insert(db, "AgLibraryCollection", [("id_global", UUID().uuidString), ("creationId", "com.adobe.ag.library.collection"), ("genealogy", ""),
                                                                 ("imageCount", -1), ("name", name), ("parent", nil), ("systemOnly", 0.0)])
                    try db.query("UPDATE AgLibraryCollection SET genealogy = ? WHERE id_local = ?", [genealogy(col!), col!])
                }
                var already = Set<Int>()
                try db.query("SELECT image FROM AgLibraryCollectionImage WHERE collection = ?", [col!]) { if let i = $0.int(0) { already.insert(i) } }
                for img in targets where !already.contains(img) {
                    _ = try insert(db, "AgLibraryCollectionImage", [("collection", col!), ("image", img), ("pick", 0.0), ("positionInCollection", nil)])
                }
            }
            try db.query("COMMIT")
        } catch { try? db.query("ROLLBACK"); throw error }
        return targets.count
    }

    /// Inserts a row with the values of the columns the table has (catalogs of other Lightroom versions differ). Returns its id.
    static func insert(_ db: SQLite, _ table: String, _ values: [(String, Any?)]) throws -> Int {
        var cols = Set<String>()
        try db.query("PRAGMA table_info(\(table))") { if let c = $0.text(1) { cols.insert(c) } }
        let v = values.filter { cols.contains($0.0) }
        try db.query("INSERT INTO \(table) (\(v.map(\.0).joined(separator: ", "))) VALUES (\(v.map { _ in "?" }.joined(separator: ", ")))", v.map(\.1))
        return db.lastId
    }

    /// Lightroom's genealogy of a top-level item: "/" + digits of the id + the id (id 123 → "/3123").
    static func genealogy(_ id: Int) -> String { "/\(String(id).count)\(id)" }

    /// The folder at `old` is now at `new`: the catalog's folders there point to the new place, as Lightroom's
    /// "Find Missing Folder" would do. A root folder at or inside `old` moves; when `old` is inside a root folder,
    /// its folders get a root folder of their own at `new`. Returns how many folders now point to the new place.
    static func moveFolder(_ catalogPath: String, from old: String, to new: String) throws -> Int {
        let db = try SQLite(catalogPath, readOnly: false)
        let o = trim(old).precomposedStringWithCanonicalMapping, n = trim(new)
        let ol = o.lowercased()
        var roots: [(id: Int, path: String)] = []
        try db.query("SELECT id_local, absolutePath FROM AgLibraryRootFolder") { r in if let i = r.int(0), let p = r.text(1) { roots.append((i, p)) } }
        func rootId(_ path: String) -> Int? { roots.first { $0.path.precomposedStringWithCanonicalMapping.lowercased() == path.precomposedStringWithCanonicalMapping.lowercased() }?.id }
        var moved = 0
        try db.query("BEGIN")
        do {
            for r in roots {
                let a = trim(r.path).precomposedStringWithCanonicalMapping, al = a.lowercased()
                if al == ol || al.hasPrefix(ol + "/") {
                    // the whole root folder moved
                    let to = n + String(a.dropFirst(o.count)) + "/"
                    if let other = rootId(to), other != r.id { throw AppError("\((catalogPath as NSString).lastPathComponent) already has a folder at \(to): fix it in Lightroom.") }
                    try db.query("UPDATE AgLibraryRootFolder SET absolutePath = ?, name = ?, relativePathFromCatalog = NULL WHERE id_local = ?",
                                 [to, (trim(to) as NSString).lastPathComponent, r.id])
                    try db.query("SELECT count(*) FROM AgLibraryFolder WHERE rootFolder = ?", [r.id]) { moved += $0.int(0) ?? 0 }
                } else if ol.hasPrefix(al + "/") {
                    // a folder inside this root moved: its folders go to a root folder at the new place
                    let rel = String(o.dropFirst(a.count + 1)) + "/", rl = rel.lowercased()
                    var folders: [(Int, String)] = []
                    try db.query("SELECT id_local, pathFromRoot FROM AgLibraryFolder WHERE rootFolder = ?", [r.id]) { x in
                        if let i = x.int(0), let p = x.text(1), p.precomposedStringWithCanonicalMapping.lowercased().hasPrefix(rl) { folders.append((i, p)) } }
                    guard !folders.isEmpty else { continue }
                    let to = n + "/"
                    var target = rootId(to)
                    if target == nil {
                        try db.query("INSERT INTO AgLibraryRootFolder (id_global, absolutePath, name, relativePathFromCatalog) VALUES (?, ?, ?, NULL)",
                                     [UUID().uuidString.uppercased(), to, (n as NSString).lastPathComponent])
                        target = db.lastId
                        roots.append((target!, to))
                    }
                    for (i, p) in folders {
                        let sub = String(p.precomposedStringWithCanonicalMapping.dropFirst(rel.count))
                        try db.query("UPDATE AgLibraryFolder SET rootFolder = ?, pathFromRoot = ? WHERE id_local = ?", [target!, sub, i])
                        if sub.isEmpty { try db.query("UPDATE AgLibraryFolder SET parentId = NULL WHERE id_local = ?", [i]) }
                    }
                    moved += folders.count
                }
            }
            try db.query("COMMIT")
        } catch { try? db.query("ROLLBACK"); throw error }
        return moved
    }

    static func trim(_ p: String) -> String { p.hasSuffix("/") && p.count > 1 ? String(p.dropLast()) : p }

    /// The Lightroom catalogs with entries inside the folder at `path` (a folder source before it moved), and how many.
    /// `marked`: count the discards already moved away and marked too (they are still in the catalog).
    static func entriesInside(_ cat: Catalog, folder s: Source, marked: Bool = true) -> [(Source, Int)] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let probe = Photo(key: "x")
        guard let k = Place.fileKey(s, probe) else { return [] }
        let prefix = String(k.dropLast(1))      // "<machine>:<path>/" or "<path>/"
        return cat.sources.values.filter { $0.kind == .lightroom }.compactMap { l in
            let n = (cat.photos[l.id] ?? [:]).values.filter { (marked || $0.marked == nil) && Place.fileKey(l, $0)?.hasPrefix(prefix) == true }.count
            return n > 0 ? (l, n) : nil
        }.sorted { $0.0.name < $1.0.name }
    }

    /// `entriesInside` (marked discards left out) of every folder source at once, by catalog name: each entry is looked
    /// up by the folders above it, so many folders cost no more than one.
    static func insideCounts(_ cat: Catalog) -> [String: [String: Int]] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var folders: [String: [String]] = [:]       // folder path (as fileKey writes it) → sources
        for s in cat.sources.values where s.kind == .folder { if let k = Place.fileKey(s, Photo(key: "x")) { folders[String(k.dropLast(2)), default: []].append(s.id) } }
        var out: [String: [String: Int]] = [:]
        guard !folders.isEmpty else { return out }
        for l in cat.sources.values where l.kind == .lightroom {
            var byDir: [String: Int] = [:]
            for p in (cat.photos[l.id] ?? [:]).values where p.marked == nil {
                if let k = Place.fileKey(l, p), let i = k.lastIndex(of: "/") { byDir[String(k[..<i]), default: 0] += 1 }
            }
            for (dir, n) in byDir {
                var d = Substring(dir)
                while !d.isEmpty {
                    for s in folders[String(d)] ?? [] { out[s, default: [:]][l.name, default: 0] += n }
                    guard let i = d.lastIndex(of: "/") else { break }
                    d = d[..<i]
                }
            }
        }
        return out
    }

    /// A folder's subfolder whose files a catalog lists at another place, matched by folder name and file names:
    /// a copy, or the place Lightroom's folder was moved to. `copy`: the user said it is a copy.
    struct Namesake: Encodable { var source: String; var dir: String; var folder: String; var catalog: String; var name: String
        var path: String; var files: Int; var of: Int; var copy: Bool
        var ids: [String] = []          // the folder photos whose names the catalog's folder has
        enum CodingKeys: String, CodingKey { case source, dir, folder, catalog, name, path, files, of, copy } }

    /// For every folder source: its subfolders whose photos no catalog lists by path, but a catalog lists files of the
    /// same names in a folder of the same name elsewhere (at least 80% of them, either way).
    static func namesakes(_ cat: Catalog) -> [String: [Namesake]] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        if let c = cat.namesakeCache { return c }
        let c = findNamesakes(cat); cat.namesakeCache = c
        return c
    }

    private static func findNamesakes(_ cat: Catalog) -> [String: [Namesake]] {
        let low = { (x: String) in x.precomposedStringWithCanonicalMapping.lowercased() }
        let last = { (d: String) in low(((d.hasSuffix("/") ? String(d.dropLast()) : d) as NSString).lastPathComponent) }
        // catalogs' folders, by their name: (catalog, absolute dir) → file names
        var lrDirs: [String: [(String, String)]] = [:], names: [String: Set<String>] = [:]
        for l in cat.sources.values where l.kind == .lightroom {
            for (k, p) in cat.photos[l.id] ?? [:] where p.marked == nil {
                let d = (k as NSString).deletingLastPathComponent, key = l.id + "|" + d
                if names[key] == nil { lrDirs[last(d), default: []].append((l.id, d)) }
                names[key, default: []].insert(low((k as NSString).lastPathComponent))
            }
        }
        guard !lrDirs.isEmpty else { return [:] }
        let byPath = cat.lightroom.folder
        let folders = cat.sources.values.filter { $0.kind == .folder }, sources = cat.sources, photos = cat.photos
        let found = NSLock()
        nonisolated(unsafe) var out: [String: [Namesake]] = [:]
        DispatchQueue.concurrentPerform(iterations: folders.count) { n in
            let s = folders[n]
            var mine: [Namesake] = []
            // folder → its photos no catalog lists; only the folders a catalog has one of the same name for
            var byDir: [String: [String]] = [:], wanted: [String: Bool] = [:]
            for k in (photos[s.id] ?? [:]).keys {
                let d = k.utf8.lastIndex(of: 47).map { String(k[..<$0]) } ?? ""
                let w: Bool
                if let known = wanted[d] { w = known } else { w = lrDirs[d.isEmpty ? last(s.path) : last(d)] != nil; wanted[d] = w }
                if w, byPath[Catalog.id(s.id, k)] == nil { byDir[d, default: []].append(k) }
            }
            for (d, list) in byDir {
                let folderName = d.isEmpty ? last(s.path) : last(d)
                let keys = Dictionary(list.map { (low(($0 as NSString).lastPathComponent), $0) }, uniquingKeysWith: { min($0, $1) }), files = Set(keys.keys)
                for (lid, ld) in lrDirs[folderName] ?? [] {
                    let theirs = names[lid + "|" + ld] ?? []
                    let common = files.intersection(theirs), n = common.count
                    guard n > 0, n * 5 >= files.count * 4 || (n >= 10 && n * 5 >= theirs.count * 4) else { continue }
                    let full = d.isEmpty ? s.path : (s.path as NSString).appendingPathComponent(d)
                    let copy = s.copies?.contains { $0.dir == d && $0.catalog == lid && trim($0.path) == trim(ld) } ?? false
                    mine.append(Namesake(source: s.id, dir: d, folder: full, catalog: lid, name: sources[lid]?.name ?? "",
                                                           path: ld, files: n, of: files.count, copy: copy,
                                                           ids: common.compactMap { keys[$0] }.map { Catalog.id(s.id, $0) }))
                }
            }
            if !mine.isEmpty { found.lock(); out[s.id] = mine; found.unlock() }
        }
        return out.mapValues { $0.sorted { ($0.dir, $0.name) < ($1.dir, $1.name) } }
    }

    /// Per catalog: its entries no folder source has, by root folder (marked discards left out).
    struct Missing: Encodable { var root: String; var photos: Int; var exists: Bool; var source: String? }
    static func missing(_ cat: Catalog, _ l: Source) -> (missing: [Missing], marked: Int, inFolders: Int) {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let entry = cat.lightroom.entry
        var by: [String: Int] = [:], marked = 0, inFolders = 0
        let roots = (l.roots ?? []).sorted { $0.count > $1.count }
        for (k, p) in cat.photos[l.id] ?? [:] {
            if p.marked != nil { marked += 1; continue }
            if entry[Catalog.id(l.id, k)] != nil { inFolders += 1; continue }
            let root = roots.first { k.hasPrefix($0) } ?? ((k as NSString).deletingLastPathComponent + "/")
            by[root, default: 0] += 1
        }
        let reachable = l.machine == Machine.name
        let out = by.map { root, n -> Missing in
            let r = trim(root)
            let onDrive = Place.volume(r) != nil
            let exists = (onDrive || reachable) && FileManager.default.fileExists(atPath: r)
            // a folder source that holds that place already (its files are gone, or not imported yet)
            let src = cat.sources.values.first { s in s.kind == .folder && (r == s.path || r.hasPrefix(s.path + "/")) && (onDrive || s.machine == l.machine) }
            return Missing(root: r, photos: n, exists: exists, source: src?.name)
        }.sorted { $0.photos > $1.photos }
        return (out, marked, inFolders)
    }
}
