import Foundation
import Photos

/// Doing something with the decisions. Only photos this Mac can reach are touched; the others are listed with
/// where they are (another Mac, a drive not connected) and left alone: nothing is forgotten because it is not here.
enum Actions {
    struct Pending: Encodable {
        var source: String, name: String, kind: String, place: String
        var here: Int, hereBytes: Int64     // discards that can be handled from this Mac now
        var elsewhere: Int                  // on another Mac or a drive not connected
        var missing: Int                    // supposed to be here but the file is gone
        var done: Int                       // already handled
        var shared: Int                     // folder discards left in place: another source keeps the same file
    }

    /// A folder discard whose file another source still keeps (a Lightroom catalog that imported it in place, a
    /// folder around it): moving it would take it away from that source. The source's name, or nil.
    static func keptElsewhere(_ cat: Catalog, _ id: String, _ twins: [String: [String]]) -> String? {
        for t in twins[id] ?? [] where cat.decisions[t]?.action != "discard" {
            if let (s, _) = cat.photo(t) { return s.name }
        }
        return nil
    }

    /// Discards not handled yet, per source.
    static func pending(_ cat: Catalog) -> [Pending] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var out: [String: Pending] = [:]
        let twins = cat.twins
        for d in cat.decisions.values where d.action == "discard" {
            guard let (s, p) = cat.photo(d.id) else { continue }
            var x = out[s.id] ?? Pending(source: s.id, name: s.name, kind: s.kind.rawValue, place: Place.label(s, nil), here: 0, hereBytes: 0, elsewhere: 0, missing: 0, done: 0, shared: 0)
            if d.done != nil { x.done += 1 }
            else if s.kind == .folder, keptElsewhere(cat, d.id, twins) != nil { x.shared += 1 }
            else if Place.here(s, p) { x.here += 1; x.hereBytes += p.size ?? 0 }
            else if Place.onThisMac(s, p) { x.missing += 1 }
            else { x.elsewhere += 1 }
            out[s.id] = x
        }
        return out.values.sorted { $0.name < $1.name }
    }

    /// The discards of a source that can be handled here now.
    static func discardsHere(_ cat: Catalog, _ sid: String) -> [(String, Source, Photo)] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        return cat.decisions.values.filter { $0.action == "discard" && $0.done == nil && $0.id.hasPrefix(sid + "/") }
            .compactMap { d in cat.photo(d.id).flatMap { Place.here($0.0, $0.1) ? (d.id, $0.0, $0.1) : nil } }
            .sorted { $0.0 < $1.0 }
    }

    static func datedFolder(_ base: URL, _ p: Photo) -> URL {
        if let t = p.taken, t.count >= 10 {
            let d = t.prefix(10).split(separator: "-")
            if d.count == 3 { return base.appendingPathComponent(String(d[0])).appendingPathComponent(String(d[1])).appendingPathComponent(String(d[2])) }
        }
        return base.appendingPathComponent("NoDate")
    }

    static func freeName(_ dir: URL, _ name: String) -> URL {
        var u = dir.appendingPathComponent(name)
        var n = 1
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(atPath: u.path) { u = dir.appendingPathComponent("\(stem)_\(n)" + (ext.isEmpty ? "" : ".\(ext)")); n += 1 }
        return u
    }

    /// Folder discards: moved into `dest` (YYYY/MM/DD), then forgotten by the catalog (they are no longer in the folder).
    static func moveFolderDiscards(_ cat: Catalog, source sid: String, to dest: URL, job: Job) throws -> String {
        let twins = cat.twins
        var list = discardsHere(cat, sid), shared = 0
        list = list.filter { x in
            guard let other = keptElsewhere(cat, x.0, twins) else { return true }
            shared += 1
            if shared <= 200 { job.say("Left in place: \(x.2.key) (\(other) keeps the same file)") }
            return false
        }
        let fm = FileManager.default
        var moved = Set<String>(), failed = 0
        for (i, (id, s, p)) in list.enumerated() {
            if job.isCancelled { break }
            guard let f = Place.file(s, p) else { continue }
            let dir = datedFolder(dest, p)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try fm.moveItem(at: URL(fileURLWithPath: f), to: freeName(dir, p.name ?? (f as NSString).lastPathComponent))
                moved.insert(id)
                if list.count <= 200 { job.say("Moved \(p.key)") }
            } catch { failed += 1; job.say("Could not move \(f): \(error.localizedDescription)") }
            job.step(i + 1, list.count, p.name ?? "")
            if moved.count % 200 == 0 { try cat.forget(moved); moved = [] }   // safe to stop at any time
        }
        try cat.forget(moved)
        return "Moved \(list.count - failed) photos to \(dest.path)" + (failed > 0 ? "; \(failed) could not be moved" : "")
            + (shared > 0 ? "; \(shared) left in place because a Lightroom catalog or another folder keeps the same file: keep them here, or discard them there too" : "")
    }

    static func markDone(_ cat: Catalog, _ ids: [String], _ what: String) throws {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let now = isoNow()
        for id in ids { cat.decisions[id]?.done = what; cat.decisions[id]?.at = now }
        try cat.saveDecisions()
    }

    /// Photos library discards: added to an album (Photos asks before anything is deleted, so deleting stays yours).
    /// A library at a path is reached through Photos too, so it must be the System Photo Library while this runs.
    static func addToAlbum(_ cat: Catalog, source sid: String, album: String, job: Job) throws -> String {
        try Importer.photosAccess(write: true)
        let list = discardsHere(cat, sid)
        let library = cat.sources[sid]?.kind == .library
        let byId = Dictionary(list.map { (library ? $0.2.key + "/L0/001" : $0.2.key, $0.0) }, uniquingKeysWith: { a, _ in a })
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(byId.keys), options: nil)
        var found: [PHAsset] = []
        assets.enumerateObjects { a, _, _ in found.append(a) }
        if library, found.isEmpty, !list.isEmpty, let s = cat.sources[sid] {
            throw AppError("Photos can only change its System Photo Library, and \((s.path as NSString).lastPathComponent) is not it now. "
                + "Open it in Photos (hold ⌥ while opening Photos), make it the System Photo Library (Photos → Settings → General → "
                + "Use as System Photo Library), then do this again. You can switch back afterwards.")
        }
        let collection = try Actions.album(named: album)
        let batch = 500
        var done: [String] = []
        for start in stride(from: 0, to: found.count, by: batch) {
            if job.isCancelled { break }
            let part = Array(found[start..<min(start + batch, found.count)])
            try PHPhotoLibrary.shared().performChangesAndWait {
                PHAssetCollectionChangeRequest(for: collection)?.addAssets(part as NSArray)
            }
            done += part.compactMap { byId[$0.localIdentifier] }
            job.step(done.count, found.count, album)
        }
        try markDone(cat, done, "album \(album)")
        let missing = list.count - found.count
        return "Added \(done.count) photos to the album “\(album)” in Photos" + (missing > 0 ? "; \(missing) are no longer in the library" : "")
            + ". Review the album in Photos and delete them there."
    }

    /// The album of that name in the System Photo Library, created if needed.
    static func album(named album: String) throws -> PHAssetCollection {
        let opts = PHFetchOptions(); opts.predicate = NSPredicate(format: "title == %@", album)
        var collection = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: opts).firstObject
        if collection == nil {
            var placeholder: PHObjectPlaceholder?
            try PHPhotoLibrary.shared().performChangesAndWait {
                placeholder = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: album).placeholderForCreatedAssetCollection
            }
            if let id = placeholder?.localIdentifier { collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject }
        }
        guard let collection else { throw AppError("Could not create the album “\(album)”.") }
        return collection
    }

    /// Lightroom discards: a collection or a keyword in the catalog (Lightroom must be closed).
    static func markInLightroom(_ cat: Catalog, source sid: String, name: String, keyword: Bool, job: Job) throws -> String {
        guard let s = cat.sources[sid] else { throw AppError("Unknown source.") }
        if !(try runCommand("/usr/bin/pgrep", ["-x", "Adobe Lightroom Classic"]).output.isEmpty) { throw AppError("Quit Lightroom Classic first: it keeps the catalog open.") }
        let list = discardsHere(cat, sid)
        let db = try SQLite(s.path, readOnly: false)
        var ids: [String: Int] = [:]
        try db.query("""
            SELECT rf.absolutePath || f.pathFromRoot || lf.baseName || '.' || lf.extension, i.id_local FROM Adobe_images i
            JOIN AgLibraryFile lf ON i.rootFile = lf.id_local JOIN AgLibraryFolder f ON lf.folder = f.id_local
            JOIN AgLibraryRootFolder rf ON f.rootFolder = rf.id_local
            """) { r in if let p = r.text(0), let i = r.int(1) { ids[p] = i } }
        let targets = list.compactMap { x in ids[x.2.key].map { (x.0, $0) } }
        try db.query("BEGIN")
        do {
            if keyword {
                var kw: Int?
                try db.query("SELECT id_local FROM AgLibraryKeyword WHERE name = ? AND parent IS NULL", [name]) { kw = $0.int(0) }
                if kw == nil {
                    try db.query("""
                        INSERT INTO AgLibraryKeyword (dateCreated, genealogy, id_global, includedInAutoSync, keyAssetFace, keyFace, keyImage,
                          lastApplied, lc_name, name, parent, searchIndex, synonyms) VALUES (datetime('now'), '', ?, 0, NULL, NULL, NULL, NULL, ?, ?, NULL, ?, NULL)
                        """, [UUID().uuidString, name.lowercased(), name, name.lowercased()])
                    kw = db.lastId
                    try db.query("UPDATE AgLibraryKeyword SET genealogy = ? WHERE id_local = ?", [Self.genealogy(kw!), kw!])
                }
                var already = Set<Int>()
                try db.query("SELECT image FROM AgLibraryKeywordImage WHERE tag = ?", [kw!]) { if let i = $0.int(0) { already.insert(i) } }
                for (_, img) in targets where !already.contains(img) { try db.query("INSERT INTO AgLibraryKeywordImage (image, tag) VALUES (?, ?)", [img, kw!]) }
            } else {
                var col: Int?
                try db.query("SELECT id_local FROM AgLibraryCollection WHERE name = ? AND parent IS NULL", [name]) { col = $0.int(0) }
                if col == nil {
                    try db.query("INSERT INTO AgLibraryCollection (creationId, genealogy, id_global, imageCount, name, parent, systemOnly) VALUES ('com.adobe.ag.library.collection', '', ?, 0, ?, NULL, 0)",
                                 [UUID().uuidString, name])
                    col = db.lastId
                    try db.query("UPDATE AgLibraryCollection SET genealogy = ? WHERE id_local = ?", [Self.genealogy(col!), col!])
                }
                var already = Set<Int>(), pos = 0
                try db.query("SELECT image, positionInCollection FROM AgLibraryCollectionImage WHERE collection = ?", [col!]) {
                    if let i = $0.int(0) { already.insert(i) }; pos = max(pos, $0.int(1) ?? 0) }
                for (_, img) in targets where !already.contains(img) {
                    pos += 1
                    try db.query("INSERT INTO AgLibraryCollectionImage (collection, image, pick, positionInCollection) VALUES (?, ?, 0, ?)", [col!, img, pos])
                }
            }
            try db.query("COMMIT")
        } catch { try? db.query("ROLLBACK"); throw error }
        try markDone(cat, targets.map(\.0), keyword ? "keyword \(name)" : "collection \(name)")
        let missing = list.count - targets.count
        return "Marked \(targets.count) photos with the \(keyword ? "keyword" : "collection") “\(name)” in \((s.path as NSString).lastPathComponent)"
            + (missing > 0 ? "; \(missing) are no longer in that catalog" : "") + ". Review them in Lightroom and remove them there."
    }

    /// Lightroom's genealogy of a top-level item: "/" + digits of the id + the id (id 123 → "/3123").
    static func genealogy(_ id: Int) -> String { "/\(String(id).count)\(id)" }

    /// Copies the photos not discarded (or only those kept) that this Mac can reach into `dest` (YYYY/MM/DD).
    static func export(_ cat: Catalog, keptOnly: Bool, to dest: URL, job: Job) throws -> String {
        let all = cat.all().filter { x in
            let d = cat.decisions[x.0]?.action
            return keptOnly ? d == "keep" : d != "discard"
        }.sorted { ($0.2.taken ?? "") < ($1.2.taken ?? "") }
        let fm = FileManager.default
        var copied = 0, skipped = 0, failed = 0, seen = Set<String>()
        for (i, (_, s, p)) in all.enumerated() {
            if job.isCancelled { break }
            job.step(i + 1, all.count, p.name ?? p.orig ?? "")
            guard Place.here(s, p) else { skipped += 1; continue }
            if let k = Place.fileKey(s, p) { guard seen.insert(k).inserted else { continue } }   // one copy of a file in several sources
            let dir = datedFolder(dest, p)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                if s.kind == .photos {
                    guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [p.key], options: nil).firstObject else { skipped += 1; continue }
                    let res = PHAssetResource.assetResources(for: a).filter { [.photo, .video, .pairedVideo].contains($0.type) }
                    for r in res { try writeResource(r, to: freeName(dir, r.originalFilename)) }
                } else if let f = Place.file(s, p), fm.fileExists(atPath: f) {
                    try fm.copyItem(at: URL(fileURLWithPath: f), to: freeName(dir, s.kind == .library ? (p.orig ?? (f as NSString).lastPathComponent) : (f as NSString).lastPathComponent))
                } else { skipped += 1; continue }
                copied += 1
            } catch { failed += 1; job.say("Could not copy \(p.name ?? p.orig ?? p.key): \(error.localizedDescription)") }
        }
        return "Copied \(copied) photos to \(dest.path)" + (skipped > 0 ? "; \(skipped) are not reachable from this Mac" : "") + (failed > 0 ? "; \(failed) failed" : "")
    }

    static func writeResource(_ r: PHAssetResource, to url: URL) throws {
        let o = PHAssetResourceRequestOptions(); o.isNetworkAccessAllowed = true
        let sem = DispatchSemaphore(value: 0)
        var err: Error?
        PHAssetResourceManager.default().writeData(for: r, toFile: url, options: o) { e in err = e; sem.signal() }
        sem.wait()
        if let err { throw err }
    }
}
