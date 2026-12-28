import Foundation
import Photos

/// Catalog hygiene (hidden catalogs don't count): which listed photos are in no catalog, which are in one, and which pictures are in more than one. A
/// folder photo is catalogued when a local catalog takes it, a Lightroom catalog lists its file, it is in a duplicate group
/// of the same picture (pHash) with a photo of a catalog (not discarded), or PhotoCatalog added it to Photos.
enum Coverage {
    struct Folder: Encodable { var dir: String      // "x/.": only the files directly in x
         var photos: Int; var videos: Int; var bytes: Int64; var unhashed: Int
        var ids: [String]               // kept in the app: the page asks by folder
        var namesakes: [Lightroom.Namesake] = []    // a catalog lists the same files at another place
        enum CodingKeys: String, CodingKey { case dir, photos, videos, bytes, unhashed, namesakes } }
    struct Loose: Encodable { var source: String; var name: String; var place: String; var here: Bool; var root: String
        var photos: Int; var bytes: Int64; var folders: [Folder] }
    struct Combo: Encodable { var catalogs: [String]; var groups: Int; var files: Int; var paths: [String] }
    struct Report: Encodable {
        var catalogs: Int
        var folderPhotos: Int           // photos of folder sources, discards left out
        var catalogued: Int             // of those, in a catalog or library
        var one: Int                    // of those, in exactly one
        var sent: Int                   // of those, added to Photos by PhotoCatalog
        var copies: Int                 // of those, copies of files a Lightroom catalog lists at another place
        var hidden: Int                 // not of those: only in hidden catalogs
        var loose: [Loose]              // the others, by source and folder
        var multi: [Combo]              // pictures in more than one catalog or library
        var multiGroups: Int            // duplicate groups among them (copies)
        var multiFiles: Int             // files that several catalogs have
        var stale: Bool                 // a source was imported after the last Find duplicates
    }

