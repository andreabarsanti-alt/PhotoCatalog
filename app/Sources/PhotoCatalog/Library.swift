import Foundation

/// A Photos library at a path (`.photoslibrary`, on this Mac or on a drive), read without Photos: its database is
/// copied (with its journal) to a temporary folder and read there, the originals are read as files. Nothing in the
/// library is ever written. As 1.x did (osxphotos), every visible photo of the library itself is listed: not
/// trashed, not the hidden frames of a burst, not shared-album photos. A photo's key is its UUID; in Photos, when
/// that library is the System Photo Library, its identifier is "<UUID>/L0/001".
enum Library {
    /// Core Data dates count seconds from 2001-01-01 UTC.
    static let epoch2001 = 978_307_200.0

    static func utcLocal(_ seconds: Double, offset: Int?) -> String {
        guard let offset else { return Media.local(Date(timeIntervalSince1970: seconds + epoch2001)) }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: seconds + epoch2001 + Double(offset)))
    }

    /// The library's database, read from a copy: SQLite rewrites a WAL database's index (-shm) even when it only
    /// reads it, so the library's own files are never opened. The copy is kept in the app's cache and used again
    /// while the library's database and journal are unchanged (same size and date), so a big library (gigabytes)
    /// is copied once, not at every import.
    static func openCopy(_ lib: String) throws -> SQLite {
        let db = (lib as NSString).appendingPathComponent("database/Photos.sqlite")
        let fm = FileManager.default
        guard fm.fileExists(atPath: db) else { throw AppError("\(lib) has no database/Photos.sqlite: is it a Photos library (macOS 10.15 or later)?") }
        func stamp(_ p: String) -> String {
            guard let a = try? fm.attributesOfItem(atPath: p) else { return "-" }
            return "\((a[.size] as? NSNumber)?.int64Value ?? 0)@\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        let want = [db, db + "-wal"].map(stamp).joined(separator: " ")
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.andreabarsanti.photocatalog/libraries", isDirectory: true)
        let dir = base.appendingPathComponent(String(format: "%08x", fnv(lib)) + "-" + (lib as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_"))
        let stampFile = dir.appendingPathComponent("source-stamp")
        if (try? String(contentsOf: stampFile, encoding: .utf8)) != want {
            try? fm.removeItem(at: dir)
            let tmp = base.appendingPathComponent("incoming-\(UUID().uuidString)")
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            do {
                for ext in ["", "-wal"] where fm.fileExists(atPath: db + ext) {
                    try fm.copyItem(atPath: db + ext, toPath: tmp.appendingPathComponent("Photos.sqlite" + ext).path)
                }
                try want.write(to: tmp.appendingPathComponent("source-stamp"), atomically: true, encoding: .utf8)
                try fm.moveItem(at: tmp, to: dir)
            } catch { try? fm.removeItem(at: tmp); throw error }
        }
        return try SQLite(dir.appendingPathComponent("Photos.sqlite").path, readOnly: false)
    }

    /// A stable number for a path (FNV-1a), to name its cache folder.
    static func fnv(_ s: String) -> UInt32 {
        var h: UInt32 = 2166136261
        for b in s.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return h
    }

    /// The details of every photo in the library, from its database.
    static func list(_ lib: String) throws -> [Photo] {
        let db = try openCopy(lib)
        var tables = Set<String>()
        try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { if let n = $0.text(0) { tables.insert(n) } }
        func columns(_ t: String) throws -> Set<String> {
            var c = Set<String>(); try db.query("PRAGMA table_info(\(t))") { if let n = $0.text(1) { c.insert(n) } }; return c
        }
        let assetTable = tables.contains("ZASSET") ? "ZASSET" : "ZGENERICASSET"
        guard tables.contains(assetTable) else { throw AppError("\(lib): this Photos library's database is not one PhotoCatalog knows.") }
        let ac = try columns(assetTable)
        let aac = tables.contains("ZADDITIONALASSETATTRIBUTES") ? try columns("ZADDITIONALASSETATTRIBUTES") : []
        let ec = tables.contains("ZEXTENDEDATTRIBUTES") ? try columns("ZEXTENDEDATTRIBUTES") : []
        func a(_ c: String) -> String { ac.contains(c) ? "a.\(c)" : "NULL" }
        func aa(_ c: String) -> String { aac.contains(c) ? "aa.\(c)" : "NULL" }
        func e(_ c: String) -> String { ec.contains(c) ? "e.\(c)" : "NULL" }
        let edited = ac.contains("ZADJUSTMENTSSTATE") ? "a.ZADJUSTMENTSSTATE" : a("ZHASADJUSTMENTS")
        let desc = tables.contains("ZASSETDESCRIPTION") && aac.contains("ZASSETDESCRIPTION")
            ? "(SELECT d.ZLONGDESCRIPTION FROM ZASSETDESCRIPTION d WHERE d.Z_PK = aa.ZASSETDESCRIPTION)" : "NULL"
        var filters = ["a.ZUUID IS NOT NULL"]
        if ac.contains("ZTRASHEDSTATE") { filters.append("a.ZTRASHEDSTATE = 0") }
        if ac.contains("ZVISIBILITYSTATE") { filters.append("a.ZVISIBILITYSTATE = 0") }
        if ac.contains("ZBUNDLESCOPE") { filters.append("a.ZBUNDLESCOPE = 0") }
        let sql = """
            SELECT a.Z_PK, a.ZUUID, \(a("ZDIRECTORY")), \(a("ZFILENAME")), \(a("ZKIND")), \(a("ZKINDSUBTYPE")), \(a("ZWIDTH")), \(a("ZHEIGHT")),
                   \(a("ZDATECREATED")), \(a("ZADDEDDATE")), \(a("ZMODIFICATIONDATE")), \(a("ZLATITUDE")), \(a("ZLONGITUDE")), \(a("ZFAVORITE")),
                   \(a("ZAVALANCHEUUID")), \(edited), \(a("ZUNIFORMTYPEIDENTIFIER")),
                   \(aa("ZORIGINALFILENAME")), \(aa("ZORIGINALFILESIZE")), \(aa("ZORIGINALWIDTH")), \(aa("ZORIGINALHEIGHT")), \(aa("ZTIMEZONEOFFSET")),
                   \(e("ZCAMERAMAKE")), \(e("ZCAMERAMODEL")), \(e("ZLENSMODEL")), \(e("ZFOCALLENGTH")), \(e("ZAPERTURE")), \(e("ZISO")), \(e("ZSHUTTERSPEED")),
                   \(desc), aa.Z_PK
            FROM \(assetTable) a
            LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON aa.ZASSET = a.Z_PK
            \(ec.isEmpty ? "" : "LEFT JOIN ZEXTENDEDATTRIBUTES e ON e.ZASSET = a.Z_PK")
            WHERE \(filters.joined(separator: " AND "))
            """
        // keywords: a join table Z_<n>KEYWORDS (Z_<n>ASSETATTRIBUTES, Z_<m>KEYWORDS) whose numbers change between versions
        var keywords: [Int: [String]] = [:]
        if tables.contains("ZKEYWORD"), let join = tables.first(where: { $0.hasPrefix("Z_") && $0.hasSuffix("KEYWORDS") }) {
            let jc = try columns(join)
            if let attrs = jc.first(where: { $0.hasSuffix("ASSETATTRIBUTES") }), let kw = jc.first(where: { $0.hasSuffix("KEYWORDS") }) {
                try db.query("SELECT j.\(attrs), k.ZTITLE FROM \(join) j JOIN ZKEYWORD k ON k.Z_PK = j.\(kw)") { r in
                    if let i = r.int(0), let t = r.text(1) { keywords[i, default: []].append(t) }
                }
            }
        }
        var out: [Photo] = []
        try db.query(sql) { r in
            guard let uuid = r.text(1) else { return }
            var p = Photo(key: uuid)
            let dir = r.text(2), name = r.text(3)
            p.name = name
            if let dir, let name { p.file = "originals/\(dir)/\(name)" }
            p.video = r.int(4) == 1 ? true : nil
            p.live = r.int(5) == 2 ? true : nil
            p.orig = r.text(17)
            p.type = Media.type(ofUTI: r.text(16), name: p.orig ?? name)
            p.size = r.int(18).map(Int64.init)
            p.w = r.int(19).flatMap { $0 > 0 ? $0 : nil } ?? r.int(6)
            p.h = r.int(20).flatMap { $0 > 0 ? $0 : nil } ?? r.int(7)
            p.taken = r.double(8).map { utcLocal($0, offset: r.int(21)) }
            p.added = r.double(9).map { utcLocal($0, offset: nil) }
            if let m = r.double(10) { p.modified = utcLocal(m, offset: nil); p.mtime = Int64(m + epoch2001) }
            if let la = r.double(11), let lo = r.double(12), la != -180, lo != -180, !(la == 0 && lo == 0) { p.lat = la; p.lon = lo }
            p.favorite = r.int(13) == 1 ? true : nil
            p.burst = (r.text(14)?.isEmpty == false) ? true : nil
            p.edited = r.int(15).map { $0 != 0 }
            p.make = r.text(22); p.model = r.text(23); p.lens = r.text(24)
            p.focal = r.double(25); p.fnum = r.double(26); p.iso = r.int(27); p.exposure = r.double(28)
            p.caption = r.text(29).flatMap { $0.isEmpty ? nil : $0 }
            p.keywords = r.int(30).flatMap { keywords[$0] }
            out.append(p)
        }
        return out
    }

    /// Photos' own rendering of a photo (for a photo kept only in iCloud): the largest JPEG in resources/derivatives.
    static func derivative(_ lib: String, _ p: Photo) -> String? {
        // Photos files both by the first character of the UUID ("originals/9/…", "resources/derivatives/9/…")
        let sub = p.file.map { (($0 as NSString).deletingLastPathComponent as NSString).lastPathComponent } ?? String(p.key.prefix(1))
        let dir = (lib as NSString).appendingPathComponent("resources/derivatives/" + sub)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        let mine = names.filter { $0.hasPrefix(p.key) && ["jpeg", "jpg", "heic"].contains(($0 as NSString).pathExtension.lowercased()) }
            .map { (dir as NSString).appendingPathComponent($0) }
        return mine.max { (size($0) ?? 0) < (size($1) ?? 0) }
    }

    static func size(_ path: String) -> Int64? { (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value }

    /// The file to preview: the original, or Photos' rendering when the original is only in iCloud.
    static func previewFile(_ s: Source, _ p: Photo) -> String? {
        if let f = Place.file(s, p), FileManager.default.fileExists(atPath: f) { return f }
        return derivative(s.path, p)
    }

    /// Reads the library: details from its database, hashes from the originals (Photos' rendering when an original
    /// is only in iCloud). A photo already in the catalog with the same original (name and size) keeps its hashes,
    /// so only new photos are read; photos from a 1.x catalog keep the hashes 1.x computed.
    static func importLibrary(_ s: Source, cat: Catalog, task: Job) throws -> ImportResult {
        guard Place.sourceHere(s) else { throw AppError("\(s.path) can't be read from here (it is on \(Place.label(s, nil))).") }
        task.detail = "Reading the library's database…"
        let list = try list(s.path)
        task.say("\(list.count) photos and videos in \((s.path as NSString).lastPathComponent)")
        var r = ImportResult()
        var m = cat.photos[s.id] ?? [:]
        var todo: [Photo] = []
        let fm = FileManager.default
        // where the original would be (also where Photos keeps its renderings), before dropping those only in iCloud
        let originals = Dictionary(list.map { ($0.key, $0.file) }, uniquingKeysWith: { a, _ in a })
        for var p in list {
            if let f = p.file, !fm.fileExists(atPath: (s.path as NSString).appendingPathComponent(f)) { p.file = nil }
            if let old = m[p.key], old.name == p.name, old.size == p.size || p.size == nil, old.hash != nil || p.video == true {
                p.hash = old.hash; p.hash8 = old.hash8
                if p.make == nil { p.make = old.make; p.model = p.model ?? old.model; p.lens = p.lens ?? old.lens }
                if m[p.key].map({ Self.same($0, p) }) != true { m[p.key] = p }
                r.same += 1
            } else if p.video == true {
                if m[p.key] == nil { r.added += 1 } else { r.changed += 1 }
                m[p.key] = p
            } else { todo.append(p) }
        }
        cat.setPhotos(s.id, m); try cat.savePhotos(s.id)
        task.say("\(r.same) already in the catalog, \(todo.count) to read")
        var nofile = 0
        let chunk = 1000
        var start = 0
        var saved = Date()
        while start < todo.count, !task.isCancelled {
            let slice = Array(todo[start..<min(start + chunk, todo.count)])
            var out = [Photo?](repeating: nil, count: slice.count)
            let lock = NSLock(); var counter = 0
            DispatchQueue.concurrentPerform(iterations: slice.count) { i in
                if task.isCancelled { return }
                var p = slice[i]
                var path = p.file.map { (s.path as NSString).appendingPathComponent($0) }
                if path == nil { var q = p; q.file = originals[p.key] ?? nil; path = Library.derivative(s.path, q) }
                if let path, let read = autoreleasepool(invoking: { Media.read(path: path, key: p.key) }) {
                    p.hash = read.hash; p.hash8 = read.hash8
                    p.make = p.make ?? read.make; p.model = p.model ?? read.model; p.lens = p.lens ?? read.lens
                    p.focal = p.focal ?? read.focal; p.fnum = p.fnum ?? read.fnum; p.iso = p.iso ?? read.iso; p.exposure = p.exposure ?? read.exposure
                }
                lock.lock(); out[i] = p; counter += 1; let c = counter; lock.unlock()
                if c % 20 == 0 { task.step(start + c, todo.count, p.orig ?? p.name ?? "") }
            }
            for p in out.compactMap({ $0 }) {
                if p.hash == nil { nofile += 1 }
                if m[p.key] == nil { r.added += 1 } else { r.changed += 1 }
                m[p.key] = p
            }
            start += slice.count
            task.step(start, todo.count)
            cat.setPhotos(s.id, m)
            if Date().timeIntervalSince(saved) >= Catalog.saveEvery { try? cat.savePhotos(s.id); saved = Date() }
        }
        try cat.savePhotos(s.id)
        if nofile > 0 { task.say("\(nofile) pictures have neither their original nor a rendering in the library (in iCloud only): compared by their details only") }
        if !task.isCancelled {
            let seen = Set(list.map(\.key))
            let gone = Set(m.keys.filter { !seen.contains($0) })
            r.gone = gone.count
            try cat.forget(Set(gone.map { Catalog.id(s.id, $0) }))
        }
        return r
    }

    /// Whether two records say the same (to avoid rewriting unchanged lines).
    static func same(_ a: Photo, _ b: Photo) -> Bool {
        (try? JSON.encoder(pretty: false).encode(a)) == (try? JSON.encoder(pretty: false).encode(b))
    }
}
