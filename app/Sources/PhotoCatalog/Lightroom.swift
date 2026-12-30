import Foundation

/// Lightroom Classic catalogs. A catalog is an index of files the folder sources hold: reading it needs only the
/// .lrcat (a cached copy, never opened in place), not the drives its photos are on. Its entries are matched to
/// folder photos by path (`Place.fileKey`) and give them Lightroom's details (`Catalog.withLightroom`).
/// Writing (marking discards, folders moved) needs Lightroom closed, and the user is asked to back the catalog up.
enum Lightroom {
    /// The collection (and the album in Photos) of the photos to take out of a catalog.
    static let takeOut = "PhotoCatalog: take out"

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
        ORDER BY i.masterImage IS NULL
        """

    /// Reads the catalog's list of files and what Lightroom knows of them. No photo file is opened.
    static func read(_ s: Source, cat: Catalog, task: Job) throws -> String {
        guard Place.sourceHere(s) else { throw AppError("\(s.path) can't be read from here (it is on \(Place.label(s, nil))).") }
        task.detail = "Reading the Lightroom catalog…"
        // a zipped one is unzipped only while it is read: some are gigabytes
        let unzipped = s.isZip ? try unzip(s.path, task) : nil
        defer { if let unzipped { try? FileManager.default.removeItem(at: unzipped.deletingLastPathComponent()) } }
        let db = try unzipped.map { try SQLite($0.path, readOnly: false) } ?? SQLite.cachedCopy(s.path, folder: "lightroom", key: s.path)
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
            // a photo comes after its virtual copies: it is what counts, with their keywords, the highest rating, and edited if one is
            if let c = m[path] {
                let k = p.keywords ?? [], more = (c.keywords ?? []).filter { !k.contains($0) }
                if !more.isEmpty { p.keywords = k + more }
                if let r = c.rating { p.rating = max(r, p.rating ?? r) }
                if c.edited == true { p.edited = true }
            }
            m[path] = p
        }
        // those put in the "take out" collection and still there: they count as out of this catalog
        try? db.query("""
            SELECT rf.absolutePath || f.pathFromRoot || lf.baseName || '.' || lf.extension FROM AgLibraryCollection c
            JOIN AgLibraryCollectionImage ci ON ci.collection = c.id_local JOIN Adobe_images i ON i.id_local = ci.image
            JOIN AgLibraryFile lf ON i.rootFile = lf.id_local JOIN AgLibraryFolder f ON lf.folder = f.id_local
            JOIN AgLibraryRootFolder rf ON f.rootFolder = rf.id_local WHERE c.name = ?
            """, [takeOut]) { r in if let p = r.text(0) { m[p]?.leaving = isoNow() } }
        var roots: [String] = []
        try db.query("SELECT absolutePath FROM AgLibraryRootFolder ORDER BY absolutePath") { if let p = $0.text(0) { roots.append(p) } }
        try cat.setLightroom(s.id, m, roots: roots)
        let matched = m.keys.filter { cat.lightroom.entry[Catalog.id(s.id, $0)] != nil }.count
        let adopted = cat.adoptLightroomDecisions()
        if adopted > 0 { try cat.saveDecisions() }
        return "\(m.count) photos in the catalog, \(matched) of them in the files listed"
            + (m.count > matched ? "; \(m.count - matched) not found there" : "")
            + (adopted > 0 ? "; \(adopted) earlier decisions moved to their folder photos" : "")
    }

    // MARK: zipped catalogs

    static func isZip(_ path: String) -> Bool { (path as NSString).pathExtension.lowercased() == "zip" }

    /// A catalog's name: its file's, without ".lrcat", ".zip" or ".lrcat.zip".
    static func name(_ path: String) -> String {
        let n = ((path as NSString).lastPathComponent as NSString).deletingPathExtension as NSString
        return isZip(path) && n.pathExtension.lowercased() == "lrcat" ? n.deletingPathExtension : n as String
    }

    /// Refuses a zip that does not hold exactly one catalog. (Finder's zips have a "._" file for each, in __MACOSX.)
    static func checkZip(_ path: String) throws {
        let name = (path as NSString).lastPathComponent, r = try runCommand("/usr/bin/unzip", ["-Z1", path])
        guard r.status <= 1 else { throw AppError("\(name) can't be read: it is not a zip file, or it is damaged.") }     // 1: only a warning
        let n = r.output.split(separator: "\n").filter { f in
            f.lowercased().hasSuffix(".lrcat") && !f.hasPrefix("__MACOSX/") && !(f.split(separator: "/").last ?? "").hasPrefix("._")
        }.count
        guard n == 1 else { throw AppError(n == 0 ? "There is no Lightroom catalog (.lrcat) in \(name)." : "There are \(n) Lightroom catalogs in \(name): PhotoCatalog reads a zip with only one.") }
    }

    /// Takes only the .lrcat out of a zip, into a new folder of the app's cache (the caller deletes that folder). A backup's
    /// other files can be many gigabytes.
    private static func unzip(_ path: String, _ task: Job) throws -> URL {
        try checkZip(path)
        task.detail = "Unzipping the Lightroom catalog…"
        let fm = FileManager.default, base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.andreabarsanti.photocatalog/unzipped", isDirectory: true)
        // left there when the app was stopped while reading
        for old in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let d = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < Date().addingTimeInterval(-86400) { try? fm.removeItem(at: old) }
        }
        let dir = base.appendingPathComponent(UUID().uuidString), out = dir.appendingPathComponent("catalog.lrcat")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            guard fm.createFile(atPath: out.path, contents: nil) else { throw AppError("Can't write in \(dir.path).") }
            let file = try FileHandle(forWritingTo: out)
            defer { try? file.close() }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            // to a file of ours, whatever its name in the zip; -P: never asks for a password
            p.arguments = ["-P", "", "-p", "-C", path, "*.lrcat", "-x", "__MACOSX/*", "._*", "*/._*"]
            p.standardInput = FileHandle.nullDevice; p.standardOutput = file; p.standardError = FileHandle.nullDevice
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus <= 1 else {
                throw AppError("Can't unzip \((path as NSString).lastPathComponent): " + (p.terminationStatus == 50 ? "the disk is full." : p.terminationStatus == 82 ? "it has a password." : "it is damaged, or can't be read (unzip error \(p.terminationStatus))."))
            }
        } catch { try? fm.removeItem(at: dir); throw error }
        return out
    }

    // MARK: writing

    /// Lightroom keeps its catalog open (and a .lock file next to it) while it runs. A zipped one is never written.
    static func checkClosed(_ path: String) throws {
        guard !isZip(path) else { throw AppError("\((path as NSString).lastPathComponent) is a zipped catalog: it is only read, never changed.") }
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
            ORDER BY i.masterImage IS NULL
            """) { r in if let p = r.text(0), let i = r.int(1) { ids[p] = i } }       // the photo, not one of its virtual copies
        let targets = paths.compactMap { ids[$0] }
        try db.query("BEGIN")
        do {
            // rows as Lightroom writes them; only the columns this catalog's version has (they change between versions)
            let now = Date().timeIntervalSinceReferenceDate
            if keyword {
                // every keyword is inside a root one without a name; one of this name there, else the only one of this name anywhere
                var kw: Int?, root: Int?, rootPath = "", nested: [Int] = []
                try db.query("SELECT id_local, genealogy FROM AgLibraryKeyword WHERE name IS NULL AND parent IS NULL") { root = $0.int(0); rootPath = $0.text(1) ?? "" }
                try db.query("SELECT id_local, parent FROM AgLibraryKeyword WHERE lc_name = ?", [name.lowercased()]) { r in
                    if r.int(1) == root { kw = r.int(0) } else if r.int(1) != nil, let i = r.int(0) { nested.append(i) }
                }
                if kw == nil, nested.count == 1 { kw = nested[0] }
                if kw == nil {
                    kw = try insert(db, "AgLibraryKeyword", [("id_global", UUID().uuidString), ("dateCreated", now), ("genealogy", ""), ("imageCountCache", -1),
                                                             ("lastApplied", now), ("lc_name", name.lowercased()), ("name", name), ("parent", root)])
                    try db.query("UPDATE AgLibraryKeyword SET genealogy = ? WHERE id_local = ?", [rootPath + genealogy(kw!), kw!])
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
    /// its folders get a root folder of their own at `new`. Folders that then are the same place as others in the
    /// catalog are joined with them, so none is listed twice. Returns how many folders now point to the new place.
    static func moveFolder(_ catalogPath: String, from old: String, to new: String) throws -> Int {
        let db = try SQLite(catalogPath, readOnly: false)
        let o = trim(old).precomposedStringWithCanonicalMapping, n = trim(new)
        let ol = o.lowercased()
        var roots: [(id: Int, path: String)] = []
        try db.query("SELECT id_local, absolutePath FROM AgLibraryRootFolder") { r in if let i = r.int(0), let p = r.text(1) { roots.append((i, p)) } }
        func rootId(_ path: String) -> Int? { roots.first { $0.path.precomposedStringWithCanonicalMapping.lowercased() == path.precomposedStringWithCanonicalMapping.lowercased() }?.id }
        var moved = 0
        var touched = Set<Int>()
        try db.query("BEGIN")
        do {
            for r in roots {
                let a = trim(r.path).precomposedStringWithCanonicalMapping, al = a.lowercased()
                if al == ol || al.hasPrefix(ol + "/") {
                    // the whole root folder moved
                    let to = n + String(a.dropFirst(o.count)) + "/"
                    if let other = roots.first(where: { $0.id == rootId(to) }), other.id != r.id {
                        // the catalog has that place already: one root folder for both (unless that one moves too)
                        let ot = trim(other.path).precomposedStringWithCanonicalMapping.lowercased()
                        var n = 0
                        try db.query("SELECT count(*) FROM AgLibraryFolder WHERE rootFolder = ?", [r.id]) { n = $0.int(0) ?? 0 }
                        guard ot != ol, !ot.hasPrefix(ol + "/"), try joinRoot(db, r.id, into: other.id, at: "") else {
                            throw AppError("\((catalogPath as NSString).lastPathComponent) already has a folder at \(to): fix it in Lightroom.")
                        }
                        moved += n
                        touched.insert(other.id)
                        continue
                    }
                    try db.query("UPDATE AgLibraryRootFolder SET absolutePath = ?, name = ?, relativePathFromCatalog = NULL WHERE id_local = ?",
                                 [to, (trim(to) as NSString).lastPathComponent, r.id])
                    touched.insert(r.id)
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
                    let places = folders.map { ($0.0, String($0.1.precomposedStringWithCanonicalMapping.dropFirst(rel.count))) }
                    guard try place(db, places, in: target!) else {
                        throw AppError("\((catalogPath as NSString).lastPathComponent) already lists photos with the same names in \(to): fix it in Lightroom.")
                    }
                    for (i, sub) in places where sub.isEmpty { try db.query("UPDATE AgLibraryFolder SET parentId = NULL WHERE id_local = ?", [i]) }
                    touched.insert(target!)
                    moved += folders.count
                }
            }
            try joinNested(db, touched)
            try db.query("COMMIT")
        } catch { try? db.query("ROLLBACK"); throw error }
        return moved
    }

    /// Photos whose file is also elsewhere, maybe under another name: the catalog points to that copy. Only the file's folder and name change, so edits, virtual
    /// copies, keywords and collections stay. Folders the catalog has not are added, with those above them up to the root folder, as Lightroom does.
    /// Where the catalog has the photo at `to` too, and `merge` allows it, the one at `from` becomes a virtual copy of that one, with all it has (its own
    /// virtual copies too), and its file's row goes: nothing done to either is lost.
    /// Left as they are: photos the catalog has not at `from`, or has at `to` too without `merge`, and those stacked with photos that would not go with them (a
    /// stack is of one folder). All in one transaction. Returns those changed: the `from` asked → the old and new path as the catalog writes them.
    static func repoint(_ catalogPath: String, _ moves: [(from: String, to: String, merge: Bool)]) throws -> [String: (old: String, new: String, copy: Bool)] {
        func norm(_ p: String) -> String { p.precomposedStringWithCanonicalMapping.lowercased() }
        func dir(_ p: String) -> String { (p as NSString).deletingLastPathComponent + "/" }
        let db = try SQLite(catalogPath, readOnly: false)
        var out: [String: (old: String, new: String, copy: Bool)] = [:]
        try db.query("BEGIN IMMEDIATE")
        do {
            var roots: [(id: Int, path: String)] = [], folders: [String: (id: Int, path: String)] = [:]
            try db.query("SELECT id_local, absolutePath FROM AgLibraryRootFolder") { r in if let i = r.int(0), let p = r.text(1) { roots.append((i, p)) } }
            try db.query("SELECT f.id_local, rf.absolutePath || f.pathFromRoot FROM AgLibraryFolder f JOIN AgLibraryRootFolder rf ON f.rootFolder = rf.id_local") { r in
                if let i = r.int(0), let p = r.text(1) { folders[norm(p)] = (i, p) } }
            var names: [Int: [String: (id: Int, name: String)]] = [:]          // folder → its files
            func files(_ folder: Int) throws -> [String: (id: Int, name: String)] {
                if let n = names[folder] { return n }
                var n: [String: (id: Int, name: String)] = [:]
                try db.query("SELECT id_local, baseName || '.' || extension FROM AgLibraryFile WHERE folder = ?", [folder]) { r in if let i = r.int(0), let t = r.text(1) { n[norm(t)] = (i, t) } }
                names[folder] = n
                return n
            }
            var chosen: [Int: (from: String, old: String, name: String, to: String, new: String, twin: (file: Int, image: Int)?)] = [:]       // file → where it goes (a folder)
            for m in moves {
                let name = norm((m.from as NSString).lastPathComponent)
                let new = (m.to as NSString).lastPathComponent
                guard let f = folders[norm(dir(m.from))], let x = try files(f.id)[name] else { continue }
                var twin: (file: Int, image: Int)?
                if let there = folders[norm(dir(m.to))] {
                    if there.id == f.id, norm(new) == name { continue }
                    if let t = try files(there.id)[norm(new)] {
                        guard m.merge else { continue }
                        var masters: [Int] = []
                        try db.query("SELECT id_local FROM Adobe_images WHERE rootFile = ? AND masterImage IS NULL", [t.id]) { if let i = $0.int(0) { masters.append(i) } }
                        guard masters.count == 1 else { continue }
                        twin = (t.id, masters[0])
                    }
                }
                chosen[x.id] = (m.from, f.path + x.name, x.name, dir(m.to), new, twin)
            }
            // a stack goes whole or not at all
            var stacks: [Int: Set<Int>] = [:]
            try db.query("SELECT s.stack, i.rootFile FROM AgLibraryFolderStackImage s JOIN Adobe_images i ON i.id_local = s.image") { r in
                if let s = r.int(0), let f = r.int(1) { stacks[s, default: []].insert(f) } }
            var again = true
            while again {
                again = false
                for s in stacks.values where s.contains(where: { chosen[$0] != nil }) && Set(s.map { chosen[$0].map { norm($0.to) } ?? "" }).count > 1 {
                    for f in s { chosen[f] = nil }
                    again = true
                }
            }
            var added = Set<Int>()
            func folder(_ path: String) throws -> (id: Int, path: String) {
                if let f = folders[norm(path)] { return f }
                func add(_ root: Int, _ rel: String, _ full: String) throws -> (id: Int, path: String) {
                    let i = try insert(db, "AgLibraryFolder", [("id_global", UUID().uuidString), ("parentId", nil), ("pathFromRoot", rel), ("rootFolder", root), ("visibility", nil)])
                    folders[norm(full)] = (i, full)
                    return (i, full)
                }
                guard let r = roots.filter({ norm(path).hasPrefix(norm($0.path)) }).max(by: { $0.path.count < $1.path.count }) else {
                    let i = try insert(db, "AgLibraryRootFolder", [("id_global", UUID().uuidString), ("absolutePath", path), ("name", (trim(path) as NSString).lastPathComponent), ("relativePathFromCatalog", nil)])
                    roots.append((i, path)); added.insert(i)
                    return try add(i, "", path)
                }
                if norm(path) == norm(r.path) { return try add(r.id, "", r.path) }
                // the folder above first; written as the catalog has that one
                let above = try folder(dir(trim(path))), full = above.path + (trim(path) as NSString).lastPathComponent + "/"
                let rel = String(full.precomposedStringWithCanonicalMapping.dropFirst(r.path.precomposedStringWithCanonicalMapping.count))
                return try add(r.id, rel, full)
            }
            // named as Lightroom named the others here ("Copy 1", in its language)
            var word = "Copy"
            if chosen.values.contains(where: { $0.twin != nil }) {
                try db.query("""
                    SELECT substr(copyName, 1, length(copyName) - 2) FROM Adobe_images WHERE masterImage IS NOT NULL AND copyName GLOB '?* [0-9]' GROUP BY 1 ORDER BY count(*) DESC LIMIT 1
                    """) { if let w = $0.text(0) { word = w } }
            }
            let now = Date().timeIntervalSinceReferenceDate
            for (id, c) in chosen {
                let f = try folder(c.to)
                if let t = c.twin {
                    var used = Set<String>(), images: [(id: Int, name: String?)] = [], n = 1
                    try db.query("SELECT copyName FROM Adobe_images WHERE rootFile = ?", [t.file]) { if let c = $0.text(0) { used.insert(c) } }
                    try db.query("SELECT id_local, copyName FROM Adobe_images WHERE rootFile = ? ORDER BY masterImage IS NOT NULL, id_local", [id]) { r in if let i = r.int(0) { images.append((i, r.text(1))) } }
                    for i in images {
                        var name = i.name ?? ""
                        if name.isEmpty || used.contains(name) { while used.contains("\(word) \(n)") { n += 1 }; name = "\(word) \(n)" }
                        used.insert(name)
                        try db.query("UPDATE Adobe_images SET rootFile = ?, masterImage = ?, copyName = ?, copyCreationTime = CASE WHEN masterImage IS NULL THEN ? ELSE copyCreationTime END, sidecarStatus = 0 WHERE id_local = ?",
                                     [t.file, t.image, name, now, i.id])
                    }
                    try db.query("DELETE FROM AgLibraryFile WHERE id_local = ?", [id])
                    out[c.from] = (c.old, f.path + c.new, true)
                    continue
                }
                try db.query("UPDATE AgLibraryFile SET folder = ? WHERE id_local = ?", [f.id, id])
                if norm(c.new) != norm(c.name) {
                    // `originalFilename` stays: it is the name it was imported with
                    let e = (c.new as NSString).pathExtension
                    try db.query("UPDATE AgLibraryFile SET baseName = ?, extension = ?, idx_filename = ?, lc_idx_filename = ?, lc_idx_filenameExtension = ? WHERE id_local = ?",
                                 [(c.new as NSString).deletingPathExtension, e, c.new, c.new.lowercased(), e.lowercased(), id])
                }
                out[c.from] = (c.old, f.path + (norm(c.new) == norm(c.name) ? c.name : c.new), false)
            }
            try joinNested(db, added)
            // one real photo behind every virtual copy, of a file the catalog has; else nothing is changed
            for t in Set(chosen.values.compactMap { $0.twin?.file }) {
                var real = 0, copies = 0, row = 0
                try db.query("""
                    SELECT coalesce(sum(i.masterImage IS NULL), 0), coalesce(sum(m.id_local IS NOT NULL AND m.masterImage IS NULL AND m.rootFile = i.rootFile), 0) - count(i.masterImage)
                    FROM Adobe_images i LEFT JOIN Adobe_images m ON m.id_local = i.masterImage WHERE i.rootFile = ?
                    """, [t]) { real = $0.int(0) ?? 0; copies = $0.int(1) ?? -1 }
                try db.query("SELECT count(*) FROM AgLibraryFile WHERE id_local = ?", [t]) { row = $0.int(0) ?? 0 }
                guard real == 1, copies == 0, row == 1 else { throw AppError("A virtual copy would be without its photo: the catalog was not changed.") }
            }
            try db.query("COMMIT")
        } catch { try? db.query("ROLLBACK"); throw error }
        return out
    }

    /// Root folders inside another one that lists the folder they are in, or others in it (one of the two is in `changed`) become folders
    /// of that one: Lightroom would show the same folder twice.
    private static func joinNested(_ db: SQLite, _ changed: Set<Int>) throws {
        var touched = changed, gone = Set<Int>()
        var roots: [(id: Int, path: String)] = []
        try db.query("SELECT id_local, absolutePath FROM AgLibraryRootFolder ORDER BY length(absolutePath), id_local") { r in
            if let i = r.int(0), let p = r.text(1) { roots.append((i, trim(p).precomposedStringWithCanonicalMapping + "/")) } }
        for (k, inner) in roots.enumerated() {
            for outer in roots[..<k] where !gone.contains(outer.id) && (touched.contains(inner.id) || touched.contains(outer.id)) {
                guard inner.path != outer.path, inner.path.lowercased().hasPrefix(outer.path.lowercased()) else { continue }
                let rel = String(inner.path.dropFirst(outer.path.count))
                let parent = (rel as NSString).deletingLastPathComponent
                var known = parent.isEmpty, exact = false, at = rel
                try db.query("SELECT pathFromRoot FROM AgLibraryFolder WHERE rootFolder = ?", [outer.id]) { r in
                    guard let p = r.text(0) else { return }
                    let q = p.precomposedStringWithCanonicalMapping
                    // written as the outer one has it; the parent may be listed only by what is in it
                    if q.lowercased() == rel.lowercased() { known = true; exact = true; at = p }
                    else if !exact, !parent.isEmpty, q.lowercased().hasPrefix((parent + "/").lowercased()) {
                        known = true; at = String(q.prefix(parent.count + 1)) + (rel as NSString).lastPathComponent + "/"
                    }
                }
                if known, try joinRoot(db, inner.id, into: outer.id, at: at) { gone.insert(inner.id); touched.insert(outer.id); break }
            }
        }
    }

    /// The folders of a root folder go into another one, at `rel` ("" or "a/b/"), and the emptied root folder goes. False
    /// (nothing changed) when both list a photo of the same name in the same folder.
    private static func joinRoot(_ db: SQLite, _ root: Int, into target: Int, at rel: String) throws -> Bool {
        var folders: [(Int, String)] = []
        try db.query("SELECT id_local, pathFromRoot FROM AgLibraryFolder WHERE rootFolder = ?", [root]) { r in
            if let i = r.int(0) { folders.append((i, rel + (r.text(1) ?? ""))) } }
        guard try place(db, folders, in: target) else { return false }
        try db.query("DELETE FROM AgLibraryRootFolder WHERE id_local = ?", [root])
        return true
    }

    /// Puts folders at these paths of a root folder. Where it has one already, the photos go to that one and the
    /// other row goes. False (nothing changed) when the two list a photo of the same name.
    private static func place(_ db: SQLite, _ folders: [(Int, String)], in root: Int) throws -> Bool {
        func norm(_ p: String) -> String { p.precomposedStringWithCanonicalMapping.lowercased() }
        let moving = Set(folders.map(\.0))
        var have: [String: Int] = [:]
        try db.query("SELECT id_local, pathFromRoot FROM AgLibraryFolder WHERE rootFolder = ?", [root]) { r in
            if let i = r.int(0), !moving.contains(i) { have[norm(r.text(1) ?? "")] = i } }
        for (i, p) in folders {
            guard let there = have[norm(p)] else { continue }
            var same = 0
            try db.query("""
                SELECT count(*) FROM AgLibraryFile a JOIN AgLibraryFile b ON a.lc_idx_filename = b.lc_idx_filename
                WHERE a.folder = ? AND b.folder = ?
                """, [i, there]) { same = $0.int(0) ?? 0 }
            if same > 0 { return false }
        }
        // what else belongs to a folder (not in every version of the catalog)
        var others: [(String, String)] = []
        for (t, c) in [("AgFolderContent", "containingFolder"), ("AgLibraryFolderLabel", "folder"), ("AgLibraryFolderFavorite", "folder")] {
            try db.query("SELECT 1 FROM pragma_table_info(?) WHERE name = ?", [t, c]) { _ in others.append((t, c)) }
        }
        for (i, p) in folders {
            guard let there = have[norm(p)] else {
                try db.query("UPDATE AgLibraryFolder SET rootFolder = ?, pathFromRoot = ? WHERE id_local = ?", [root, p, i])
                continue
            }
            try db.query("UPDATE AgLibraryFile SET folder = ? WHERE folder = ?", [there, i])
            for (t, c) in others {
                try db.query("UPDATE OR IGNORE \(t) SET \(c) = ? WHERE \(c) = ?", [there, i])
                try db.query("DELETE FROM \(t) WHERE \(c) = ?", [i])     // the folder that stays has its own
            }
            try db.query("UPDATE AgLibraryFolder SET parentId = ? WHERE parentId = ?", [there, i])
            try db.query("DELETE FROM AgLibraryFolder WHERE id_local = ?", [i])
        }
        return true
    }

    static func trim(_ p: String) -> String { p.hasSuffix("/") && p.count > 1 ? String(p.dropLast()) : p }

    /// The Lightroom catalogs (the hidden ones too) with entries inside the folder at `path` (a folder source before it moved), and how many.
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
        for l in cat.sources.values where l.kind == .lightroom && l.hidden != true {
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
}