    static func report(_ cat: Catalog, groupsSaved: String?) -> Report {
        guard !cat.catalogIds.isEmpty else {     // no catalog yet: nothing to say
            return Report(catalogs: 0, folderPhotos: 0, catalogued: 0, one: 0, sent: 0, copies: 0, hidden: 0, loose: [], multi: [], multiGroups: 0, multiFiles: 0, stale: false)
        }
        let twins = Lightroom.namesakes(cat).values.flatMap { $0 }
        var copyOf: [String: String] = [:]          // folder photo → catalog (said to be a copy)
        for t in twins where t.copy { for id in t.ids { copyOf[id] = t.catalog } }
        var twinsAt: [String: [Lightroom.Namesake]] = [:]       // "<source>|<dir>" → suggestions
        for t in twins where !t.copy { twinsAt[t.source + "|" + t.dir, default: []].append(t) }
        cat.lock.lock(); defer { cat.lock.unlock() }
        let discarded: (String) -> Bool = { cat.decisions[$0]?.action == "discard" }
        // the catalogs a photo is in (by id)
        func cats(_ id: String) -> Set<String> { Set(cat.catalogs(of: id)) }
        func names(_ c: Set<String>) -> [String] { c.map(cat.catalogName).sorted() }
        var groupCats: [String: Set<String>] = [:]      // folder photo → catalogs of its group (same picture)
        var combos: [[String]: Combo] = [:]
        var multiGroups = 0, inMultiGroup = Set<String>()
        for g in cat.groups where g.signals["phash"] == true {     // the same picture, not just the same date or type
            let alive = g.photos.filter { !discarded($0) }
            let c = alive.reduce(into: Set<String>()) { $0.formUnion(cats($1)) }
            for id in g.photos { groupCats[id, default: []].formUnion(c) }
            if c.count > 1 {
                let k = names(c); combos[k, default: Combo(catalogs: k, groups: 0, files: 0, paths: [])].groups += 1
                multiGroups += 1; inMultiGroup.formUnion(g.photos)
            }
        }
        var total = 0, catalogued = 0, one = 0, sent = 0, copies = 0, hidden = 0, multiFiles = 0
        var loose: [String: [Folder]] = [:]
        for (sid, m) in cat.photos {
            guard let s = cat.sources[sid], s.kind == .folder else { continue }
            var mine: [String: Folder] = [:], files: [String: (total: Int, chosen: Int)] = [:]
            for (k, p) in m {
                let id = Catalog.id(sid, k)
                if discarded(id) { continue }
                total += 1
                let dir = Marks.parent(k)
                files[dir, default: (0, 0)].total += 1
                let own = cats(id), all = own.union(groupCats[id] ?? [])
                if own.count > 1 && !inMultiGroup.contains(id) {     // one file that several catalogs list
                    let kk = names(own); var c = combos[kk] ?? Combo(catalogs: kk, groups: 0, files: 0, paths: [])
                    c.files += 1; if c.paths.count < 300 { c.paths.append(Place.file(s, p) ?? k) }; combos[kk] = c
                    multiFiles += 1
                }
                if !all.isEmpty { catalogued += 1; if all.count == 1 { one += 1 }; continue }
                if p.sent != nil { catalogued += 1; one += 1; sent += 1; continue }
                if copyOf[id] != nil { catalogued += 1; one += 1; copies += 1; continue }
                if !cat.hiddenCatalogs(of: id).isEmpty { hidden += 1; continue }
                files[dir]!.chosen += 1
                var f = mine[dir] ?? Folder(dir: dir, photos: 0, videos: 0, bytes: 0, unhashed: 0, ids: [], namesakes: twinsAt[sid + "|" + dir] ?? [])
                f.photos += 1; f.bytes += p.size ?? 0; f.ids.append(id)
                if p.video == true { f.videos += 1 } else if p.hash == nil { f.unhashed += 1 }
                mine[dir] = f
            }
            guard !mine.isEmpty else { continue }
            // a folder with nothing in a catalog is one row, not its subfolders
            loose[sid] = Whole.rows(files, parent: Whole.relative).map { r in
                if r.own { var f = mine[r.dir]!; f.dir = Exclusions.own(r.dir); return f }
                let parts = mine.filter { r.dir.isEmpty || $0.key == r.dir || $0.key.hasPrefix(r.dir + "/") }.values
                return Folder(dir: r.dir, photos: parts.reduce(0) { $0 + $1.photos }, videos: parts.reduce(0) { $0 + $1.videos }, bytes: parts.reduce(0) { $0 + $1.bytes },
                              unhashed: parts.reduce(0) { $0 + $1.unhashed }, ids: parts.flatMap(\.ids), namesakes: Array(parts.flatMap(\.namesakes).prefix(5)))
            }
        }
        let out = loose.compactMap { sid, fs -> Loose? in
            guard let s = cat.sources[sid] else { return nil }
            return Loose(source: sid, name: s.name, place: Place.label(s, nil), here: Place.sourceHere(s), root: s.path,
                         photos: fs.reduce(0) { $0 + $1.photos }, bytes: fs.reduce(0) { $0 + $1.bytes }, folders: fs)
        }.sorted { $0.name < $1.name }
        let lastImport = cat.sources.values.filter { $0.kind != .lightroom }.compactMap(\.imported).max()   // a catalog read needs no new search
        let stale = groupsSaved.map { saved in lastImport.map { $0 > saved } ?? false } ?? !cat.photos.isEmpty
        return Report(catalogs: cat.catalogIds.count, folderPhotos: total, catalogued: catalogued,
                      one: one, sent: sent, copies: copies, hidden: hidden, loose: out,
                      multi: combos.values.sorted { $0.groups + $0.files > $1.groups + $1.files },
                      multiGroups: multiGroups, multiFiles: multiFiles, stale: stale)
    }

    /// A photo as Photos would show it: original file name, pixel size (either way round) and capture time to the
    /// minute when known. nil without a name or size: such photos are always added.
    static func key(_ p: Photo) -> String? {
        guard let n = p.name, let w = p.w, let h = p.h else { return nil }
        let d = [w, h].sorted(), base = "\(n.lowercased())|\(d[0])x\(d[1])"
        return p.taken.map { base + "|" + String($0.prefix(16)) } ?? base
    }

