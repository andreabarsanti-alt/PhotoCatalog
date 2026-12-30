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
        var hidden: Int                     // folder discards to do here that hidden or zipped catalogs have too: these are not changed, and will miss them
        var lightroom: [String: Int]        // folder discards to do here that Lightroom catalogs list: catalog name → how many
    }

    /// A folder discard whose file another folder source (one around it) still keeps: moving it would take it
    /// away from that source. The source's name, or nil. (Lightroom catalogs list files, they do not keep them.)
    static func keptElsewhere(_ cat: Catalog, _ id: String, _ twins: [String: [String]]) -> String? {
        for t in twins[id] ?? [] where cat.decisions[t]?.action != "discard" && cat.isUsed(t) {
            if let (s, _) = cat.photo(t) { return s.name }
        }
        return nil
    }

    /// Whether Clean sees this photo: in a catalog, decided or grouped through All photos, or (decided in 2.x) an entry of a Lightroom catalog that is not hidden or zipped.
    static func cleaned(_ cat: Catalog, _ id: String) -> Bool {
        let sid = Catalog.split(id).0
        return cat.sources[sid]?.kind == .lightroom ? !cat.isHidden(sid) && cat.sources[sid]?.isZip == false : cat.isUsed(id)
    }

    /// Whether a hidden or a zipped catalog has this file: Clean does not mark it there.
    static func inUnchanged(_ cat: Catalog, _ id: String) -> Bool {
        !cat.hiddenCatalogs(of: id).isEmpty || cat.lightroomEntries(id).contains { $0.0.isZip && $0.1.marked == nil && $0.1.leaving == nil }
    }

    /// Photos and videos are cleaned and exported apart: `videos` true, only videos; false, only photos; nil, both.
    static func wanted(_ p: Photo, _ videos: Bool?) -> Bool { videos == nil || (p.video == true) == videos }

    /// Discards not handled yet, per source.
    static func pending(_ cat: Catalog, videos: Bool? = nil) -> [Pending] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var out: [String: Pending] = [:]
        let twins = cat.twins
        for d in cat.decisions.values where d.action == "discard" {
            guard let (s, p) = cat.photo(d.id), cleaned(cat, d.id), wanted(p, videos) else { continue }
            var x = out[s.id] ?? Pending(source: s.id, name: s.name, kind: s.kind.rawValue, place: Place.label(s, nil), here: 0, hereBytes: 0, elsewhere: 0, missing: 0, done: 0, shared: 0, hidden: 0, lightroom: [:])
            if d.done != nil { x.done += 1 }
            else if s.kind == .folder, keptElsewhere(cat, d.id, twins) != nil { x.shared += 1 }
            else if Place.here(s, p) {
                x.here += 1; x.hereBytes += p.size ?? 0
                if s.kind == .folder, inUnchanged(cat, d.id) { x.hidden += 1 }
                for (l, _) in cat.lightroomEntries(d.id) where !l.isZip { x.lightroom[l.name, default: 0] += 1 }
            }
            else if Place.onThisMac(s, p) { x.missing += 1 }
            else { x.elsewhere += 1 }
            out[s.id] = x
        }
        return out.values.sorted { $0.name < $1.name }
    }

    /// The discards of a source that can be handled here now. A photo in no catalog any more is left alone (`Catalog.isUsed`).
    static func discardsHere(_ cat: Catalog, _ sid: String, videos: Bool? = nil) -> [(String, Source, Photo)] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        return cat.decisions.values.filter { $0.action == "discard" && $0.done == nil && $0.id.hasPrefix(sid + "/") && cleaned(cat, $0.id) }
            .compactMap { d in cat.photo(d.id).flatMap { wanted($0.1, videos) && Place.here($0.0, $0.1) ? (d.id, $0.0, $0.1) : nil } }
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

    /// Leaves out the discarded videos that are not (or can't be shown now to be) the same file as a copy that stays. One that
    /// is different is no discard any more. Also returns what to say about them.
    static func checkedVideos(_ cat: Catalog, _ list: [(String, Source, Photo)], _ bm: BackupManager?, _ job: Job) throws -> ([(String, Source, Photo)], String) {
        let n = list.filter { $0.2.video == true }.count
        guard n > 0 else { return (list, "") }
        let checker = Videos.Checker(cat, bm, job)
        var out: [(String, Source, Photo)] = [], i = 0, different: [String] = [], later = 0
        for x in list {
            guard x.2.video == true else { out.append(x); continue }
            i += 1; job.step(i, n, "Comparing with the copy that stays: \(x.2.orig ?? x.2.name ?? "")")
            switch checker.check(x.0) {
            case .same: out.append(x)
            case .different: different.append(x.0); job.say("Not a copy, left in place: \(x.2.key) has the size of the others but not their content")
            case .later(let why): later += 1; job.say("Left for later: \(x.2.key): \(why)")
            }
            if job.isCancelled { throw AppError("Stopped while comparing: nothing was moved.") }
        }
        if !different.isEmpty {
            cat.lock.lock(); defer { cat.lock.unlock() }
            // kept by hand, so that a rule does not discard it again
            for id in different { Duplicates.decide(cat, id, "keep") }
            try cat.saveDecisions()
        }
        return (out, (different.isEmpty ? "" : "; \(different.count) videos are not copies after all: kept") + (later == 0 ? "" : "; \(later) videos left for later (see Details)"))
    }

    /// How folder discards that Lightroom catalogs list are marked there.
    struct Mark { var name: String; var keyword: Bool; var backup: Bool; var replace = true }     // replace: those with an identical file that stays are not marked, Lightroom uses that one

    /// Discard → the photo of its groups that is the very same file content and stays: its place in Lightroom can go to that one. With what goes with the
    /// photo (`Beside`), copied there when missing; one that has something different beside it is left out.
    private static func replacements(_ cat: Catalog, _ list: [(String, Source, Photo)], _ job: Job) -> [String: String] {
        cat.lock.lock()
        let want = Set(list.map(\.0)), twins = cat.twins
        var mates: [String: [String]] = [:]
        for g in cat.groups { for id in g.photos where want.contains(id) { mates[id, default: []] += g.photos.filter { $0 != id } } }
        func ok(_ id: String) -> Bool { ([id] + (twins[id] ?? [])).allSatisfy { cat.decisions[$0]?.action != "discard" } }
        var pairs: [(id: String, file: String, others: [(String, String)])] = []
        for (id, s, p) in list {
            guard let f = Place.file(s, p) else { continue }
            let mine = Place.volume(f), type = (f as NSString).pathExtension.lowercased()
            // on the same drive (another one may be a backup), the kept ones first
            let o = (mates[id] ?? []).filter(ok).compactMap { m -> (String, String)? in
                guard let (os, op) = cat.photo(m), os.kind == .folder, op.size == p.size, let of = Place.file(os, op), Place.volume(of) == mine, (of as NSString).pathExtension.lowercased() == type,
                      !FileDuplicates.fixed(op.key) else { return nil }
                return (m, of)
            }.sorted { (cat.decisions[$0.0]?.action == "keep" ? 0 : 1, $0.1) < (cat.decisions[$1.0]?.action == "keep" ? 0 : 1, $1.1) }
            if !o.isEmpty { pairs.append((id, f, o)) }
        }
        let own = Set(Set(pairs.flatMap { p in cat.lightroom.folder[p.id] ?? [] }.map { Catalog.split($0).0 }).flatMap { l in (cat.photos[l] ?? [:]).keys.map { $0.precomposedStringWithCanonicalMapping.lowercased() } })
        cat.lock.unlock()
        var out: [String: String] = [:], beside = Beside()
        for (i, p) in pairs.enumerated() {
            if job.isCancelled { break }
            job.step(i, pairs.count, "Comparing with the copy that stays: \(Catalog.last(p.file))")
            guard let o = p.others.first(where: { Videos.identical(p.file, $0.1, job) == true }) else { continue }
            let b = beside.plan(p.file, o.1, own: { own.contains($0.precomposedStringWithCanonicalMapping.lowercased()) }, job)
            if let c = b.clash { job.say("\(p.file): \(c), which goes with it, is not the same beside the copy that stays, so it is marked in Lightroom instead"); continue }
            if !job.isCancelled, Beside.bring(b.copy, job) { out[p.id] = o.0 }
        }
        return out
    }

    /// Folder discards: moved into `dest` (YYYY/MM/DD), then forgotten by the catalog (they are no longer in the folder).
    /// Those that Lightroom catalogs list: where an identical file stays (`replacements`) the catalog uses that one; the others are marked (`mark`), so Lightroom shows what to remove; a
    /// discard listed by a catalog this Mac cannot change now stays in place.
    static func moveFolderDiscards(_ cat: Catalog, source sid: String, to dest: URL, mark: Mark?, bm: BackupManager?, job: Job, only: Bool? = nil) throws -> String {
        let twins = cat.twins
        var shared = 0
        var (list, videos) = try checkedVideos(cat, discardsHere(cat, sid, videos: only), bm, job)
        list = list.filter { x in
            guard let other = keptElsewhere(cat, x.0, twins) else { return true }
            shared += 1
            if shared <= 200 { job.say("Left in place: \(x.2.key) (\(other) keeps the same file)") }
            return false
        }
        // Lightroom first: if a catalog can't be changed, nothing is moved
        var byCatalog: [String: [(String, String)]] = [:]      // catalog id → (discard id, entry key)
        for (id, _, _) in list { for e in cat.lightroom.folder[id] ?? [] { let (l, k) = Catalog.split(e); if cat.sources[l]?.isZip == false { byCatalog[l, default: []].append((id, k)) } } }
        var blocked = Set<String>(), markedText: [String] = [], replaced = 0, changedCatalogs: [Source] = []
        if !byCatalog.isEmpty {
            guard let mark else { throw AppError("Some of these discards are in Lightroom catalogs: choose how to mark them there.") }
            for (l, xs) in byCatalog {
                guard let ls = cat.sources[l] else { continue }
                if !Place.sourceHere(ls) {
                    blocked.formUnion(xs.map(\.0))
                    job.say("Left in place: \(xs.count) photos that \(ls.name) lists (it is on \(Place.label(ls, nil)): do this where it is)")
                    continue
                }
                try Lightroom.checkClosed(ls.path)
            }
            let listed = Set(byCatalog.values.flatMap { $0.map(\.0) })
            let replace = mark.replace ? replacements(cat, list.filter { listed.contains($0.0) && !blocked.contains($0.0) }, job) : [:]
            if job.isCancelled { throw AppError("Stopped while comparing: nothing was moved.") }
            for (l, all) in byCatalog where cat.sources[l].map(Place.sourceHere) == true {
                let ls = cat.sources[l]!
                var xs = all
                _ = try Lightroom.prepare(ls.path, backup: mark.backup, job: job)
                // those with an identical file that stays: the catalog uses that one, nothing to remove there
                let moves = xs.compactMap { x -> (from: String, to: String, merge: Bool)? in
                    guard let k = replace[x.0], let (ks, kp) = cat.photo(k), let f = Place.file(ks, kp), FileManager.default.fileExists(atPath: f) else { return nil }
                    return (x.1, f, (cat.lightroom.folder[k] ?? []).contains { e in let (el, ek) = Catalog.split(e); return el == l && cat.photos[el]?[ek].map { $0.marked == nil && $0.leaving == nil } == true })
                }
                if !moves.isEmpty {
                    let done = try Lightroom.repoint(ls.path, moves), copies = done.values.filter(\.copy).count
                    if !done.isEmpty {
                        try cat.moveLightroomFiles(l, Dictionary(done.values.map { ($0.old, $0.new) }, uniquingKeysWith: { a, _ in a }))
                        replaced += done.count; changedCatalogs.append(ls)
                        job.say("\(ls.name): \(done.count) photos now use the identical file that stays" + (copies > 0 ? ", \(copies) as virtual copies of the photo already there" : ""))
                    }
                    xs = xs.filter { done[$0.1] == nil }
                    if xs.isEmpty { continue }
                }
                let n = try Lightroom.mark(ls.path, paths: xs.map(\.1), name: mark.name, keyword: mark.keyword)
                let how = (mark.keyword ? "keyword " : "collection ") + mark.name
                try cat.markLightroom(xs.map { Catalog.id(l, $0.1) }, how)
                markedText.append("\(n) in \(ls.name)")
                job.say("Marked \(n) photos with the \(how) in \(ls.name)")
            }
            list = list.filter { !blocked.contains($0.0) }
        }
        let hidden = Set(list.map(\.0).filter { inUnchanged(cat, $0) })
        if !hidden.isEmpty { job.say("\(hidden.count) of these files are also in hidden or zipped catalogs, which will list them as missing") }
        let fm = FileManager.default
        var moved = Set<String>(), failed = 0, gone = 0, missed = 0
        for (i, (id, s, p)) in list.enumerated() {
            if job.isCancelled { break }
            guard let f = Place.file(s, p) else { continue }
            // a video was never opened: its date is read now, for the folder it goes to
            let dir = datedFolder(dest, p.video == true && p.taken == nil ? Media.read(path: f, key: p.key, hashing: false) ?? p : p)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let to = freeName(dir, p.name ?? (f as NSString).lastPathComponent)
                try fm.moveItem(at: URL(fileURLWithPath: f), to: to)
                job.touch(f, gone: true); job.touch(to.path)
                moved.insert(id); gone += 1; if hidden.contains(id) { missed += 1 }
                if list.count <= 200 { job.say("Moved \(p.key)") }
            } catch { failed += 1; job.say("Could not move \(f): \(error.localizedDescription)") }
            job.step(i + 1, list.count, p.name ?? "")
            if moved.count % 200 == 0 { job.flushTouched(); try cat.forget(moved); moved = [] }   // safe to stop at any time
        }
        job.flushTouched()
        try cat.forget(moved)
        for l in changedCatalogs {
            do { job.say("\(l.name): " + (try Lightroom.read(l, cat: cat, task: job))); try cat.updateSource(l.id) { $0.imported = isoNow() } }
            catch { job.say("\(l.name) could not be read again: \(error.localizedDescription)") }
        }
        return "Moved \(gone) file\(gone == 1 ? "" : "s") to \(dest.path)" + videos + (failed > 0 ? "; \(failed) could not be moved" : "")
            + (replaced > 0 ? "; Lightroom now uses the identical file that stays for \(replaced)" : "")
            + (markedText.isEmpty ? "" : "; marked in Lightroom (\(markedText.joined(separator: ", ")) with the \(mark!.keyword ? "keyword" : "collection") “\(mark!.name)”): remove them there")
            + (missed > 0 ? "; \(missed) of them are now missing from hidden or zipped catalogs" : "")
            + (blocked.isEmpty ? "" : "; \(blocked.count) left in place: a Lightroom catalog that lists them is not on this Mac")
            + (shared > 0 ? "; \(shared) left in place because another folder source keeps the same file: keep them here, or discard them there too" : "")
    }

    static func markDone(_ cat: Catalog, _ ids: [String], _ what: String) throws {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let now = isoNow()
        for id in ids { cat.decisions[id]?.done = what; cat.decisions[id]?.at = now }
        try cat.saveDecisions()
    }

    /// Photos library discards: added to an album (Photos asks before anything is deleted, so deleting stays yours).
    /// A library at a path is reached through Photos too, so it must be the System Photo Library while this runs.
    static func addToAlbum(_ cat: Catalog, source sid: String, album: String, bm: BackupManager?, job: Job, only: Bool? = nil) throws -> String {
        try Importer.photosAccess(write: true)
        let (list, videos) = try checkedVideos(cat, discardsHere(cat, sid, videos: only), bm, job)
        let library = cat.sources[sid]?.kind == .library
        let byKey = Dictionary(list.map { ($0.2.key, $0.0) }, uniquingKeysWith: { a, _ in a })
        let keys = try putInAlbum(cat.sources[sid]!, keys: Array(byKey.keys), library: library, album: album, job: job)
        let done = keys.compactMap { byKey[$0] }
        try markDone(cat, done, "album \(album)")
        let missing = job.isCancelled ? 0 : list.count - done.count
        return "Added \(done.count) photos to the album “\(album)” in Photos" + (missing > 0 ? "; \(missing) are no longer in the library" : "")
            + videos + ". Review the album in Photos and delete them there."
    }

    /// Adds a library's photos to an album. Returns the keys of those added (the others are no longer in the library).
    static func putInAlbum(_ s: Source, keys: [String], library: Bool, album: String, job: Job) throws -> [String] {
        try Importer.photosAccess(write: true)
        let byId = Dictionary(keys.map { (library ? $0 + "/L0/001" : $0, $0) }, uniquingKeysWith: { a, _ in a })
        var found: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: Array(byId.keys), options: nil).enumerateObjects { a, _, _ in found.append(a) }
        if library, found.isEmpty, !keys.isEmpty {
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
        return done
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

    /// Discards decided on a Lightroom entry in 2.x whose file is in no folder source: a collection or a keyword
    /// in the catalog (Lightroom must be closed).
    static func markInLightroom(_ cat: Catalog, source sid: String, name: String, keyword: Bool, backup: Bool, job: Job, only: Bool? = nil) throws -> String {
        guard let s = cat.sources[sid] else { throw AppError("Unknown source.") }
        let list = discardsHere(cat, sid, videos: only)
        _ = try Lightroom.prepare(s.path, backup: backup, job: job)
        let n = try Lightroom.mark(s.path, paths: list.map(\.2.key), name: name, keyword: keyword)
        let have = Set(list.map(\.2.key))
        try markDone(cat, list.map(\.0).filter { have.contains(Catalog.split($0).1) }, keyword ? "keyword \(name)" : "collection \(name)")
        let missing = list.count - n
        return "Marked \(n) photos with the \(keyword ? "keyword" : "collection") “\(name)” in \((s.path as NSString).lastPathComponent)"
            + (missing > 0 ? "; \(missing) are no longer in that catalog" : "") + ". Review them in Lightroom and remove them there."
    }

    /// Copies the photos not discarded (or only those kept) that this Mac can reach into `dest` (YYYY/MM/DD).
    static func export(_ cat: Catalog, keptOnly: Bool, videos: Bool? = nil, to dest: URL, job: Job) throws -> String {
        let all = cat.all().filter { x in
            guard wanted(x.2, videos), cat.isMember(x.0) else { return false }
            let d = cat.decisions[x.0]?.action
            return keptOnly ? d == "keep" : d != "discard"
        }
        return try copy(cat, all, to: dest, job: job)
    }

    /// Copies these photos, those this Mac can reach, into `dest` (YYYY/MM/DD).
    static func copy(_ cat: Catalog, _ list: [(String, Source, Photo)], to dest: URL, job: Job) throws -> String {
        let all = list.sorted { ($0.2.taken ?? "") < ($1.2.taken ?? "") }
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
                    for r in res { let to = freeName(dir, r.originalFilename); try writeResource(r, to: to); job.touch(to.path) }
                } else if let f = Place.file(s, p), fm.fileExists(atPath: f) {
                    let to = freeName(dir, s.kind == .library ? (p.orig ?? (f as NSString).lastPathComponent) : (f as NSString).lastPathComponent)
                    try fm.copyItem(at: URL(fileURLWithPath: f), to: to); job.touch(to.path)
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
