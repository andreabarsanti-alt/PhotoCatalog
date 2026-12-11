import Foundation
import Photos

/// Catalog hygiene: which folder photos are in no Lightroom catalog or Photos library, and which pictures are in
/// more than one of them. A folder photo is catalogued when a Lightroom catalog has the same file, when it is in a
/// duplicate group of the same picture (pHash) with a photo of a catalog or library (not discarded), or when PhotoCatalog added it to Photos.
enum Coverage {
    struct Folder: Encodable { var dir: String; var photos: Int; var videos: Int; var bytes: Int64; var unhashed: Int
        var ids: [String]               // kept in the app: the page asks by folder
        enum CodingKeys: String, CodingKey { case dir, photos, videos, bytes, unhashed } }
    struct Loose: Encodable { var source: String; var name: String; var place: String; var here: Bool; var root: String
        var photos: Int; var bytes: Int64; var folders: [Folder] }
    struct Combo: Encodable { var catalogs: [String]; var groups: Int }
    struct Report: Encodable {
        var catalogs: Int               // Lightroom catalogs and Photos libraries in the catalog
        var folderPhotos: Int           // photos of folder sources, discards left out
        var catalogued: Int             // of those, in a catalog or library
        var sameFile: Int               // of those, the same file as a Lightroom catalog photo
        var sent: Int                   // of those, added to Photos by PhotoCatalog
        var loose: [Loose]              // the others, by source and folder
        var multi: [Combo]              // groups with photos in more than one catalog or library
        var multiGroups: Int
        var stale: Bool                 // a source was imported after the last Find duplicates
    }

    static func report(_ cat: Catalog, groupsSaved: Date?) -> Report {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let twins = cat.twins
        let discarded: (String) -> Bool = { cat.decisions[$0]?.action == "discard" }
        let isCatalog: (String) -> Bool = { cat.sources[Catalog.split($0).0].map { $0.kind != .folder } ?? false }
        // groups with a photo of a catalog or library that is not discarded
        var inCatalogGroup = Set<String>()
        var combos: [[String]: Int] = [:]
        for g in cat.groups where g.signals["phash"] == true {     // the same picture, not just the same date or type
            let cats = Set(g.photos.filter { isCatalog($0) && !discarded($0) }.map { Catalog.split($0).0 })
            if !cats.isEmpty { inCatalogGroup.formUnion(g.photos) }
            if cats.count > 1 { combos[cats.compactMap { cat.sources[$0]?.name }.sorted(), default: 0] += 1 }
        }
        var total = 0, catalogued = 0, same = 0, sent = 0
        var loose: [String: [String: Folder]] = [:]
        for (sid, m) in cat.photos {
            guard let s = cat.sources[sid], s.kind == .folder else { continue }
            for (k, p) in m {
                let id = Catalog.id(sid, k)
                if discarded(id) { continue }
                total += 1
                if (twins[id] ?? []).contains(where: { isCatalog($0) && !discarded($0) }) { catalogued += 1; same += 1; continue }
                if inCatalogGroup.contains(id) { catalogued += 1; continue }
                if p.sent != nil { catalogued += 1; sent += 1; continue }
                let dir = (k as NSString).deletingLastPathComponent
                var f = loose[sid, default: [:]][dir] ?? Folder(dir: dir, photos: 0, videos: 0, bytes: 0, unhashed: 0, ids: [])
                f.photos += 1; f.bytes += p.size ?? 0; f.ids.append(id)
                if p.video == true { f.videos += 1 } else if p.hash == nil { f.unhashed += 1 }
                loose[sid, default: [:]][dir] = f
            }
        }
        let out = loose.compactMap { sid, dirs -> Loose? in
            guard let s = cat.sources[sid] else { return nil }
            let fs = dirs.values.sorted { $0.dir.localizedStandardCompare($1.dir) == .orderedAscending }
            return Loose(source: sid, name: s.name, place: Place.label(s, nil), here: Place.sourceHere(s), root: s.path,
                         photos: fs.reduce(0) { $0 + $1.photos }, bytes: fs.reduce(0) { $0 + $1.bytes }, folders: fs)
        }.sorted { $0.name < $1.name }
        let lastImport = cat.sources.values.compactMap(\.imported).max()
        let stale = groupsSaved.map { saved in lastImport.map { $0 > isoString(saved) } ?? false } ?? !cat.photos.isEmpty
        return Report(catalogs: cat.sources.values.filter { $0.kind != .folder }.count, folderPhotos: total, catalogued: catalogued,
                      sameFile: same, sent: sent, loose: out,
                      multi: combos.map { Combo(catalogs: $0.key, groups: $0.value) }.sorted { $0.groups > $1.groups },
                      multiGroups: combos.values.reduce(0, +), stale: stale)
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
        var n = 0, failed = 0, saved = Date(), unsaved: [String] = []
        let when = isoNow()
        for (i, (id, _, p, f)) in list.enumerated() {
            if job.isCancelled { break }
            job.step(i + 1, list.count, p.name ?? "")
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
        return "Added \(n) photos to Photos (album “\(album)”)" + (extra > 0 ? ", once for \(extra) copies of them" : "")
            + (failed > 0 ? "; \(failed) failed (see Details)" : "") + (skipped > 0 ? "; \(skipped) skipped" : "") + ". Import the System Photos library again and Find duplicates to link them."
    }
}