    /// The keys of the photos in an album: with and without the capture time (Photos' creation date, local time),
    /// so a photo with no capture date of its own still matches.
    static func albumKeys(_ c: PHAssetCollection) -> Set<String> {
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.timeZone = .current; df.dateFormat = "yyyy-MM-dd'T'HH:mm"
        var out = Set<String>()
        PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, _ in
            guard let r = PHAssetResource.assetResources(for: a).first(where: { [.photo, .video].contains($0.type) }) else { return }
            let d = [a.pixelWidth, a.pixelHeight].sorted(), base = "\(r.originalFilename.lowercased())|\(d[0])x\(d[1])"
            out.insert(base)
            if let t = a.creationDate { out.insert(base + "|" + df.string(from: t)) }
        }
        return out
    }

    static func isoString(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.string(from: d)
    }

    /// Adds folder photos to this account's Photos library (System Photo Library), copied in, and to an album.
    /// Photos already added, discarded, or that this Mac cannot reach now are skipped.
    static func addToPhotos(_ cat: Catalog, ids: [String], album: String, job: Job) throws -> String {
        try Importer.photosAccess(write: true)
        cat.lock.lock()
        let candidates = ids.compactMap { id -> (String, Source, Photo, String)? in
            guard let (s, p) = cat.photo(id), s.kind == .folder, p.sent == nil, cat.decisions[id]?.action != "discard",
                  Place.here(s, p), let f = Place.file(s, p) else { return nil }
            return (id, s, p, f)
        }
        let skipped = ids.count - candidates.count
        if skipped > 0 { job.say("\(skipped) skipped: already added, discarded, or not reachable from this Mac") }
        // Copies of one picture (in one duplicate group) go in once: the one kept, else the first. The others are
        // marked too, as their picture is now in Photos.
        var groupOf: [String: Int] = [:]
        for g in cat.groups where g.signals["phash"] == true { for id in g.photos { groupOf[id] = g.id } }
        var chosen: [Int: String] = [:], copies: [String: [String]] = [:]
        for x in candidates { if let g = groupOf[x.0] {
            if let c = chosen[g] { if cat.decisions[x.0]?.action == "keep" && cat.decisions[c]?.action != "keep" { chosen[g] = x.0 } } else { chosen[g] = x.0 } } }
        for x in candidates { if let g = groupOf[x.0], chosen[g] != x.0 { copies[chosen[g]!, default: []].append(x.0) } }
        let extra = copies.values.reduce(0) { $0 + $1.count }
        if extra > 0 { job.say("\(extra) copies of pictures already in the list are not added again") }
        let list = candidates.filter { x in groupOf[x.0].map { chosen[$0] == x.0 } ?? true }
        cat.lock.unlock()
        guard !list.isEmpty else { return "Nothing to add" + (skipped > 0 ? " (\(skipped) already added, discarded, or not reachable here)" : "") }
        let collection = try Actions.album(named: album)
        // What the album already has (an earlier run stopped before marking them): not added again.
        job.detail = "Checking what the album “\(album)” already has…"
        let have = albumKeys(collection)
        var n = 0, failed = 0, already = 0, saved = Date(), unsaved: [String] = []
        let when = isoNow()
        for (i, (id, _, p, f)) in list.enumerated() {
            if job.isCancelled { break }
            job.step(i + 1, list.count, p.name ?? "")
            if let k = key(p), have.contains(k) {
                already += 1
                let ids = [id] + (copies[id] ?? [])
                unsaved += ids
                try cat.markSent(ids, when, save: false)
                continue
            }
            do {
                try PHPhotoLibrary.shared().performChangesAndWait {
                    let r = PHAssetCreationRequest.forAsset()
                    let o = PHAssetResourceCreationOptions(); o.shouldMoveFile = false; o.originalFilename = p.name
                    r.addResource(with: p.video == true ? .video : .photo, fileURL: URL(fileURLWithPath: f), options: o)
                    if let ph = r.placeholderForCreatedAsset { PHAssetCollectionChangeRequest(for: collection)?.addAssets([ph] as NSArray) }
                }
                n += 1
                // marked at once (in memory), so a later run never adds it again; written every few seconds
                let ids = [id] + (copies[id] ?? [])
                unsaved += ids
                let due = Date().timeIntervalSince(saved) >= 20
                try cat.markSent(ids, when, save: due)
                if due { unsaved = []; saved = Date() }
            } catch { failed += 1; job.say("Could not add \(f): \(error.localizedDescription)") }
        }
        if !unsaved.isEmpty { try cat.markSent(unsaved, when, save: true) }
        if already > 0 { job.say("\(already) were already in the album (an earlier run was stopped): not added again") }
        return "Added \(n) photos to Photos (album “\(album)”)" + (extra > 0 ? ", once for \(extra) copies of them" : "")
            + (already > 0 ? "; \(already) were already in the album" : "")
            + (failed > 0 ? "; \(failed) failed (see Details)" : "") + (skipped > 0 ? "; \(skipped) skipped" : "") + ". Import the System Photos library again and Find duplicates to link them."
    }
}
