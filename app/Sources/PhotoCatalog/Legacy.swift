import Foundation

/// Brings a 1.x catalog (PhotoCatalog.db, SQLite) into this catalog: its sources, every photo with the details and
/// hashes 1.x read, and its decisions. The .db is copied and read; it is never changed. Sources already in the
/// catalog (same kind and path) are reused; photos already in the catalog with a hash keep theirs. Photos from 1.x
/// have no file date (`mtime`): the next import of their source keeps their hashes when the file's size is the same.
/// 1.x duplicate groups are not brought: Find duplicates makes them again.
enum Legacy {
    struct Result { var sources = 0, newSources = 0, photos = 0, kept = 0, decisions = 0, skipped = 0 }

    static func importCatalog(_ dbPath: String, into cat: Catalog, task: Job) throws -> String {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("photocatalog-1x-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        task.detail = "Copying \((dbPath as NSString).lastPathComponent)…"
        for ext in ["", "-wal", "-shm"] where fm.fileExists(atPath: dbPath + ext) {
            try fm.copyItem(atPath: dbPath + ext, toPath: tmp.appendingPathComponent("catalog.db" + ext).path)
        }
        let db = try SQLite(tmp.appendingPathComponent("catalog.db").path, readOnly: false)
        var tables = Set<String>()
        try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { if let n = $0.text(0) { tables.insert(n) } }
        guard tables.contains("photos") else { throw AppError("\(dbPath) is not a PhotoCatalog 1.x catalog (it has no photos table).") }
        var res = Result()

        // 1.x sources: (type, path). Photos rows name their source by `source_catalog` (a folder, an .lrcat, or the
        // library's database/Photos.sqlite).
        struct Old { var type: String; var path: String }
        var olds: [Old] = []
        if tables.contains("sources") {
            try db.query("SELECT source_type, source_path FROM sources") { r in
                if let t = r.text(0), let p = r.text(1) { olds.append(Old(type: t, path: p)) }
            }
        }
        try db.query("SELECT DISTINCT source_type, source_catalog FROM photos WHERE source_catalog IS NOT NULL") { r in
            guard let t = r.text(0), let c = r.text(1) else { return }
            let p = libraryPath(c)
            if !olds.contains(where: { $0.type == t && $0.path == p }) { olds.append(Old(type: t, path: p)) }
        }

        // matching sources of this catalog, or new ones
        var sid: [String: String] = [:]          // "type|path" → source id
        cat.lock.lock()
        for o in olds {
            let kind: SourceKind
            switch o.type { case "Folder": kind = .folder; case "Lightroom": kind = .lightroom; case "MacPhotos": kind = .library; default: continue }
            let path = (o.path as NSString).standardizingPath
            let machine = Place.machine(for: path)
            if let s = cat.sources.values.first(where: { $0.kind == kind && $0.path == path && $0.machine == machine }) {
                sid[o.type + "|" + o.path] = s.id
            } else {
                var s = Source(id: "S" + String(UUID().uuidString.prefix(8)).lowercased(), kind: kind, path: path, name: "", machine: machine,
                               user: Machine.user, added: isoNow())
                let base = (path as NSString).lastPathComponent
                s.name = kind == .folder ? base : (base as NSString).deletingPathExtension
                if let v = Place.volume(path) { s.name += " (\(v))" }
                try cat.addSource(s)
                sid[o.type + "|" + o.path] = s.id
                res.newSources += 1
            }
            res.sources += 1
        }
        cat.lock.unlock()
        task.say("\(res.sources) sources (\(res.newSources) new)")

        // photos
        var total = 0
        try db.query("SELECT COUNT(*) FROM photos") { total = $0.int(0) ?? 0 }
        var cols = Set<String>()
        try db.query("PRAGMA table_info(photos)") { if let n = $0.text(1) { cols.insert(n) } }
        let wanted = ["id", "source_file", "source_type", "source_catalog", "file_name", "original_filename", "file_type", "file_size",
                      "image_width", "image_height", "date_original", "date_created", "date_modified", "make", "model", "lens_model",
                      "focal_length", "aperture", "iso", "shutter_speed", "latitude", "longitude", "perceptual_hash", "perceptual_hash_small",
                      "caption", "keywords", "has_adjustments", "mp_uuid", "mp_favorite", "mp_is_live", "mp_is_burst",
                      "lr_rating", "lr_pick", "lr_color_labels", "lr_white_balance", "lr_grayscale"]
        let select = wanted.map { cols.contains($0) ? $0 : "NULL" }.joined(separator: ", ")
        var bySource: [String: [String: Photo]] = [:]
        var pidOf: [Int: String] = [:]          // 1.x photo id → photo id here
        var n = 0
        try db.query("SELECT \(select) FROM photos") { r in
            n += 1
            if n % 2000 == 0 { task.step(n, total, "Reading photos") }
            guard let file = r.text(1), let type = r.text(2) else { res.skipped += 1; return }
            let catalog = r.text(3) ?? ""
            guard let s = sid[type + "|" + libraryPath(catalog)] ?? sid.first(where: { $0.key.hasPrefix(type + "|") && file.hasPrefix(String($0.key.dropFirst(type.count + 1)) + "/") })?.value,
                  let src = cat.sources[s] else { res.skipped += 1; return }
            var key: String
            var p = Photo(key: "")
            switch src.kind {
            case .folder:
                guard file.hasPrefix(src.path + "/") else { res.skipped += 1; return }
                key = String(file.dropFirst(src.path.count + 1))
            case .library:
                guard let u = r.text(27) else { res.skipped += 1; return }
                key = u
                if file.hasPrefix(src.path + "/") { p.file = String(file.dropFirst(src.path.count + 1)) }
            default: key = file
            }
            p.key = key
            p.name = r.text(4); p.orig = r.text(5)
            p.type = r.text(6).map { $0.uppercased() == "JPG" ? "JPEG" : $0.uppercased() }
            p.video = Media.videoTypes.contains(p.type ?? "") ? true : nil
            p.size = r.int(7).map(Int64.init); p.w = r.int(8); p.h = r.int(9)
            p.taken = r.text(10).map { String($0.prefix(19)) }
            p.added = r.text(11).map { String($0.prefix(19)) }
            p.modified = r.text(12).map { String($0.prefix(19)) }
            p.make = r.text(13); p.model = r.text(14); p.lens = r.text(15)
            p.focal = r.double(16); p.fnum = r.double(17); p.iso = r.int(18); p.exposure = r.double(19)
            p.lat = r.double(20); p.lon = r.double(21)
            p.hash = r.text(22).flatMap { $0.isEmpty ? nil : $0 }; p.hash8 = r.text(23).flatMap { $0.isEmpty ? nil : $0 }
            p.caption = r.text(24).flatMap { $0.isEmpty ? nil : $0 }
            p.keywords = r.text(25).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) }.flatMap { $0.isEmpty ? nil : $0 }
            p.edited = r.int(26).map { $0 != 0 }
            p.favorite = r.int(28) == 1 ? true : nil; p.live = r.int(29) == 1 ? true : nil; p.burst = r.int(30) == 1 ? true : nil
            p.rating = r.int(31); p.pick = r.int(32); p.color = r.text(33).flatMap { $0.isEmpty ? nil : $0 }
            p.wb = r.text(34); p.gray = r.int(35).map { $0 != 0 }
            bySource[s, default: [:]][key] = p
            if let id = r.int(0) { pidOf[id] = Catalog.id(s, key) }
        }
        task.step(total, total, "Saving")
        cat.lock.lock()
        for (s, ps) in bySource {
            var m = cat.photos[s] ?? [:]
            for (k, p) in ps {
                if let old = m[k], old.hash != nil || old.video == true { res.kept += 1; continue }
                m[k] = p; res.photos += 1
            }
            cat.setPhotos(s, m)
            try cat.savePhotos(s)
        }
        // decisions (1.x: photo_id, action, decided_at)
        if tables.contains("decisions") {
            try db.query("SELECT photo_id, action, decided_at FROM decisions") { r in
                guard let i = r.int(0), let id = pidOf[i], let a = r.text(1), a == "keep" || a == "discard", cat.decisions[id] == nil else { return }
                let at = r.text(2).map { $0.replacingOccurrences(of: " ", with: "T") + ($0.hasSuffix("Z") ? "" : "Z") } ?? isoNow()
                cat.decisions[id] = Decision(id: id, action: a, at: at, done: nil)
                res.decisions += 1
            }
            try cat.saveDecisions()
        }
        cat.lock.unlock()
        let hashed = bySource.values.reduce(0) { $0 + $1.values.filter { $0.hash != nil }.count }
        task.say("\(res.photos) photos added (\(hashed) with their 1.x hash), \(res.kept) already in the catalog kept as they are"
                 + (res.skipped > 0 ? ", \(res.skipped) skipped" : "") + ", \(res.decisions) decisions")
        return "\(res.photos) photos from \(res.sources) sources" + (res.decisions > 0 ? ", \(res.decisions) decisions" : "")
    }

    /// 1.x names a Photos library's photos by its database (".../X.photoslibrary/database/Photos.sqlite").
    static func libraryPath(_ p: String) -> String {
        if let r = p.range(of: ".photoslibrary/", options: .backwards) { return String(p[..<r.lowerBound]) + ".photoslibrary" }
        return p
    }
}
