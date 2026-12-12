import Foundation
import SQLite3
import Photos
import AppKit

/// What a long task reports and how it is stopped.
final class Job: @unchecked Sendable {
    let lock = NSLock()
    var title: String
    var done = 0, total = 0
    var detail = ""
    var log: [String] = []
    var cancelled = false
    var finished = false
    var error: String?
    var result: String?
    init(_ title: String) { self.title = title }

    func step(_ done: Int, _ total: Int, _ detail: String = "") { lock.lock(); self.done = done; self.total = total; if !detail.isEmpty { self.detail = detail }; lock.unlock() }
    func say(_ s: String) { lock.lock(); log.append(s); if log.count > 500 { log.removeFirst(log.count - 500) }; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

struct ImportResult { var added = 0, changed = 0, same = 0, gone = 0, failed = 0
    var text: String { "\(added) new, \(changed) changed, \(same) unchanged" + (gone > 0 ? ", \(gone) no longer there" : "") + (failed > 0 ? ", \(failed) unreadable" : "") }
}

enum Importer {
    static var workers: Int { max(2, min(ProcessInfo.processInfo.activeProcessorCount, 8)) }

    /// Reads files in parallel; `existing` photos whose size and date are unchanged are kept as they are (resume).
    /// Saves at most once a minute (Catalog.saveEvery) so an interrupted import continues where it stopped.
    static func readFiles(_ items: [(path: String, key: String)], into cat: Catalog, source: String, task: Job,
                          base: (String) -> Photo? = { _ in nil }) -> ImportResult {
        var r = ImportResult()
        var m = cat.photos[source] ?? [:]
        var todo: [(String, String)] = []
        var detailsOnly = Set<String>()     // unchanged files read by an older version: details again, hashes kept
        let fm = FileManager.default
        var adopted = 0, refreshed = 0
        for (path, key) in items {
            if let old = m[key], let a = try? fm.attributesOfItem(atPath: path),
               (a[.size] as? NSNumber)?.int64Value == old.size, old.hash != nil || old.video == true {
                let mtime = (a[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970) }
                if mtime == old.mtime || old.mtime == nil {     // unchanged; no mtime: from a 1.x catalog, same size
                    var p = old
                    if old.mtime == nil { p.mtime = mtime; adopted += 1 }
                    if (old.v ?? 1) < Media.detailsVersion {
                        if old.taken == nil { detailsOnly.insert(key); todo.append((path, key)); continue }
                        if let c = a[.creationDate] as? Date { p.added = Media.local(c) }
                        p.v = Media.detailsVersion; refreshed += 1
                    }
                    m[key] = p; r.same += 1; continue
                }
            }
            todo.append((path, key))
        }
        if adopted + refreshed > 0 { cat.setPhotos(source, m); try? cat.savePhotos(source) }
        task.say("\(items.count) files: \(r.same + detailsOnly.count) already in the catalog" + (adopted > 0 ? " (\(adopted) as 1.x read them)" : "")
                 + ", \(todo.count - detailsOnly.count) to read" + (detailsOnly.isEmpty ? "" : "; \(detailsOnly.count) with no capture date: their details are read again"))
        let before = m
        let chunk = 2000
        var start = 0
        var saved = Date()
        while start < todo.count, !task.isCancelled {
            let slice = Array(todo[start..<min(start + chunk, todo.count)])
            var out = [Photo?](repeating: nil, count: slice.count)
            let outLock = NSLock()
            var counter = 0
            DispatchQueue.concurrentPerform(iterations: slice.count) { i in
                if task.isCancelled { return }
                let again = detailsOnly.contains(slice[i].1)
                var p = autoreleasepool { Media.read(path: slice[i].0, key: slice[i].1, hashing: !again) }
                if again, var q = p, let old = before[slice[i].1] { q.hash = old.hash; q.hash8 = old.hash8; q.mtime = q.mtime ?? old.mtime; p = q }
                if var q = p, let b = base(slice[i].1) { merge(&q, from: b); p = q }
                if var q = p, let old = before[slice[i].1], old.sent != nil { q.sent = old.sent; p = q }     // still added to Photos
                outLock.lock(); out[i] = p; counter += 1; let c = counter; outLock.unlock()
                if c % 20 == 0 { task.step(start + c, todo.count, (slice[i].0 as NSString).lastPathComponent) }
            }
            for (i, p) in out.enumerated() {
                guard let p else { if !task.isCancelled { r.failed += 1; task.say("Unreadable: \(slice[i].0)") }; continue }
                if detailsOnly.contains(p.key) { r.same += 1 } else if m[p.key] == nil { r.added += 1 } else { r.changed += 1 }
                m[p.key] = p
            }
            start += slice.count
            task.step(start, todo.count)
            cat.setPhotos(source, m)
            if Date().timeIntervalSince(saved) >= Catalog.saveEvery { try? cat.savePhotos(source); saved = Date() }
        }
        if !todo.isEmpty { try? cat.savePhotos(source) }
        return r
    }

    /// Fills what the file did not say from what the catalog (Lightroom) knows.
    static func merge(_ p: inout Photo, from b: Photo) {
        p.taken = p.taken ?? b.taken; p.model = p.model ?? b.model; p.lens = p.lens ?? b.lens
        p.focal = p.focal ?? b.focal; p.fnum = p.fnum ?? b.fnum; p.iso = p.iso ?? b.iso; p.exposure = p.exposure ?? b.exposure
        p.lat = p.lat ?? b.lat; p.lon = p.lon ?? b.lon; p.w = p.w ?? b.w; p.h = p.h ?? b.h
        p.keywords = b.keywords ?? p.keywords; p.edited = b.edited; p.rating = b.rating; p.pick = b.pick
        p.color = b.color; p.wb = b.wb; p.gray = b.gray
    }

    // MARK: folder

    static func importFolder(_ s: Source, cat: Catalog, task: Job) throws -> ImportResult {
        guard Place.sourceHere(s) else { throw AppError("\(s.path) can't be read from here (it is on \(Place.label(s, nil))).") }
        task.detail = "Listing files…"
        var items: [(String, String)] = []
        let root = URL(fileURLWithPath: s.path)
        let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        let prefix = root.standardizedFileURL.path + "/"
        while let u = en?.nextObject() as? URL {
            if task.isCancelled { break }
            let e = u.pathExtension.lowercased()
            guard Media.imageExtensions.contains(e) || Media.videoExtensions.contains(e) else { continue }
            let p = u.standardizedFileURL.path
            items.append((p, p.hasPrefix(prefix) ? String(p.dropFirst(prefix.count)) : u.lastPathComponent))
            if items.count % 500 == 0 { task.detail = "Listing files… \(items.count)" }
        }
        var r = readFiles(items, into: cat, source: s.id, task: task)
        if !task.isCancelled {
            let keys = Set(items.map(\.1))
            let gone = Set((cat.photos[s.id] ?? [:]).keys.filter { !keys.contains($0) })
            r.gone = gone.count
            try cat.forget(Set(gone.map { Catalog.id(s.id, $0) }))
        }
        return r
    }

    // MARK: Lightroom

    static let lightroomQuery = """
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

    static func importLightroom(_ s: Source, cat: Catalog, task: Job) throws -> ImportResult {
        guard Place.sourceHere(s) else { throw AppError("\(s.path) can't be read from here (it is on \(Place.label(s, nil))).") }
        task.detail = "Reading the Lightroom catalog…"
        // A copy: Lightroom catalogs are WAL databases, which SQLite can't open read-only without writing their index
        // (-shm) next to them, and Lightroom may hold them open.
        let db = try SQLite.cachedCopy(s.path, folder: "lightroom", key: s.path)
        var known: [String: Photo] = [:]
        try db.query(lightroomQuery) { r in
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
            known[path] = p
        }
        task.say("\(known.count) photos in the Lightroom catalog")
        // Files this Mac can reach are read (hashes, size); the others keep what the catalog says.
        var reachable: [(String, String)] = [], unreachable = 0
        var m = cat.photos[s.id] ?? [:]
        for (path, p) in known {
            let onDrive = Place.volume(path) != nil
            if (onDrive || s.machine == Machine.name) && FileManager.default.fileExists(atPath: path) { reachable.append((path, path)) }
            else { unreachable += 1; var q = p; if let old = m[path] { q.hash = old.hash; q.hash8 = old.hash8; q.size = old.size; q.mtime = old.mtime }; m[path] = q }
        }
        cat.setPhotos(s.id, m)
        if unreachable > 0 { task.say("\(unreachable) files not reachable now (drive not connected?): catalog details only") }
        var r = readFiles(reachable, into: cat, source: s.id, task: task, base: { known[$0] })
        // Keep catalog details fresh for unchanged files too
        var m2 = cat.photos[s.id] ?? [:]
        for (path, _) in reachable { if var p = m2[path], let b = known[path] { merge(&p, from: b); m2[path] = p } }
        if !task.isCancelled {
            let gone = Set(m2.keys.filter { known[$0] == nil })
            r.gone = gone.count
            cat.setPhotos(s.id, m2)
            try cat.savePhotos(s.id)
            try cat.forget(Set(gone.map { Catalog.id(s.id, $0) }))
        } else { cat.setPhotos(s.id, m2); try cat.savePhotos(s.id) }
        return r
    }

    // MARK: Photos library

    static func photosAccess(write: Bool = false) throws {
        let level: PHAccessLevel = .readWrite
        var st = PHPhotoLibrary.authorizationStatus(for: level)
        if st == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            PHPhotoLibrary.requestAuthorization(for: level) { s in st = s; sem.signal() }
            sem.wait()
        }
        guard st == .authorized || (!write && st == .limited) else {
            throw AppError("PhotoCatalog has no access to Photos. Allow it in System Settings → Privacy & Security → Photos, then try again.")
        }
    }

    static func importPhotos(_ s: Source, cat: Catalog, task: Job, download: Bool = false) throws -> ImportResult {
        guard Place.sourceHere(s) else { throw AppError("This Photos library is on \(Place.label(s, nil)); import it there.") }
        try photosAccess()
        task.detail = "Reading the Photos library…"
        let opts = PHFetchOptions(); opts.includeHiddenAssets = true
        let assets = PHAsset.fetchAssets(with: opts)
        var list: [PHAsset] = []; list.reserveCapacity(assets.count)
        assets.enumerateObjects { a, _, _ in list.append(a) }
        task.say("\(list.count) photos and videos in the Photos library")
        var r = ImportResult()
        var m = cat.photos[s.id] ?? [:]
        let seen = Set(list.map(\.localIdentifier))
        let manager = PHImageManager.default()
        var saved = Date()
        let chunk = 1000
        var start = 0
        while start < list.count, !task.isCancelled {
            let slice = Array(list[start..<min(start + chunk, list.count)])
            var out = [Photo?](repeating: nil, count: slice.count)
            let outLock = NSLock()
            DispatchQueue.concurrentPerform(iterations: slice.count) { i in
                if task.isCancelled { return }
                let a = slice[i]
                let mod = a.modificationDate.map { Int64($0.timeIntervalSince1970) }
                outLock.lock(); let old = m[a.localIdentifier]; outLock.unlock()
                if let old, old.mtime == mod, old.hash != nil || old.video == true { return }
                let p: Photo = autoreleasepool {
                    var p = Photo(key: a.localIdentifier)
                    let res = PHAssetResource.assetResources(for: a)
                    let orig = res.first { [.photo, .video, .audio].contains($0.type) } ?? res.first
                    p.orig = orig?.originalFilename
                    p.type = Media.type(ofUTI: orig?.uniformTypeIdentifier, name: orig?.originalFilename)
                    if let o = orig, o.responds(to: NSSelectorFromString("fileSize")) { p.size = (o.value(forKey: "fileSize") as? NSNumber)?.int64Value }
                    p.edited = res.contains { $0.type == .adjustmentData || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }
                    p.video = a.mediaType == .video ? true : nil
                    p.w = a.pixelWidth; p.h = a.pixelHeight
                    p.taken = a.creationDate.map(Media.local)
                    p.modified = a.modificationDate.map(Media.local)
                    p.mtime = mod
                    if let l = a.location { p.lat = l.coordinate.latitude; p.lon = l.coordinate.longitude }
                    p.favorite = a.isFavorite ? true : nil
                    p.burst = a.representsBurst ? true : nil
                    p.live = a.mediaSubtypes.contains(.photoLive) ? true : nil
                    if a.mediaType == .image, let img = image(a, manager, size: 256, network: download) { Media.addHashes(&p, img) }
                    return p
                }
                outLock.lock(); out[i] = p; outLock.unlock()
            }
            for p in out.compactMap({ $0 }) { if m[p.key] == nil { r.added += 1 } else { r.changed += 1 }; m[p.key] = p }
            start += slice.count
            task.step(start, list.count, "Photos library")
            cat.setPhotos(s.id, m)
            if Date().timeIntervalSince(saved) >= Catalog.saveEvery { try? cat.savePhotos(s.id); saved = Date() }
        }
        try? cat.savePhotos(s.id)
        r.same = list.count - r.added - r.changed
        if !task.isCancelled {
            let gone = Set(m.keys.filter { !seen.contains($0) })
            r.gone = gone.count
            try cat.forget(Set(gone.map { Catalog.id(s.id, $0) }))
        }
        let nohash = (cat.photos[s.id] ?? [:]).values.filter { $0.hash == nil && $0.video != true }.count
        if nohash > 0 { task.say("\(nohash) pictures have no preview on this Mac (in iCloud only) and could not be compared by their content") }
        return r
    }

    /// A small picture of an asset (the original, unedited version when Photos has it).
    static func image(_ a: PHAsset, _ manager: PHImageManager, size: Int, network: Bool) -> CGImage? {
        func get(_ v: PHImageRequestOptionsVersion) -> CGImage? {
            let o = PHImageRequestOptions()
            o.isSynchronous = true; o.deliveryMode = .highQualityFormat; o.resizeMode = .fast
            o.version = v; o.isNetworkAccessAllowed = network
            var out: CGImage?
            manager.requestImage(for: a, targetSize: CGSize(width: size, height: size), contentMode: .aspectFit, options: o) { img, _ in
                out = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            return out
        }
        return get(.original) ?? get(.current)
    }
}

// MARK: - A small SQLite wrapper (Lightroom catalogs)

final class SQLite {
    var db: OpaquePointer?
    init(_ path: String, readOnly: Bool) throws {
        // A WAL database (Lightroom catalogs are) needs a -shm file beside it even to read, so in a folder this user
        // can't write (another user's catalog) SQLite fails with "unable to open database file". With no -wal file
        // the database is complete on disk and can be read as immutable; with one, its owner's app has it open.
        var query = readOnly ? "?mode=ro" : ""
        let dir = (path as NSString).deletingLastPathComponent
        if readOnly && !FileManager.default.isWritableFile(atPath: dir) {
            let wal = (try? FileManager.default.attributesOfItem(atPath: path + "-wal")[.size] as? Int) ?? nil
            if let wal, wal > 0 {
                throw AppError("Can't read \(path) now: it is open in another app (close Lightroom in the account that owns it), and this user can't write to its folder.")
            }
            query = "?immutable=1"
        }
        let uri = "file:" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path) + query
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_URI
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK else {
            defer { sqlite3_close(db) }
            throw AppError("Can't open \(path): \(String(cString: sqlite3_errmsg(db)))")
        }
        sqlite3_busy_timeout(db, 3000)
    }
    deinit { sqlite3_close(db) }

    /// A database read from a copy: SQLite rewrites a WAL database's index (-shm) even when it only reads it, and
    /// can't open one read-only without it, so the original's files are never opened. The copy (with its journal) is
    /// kept in the app's cache under `folder` and used again while the original and its journal are unchanged (same
    /// size and date), so a big database (gigabytes) is copied once, not at every import.
    static func cachedCopy(_ path: String, folder: String, key: String) throws -> SQLite {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { throw AppError("\(path) doesn't exist (moved or renamed?).") }
        func stamp(_ p: String) -> String {
            guard let a = try? fm.attributesOfItem(atPath: p) else { return "-" }
            return "\((a[.size] as? NSNumber)?.int64Value ?? 0)@\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        let want = [path, path + "-wal"].map(stamp).joined(separator: " ")
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.andreabarsanti.photocatalog/\(folder)", isDirectory: true)
        let dir = base.appendingPathComponent(String(format: "%08x", fnv(key)) + "-" + (key as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_"))
        let name = (path as NSString).lastPathComponent
        let stampFile = dir.appendingPathComponent("source-stamp")
        if (try? String(contentsOf: stampFile, encoding: .utf8)) != want || !fm.fileExists(atPath: dir.appendingPathComponent(name).path) {
            try? fm.removeItem(at: dir)
            let tmp = base.appendingPathComponent("incoming-\(UUID().uuidString)")
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            do {
                for ext in ["", "-wal"] where fm.fileExists(atPath: path + ext) {
                    try fm.copyItem(atPath: path + ext, toPath: tmp.appendingPathComponent(name + ext).path)
                }
                try want.write(to: tmp.appendingPathComponent("source-stamp"), atomically: true, encoding: .utf8)
                try fm.moveItem(at: tmp, to: dir)
            } catch {
                try? fm.removeItem(at: tmp)
                throw AppError("Can't copy \(path) to read it: \(error.localizedDescription)")
            }
        }
        return try SQLite(dir.appendingPathComponent(name).path, readOnly: false)
    }

    /// A stable number for a path (FNV-1a), to name its cache folder.
    static func fnv(_ s: String) -> UInt32 {
        var h: UInt32 = 2166136261
        for b in s.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return h
    }

    struct Row {
        let st: OpaquePointer?
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(st, i) == SQLITE_NULL }
        func text(_ i: Int32) -> String? { isNull(i) ? nil : sqlite3_column_text(st, i).map { String(cString: $0) } }
        func int(_ i: Int32) -> Int? { isNull(i) ? nil : Int(sqlite3_column_int64(st, i)) }
        func double(_ i: Int32) -> Double? { isNull(i) ? nil : sqlite3_column_double(st, i) }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    func query(_ sql: String, _ args: [Any?] = [], _ each: (Row) throws -> Void = { _ in }) throws {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw AppError("SQLite: \(String(cString: sqlite3_errmsg(db)))") }
        defer { sqlite3_finalize(st) }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case let v as Int: sqlite3_bind_int64(st, n, Int64(v))
            case let v as Int64: sqlite3_bind_int64(st, n, v)
            case let v as Double: sqlite3_bind_double(st, n, v)
            case let v as String: sqlite3_bind_text(st, n, v, -1, Self.transient)
            default: sqlite3_bind_null(st, n)
            }
        }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_ROW { try each(Row(st: st)) } else if rc == SQLITE_DONE { break }
            else { throw AppError("SQLite: \(String(cString: sqlite3_errmsg(db)))") }
        }
    }

    var lastId: Int { Int(sqlite3_last_insert_rowid(db)) }
}
