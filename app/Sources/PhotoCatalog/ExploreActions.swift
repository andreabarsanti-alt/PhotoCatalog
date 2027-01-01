import Foundation

// What can be done with the photos chosen in Explore. None deletes or moves a photo.

extension API {
    /// The photos chosen: `ids`, or (`all`) every photo the search finds but `except`.
    private func chosen(_ body: [String: Any]) throws -> [Explore.Row] {
        let x = cat.explore(loose: Catalog.all(body["catalogs"] as? [String]))
        if body["all"] as? Bool == true {
            let out = Set((body["except"] as? [String] ?? []).compactMap { x.row($0)?.n })
            return try exploreFind(x, body, exploreTags(x)).filter { !out.contains($0) }.map { x.rows[$0] }
        }
        var seen = Set<Int>()
        return (body["ids"] as? [String] ?? []).compactMap { x.row($0) }.filter { seen.insert($0.n).inserted }
    }

    private func kind(_ r: Explore.Row) -> SourceKind? { cat.sources[Catalog.split(r.item.id).0]?.kind }

    /// Lightroom catalog (not the zipped ones: they are never changed) → the paths of these photos it lists.
    private func entries(_ rows: [Explore.Row]) -> [String: [String]] {
        var out: [String: Set<String>] = [:]
        for r in rows {
            let id = r.item.id
            for e in kind(r) == .lightroom ? [id] + (cat.sharedEntries[id] ?? []) : cat.lightroom.folder[id] ?? [] {
                let (l, k) = Catalog.split(e)
                if cat.sources[l]?.isZip == false, cat.photos[l]?[k]?.marked == nil { out[l, default: []].insert(k) }
            }
        }
        return out.mapValues { $0.sorted() }
    }

    /// Photos library → the keys of these photos in it.
    private func inLibraries(_ rows: [Explore.Row]) -> [String: [String]] {
        Dictionary(grouping: rows.filter { [.library, .photos].contains(kind($0)) }.map { Catalog.split($0.item.id) }, by: \.0).mapValues { $0.map(\.1) }
    }

    private func photos(_ n: Int) -> String { "\(n) photo\(n == 1 ? "" : "s")" }

    func exploreAction(_ what: String, _ body: [String: Any]) throws -> String {
        cat.lock.lock(); var locked = true
        func unlock() { if locked { cat.lock.unlock(); locked = false } }
        defer { unlock() }
        let rows = try chosen(body), name = (body["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rows.isEmpty else { throw AppError("Choose some photos first.") }
        func free() throws { guard !busy else { throw AppError("Wait until the running task ends.") } }
        switch what {
        case "selection":
            // what can be done with them, for the dialogs
            struct Part: Encodable { var id: String; var name: String; var photos: Int; var here: Bool }
            struct Tag: Encodable { var name: String; var photos: Int }
            struct View: Encodable { var total: Int; var files: Int; var lightroom: [Part]; var libraries: [Part]; var tags: [Tag] }
            func parts(_ m: [String: [String]]) -> [Part] { m.compactMap { id, k in cat.sources[id].map { Part(id: id, name: $0.name, photos: k.count, here: Place.sourceHere($0)) } }.sorted { $0.name < $1.name } }
            let tags = cat.explore().tags(cat)
            let n = rows.reduce(into: [String: Int]()) { for t in tags[$1.n] ?? [] { $0[t, default: 0] += 1 } }
            return try JSON.string(View(total: rows.count, files: rows.filter { kind($0) == .folder && $0.library == nil }.count, lightroom: parts(entries(rows)), libraries: parts(inLibraries(rows)),
                                        tags: n.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(50).map { Tag(name: $0.key, photos: $0.value) }))
        case "tag", "untag":
            let list = Explore.list(name), text = list.joined(separator: ", ")
            guard !list.isEmpty else { throw AppError("Type a tag.") }
            let ids = rows.map(\.item.id), n = try what == "tag" ? cat.setTags(ids, add: list) : cat.setTags(ids, remove: list)
            unlock()
            if n > 0 { git.commit(what == "tag" ? "Tag \(photos(n)): \(text)" : "Remove the tag \(text) from \(photos(n))") }
            let same = rows.count - n
            return try json(["message": what == "tag" ? "Tagged \(photos(n)): \(text)" + (same > 0 ? " (\(same) had it already)" : "")
                             : n == 0 ? "None of these photos has the tag \(text)" : "Removed \(text) from \(photos(n))"])
        case "catalog":
            try free()
            guard let id = body["catalog"] as? String, let l = cat.catalogs[id], l.deleted != true else { throw AppError("Unknown local catalog.") }
            let files = rows.filter { kind($0) == .folder && $0.library == nil && !$0.catalogs.contains(id) }.map { Catalog.split($0.item.id) }
            let already = rows.filter { $0.catalogs.contains(id) }.count, not = rows.count - files.count - already
            if !files.isEmpty {
                try cat.updateCatalog(id) { c in
                    for (sid, xs) in Dictionary(grouping: files, by: \.0) { var m = c.marks(sid); for x in xs { m.setPhoto(x.1, true) }; c.set(sid, m) }
                }
            }
            unlock()
            if !files.isEmpty { git.commit("\(l.name): \(photos(files.count)) taken in") }
            return try json(["message": "Added \(photos(files.count)) to \(l.name)" + (already > 0 ? "; \(already) in it already" : "")
                             + (not > 0 ? "; \(not) can't be: they are in a Photos or Final Cut library, or in no folder listed" : "")])
        case "lightroom":
            try free()
            guard !name.isEmpty else { throw AppError("Type a name.") }
            let keyword = body["keyword"] as? Bool ?? true, backup = body["backup"] as? Bool ?? true
            let all = entries(rows).compactMap { id, k in cat.sources[id].map { ($0, k) } }, list = all.filter { Place.sourceHere($0.0) }
            unlock()
            guard !list.isEmpty else { throw AppError(all.isEmpty ? "None of these photos is in a Lightroom catalog that can be changed." : "\(all.map(\.0.name).joined(separator: ", ")) can't be changed from here now.") }
            for (s, _) in list { try Lightroom.checkClosed(s.path) }
            let how = "\(keyword ? "keyword" : "collection") “\(name)”"
            return try start("Lightroom: \(how)", commit: { "Lightroom: \($0)" }) { [cat] job in
                var out: [String] = []
                for (s, keys) in list where !job.isCancelled {
                    job.detail = s.name
                    _ = try Lightroom.prepare(s.path, backup: backup, job: job)
                    let n = try Lightroom.mark(s.path, paths: keys, name: name, keyword: keyword)
                    if keyword { try cat.addKeyword(s.id, keys, name) }
                    out.append("\(n) in \(s.name)" + (n < keys.count ? " (\(keys.count - n) are no longer in it)" : ""))
                }
                let away = all.count - list.count
                return "\(how): " + out.joined(separator: ", ") + (away > 0 ? "; \(away) catalog\(away == 1 ? "" : "s") not here now: not changed" : "")
            }
        case "album":
            try free()
            guard !name.isEmpty else { throw AppError("Type a name.") }
            let list = inLibraries(rows).compactMap { id, k in cat.sources[id].map { ($0, k) } }.filter { Place.sourceHere($0.0) }
            unlock()
            guard !list.isEmpty else { throw AppError("None of these photos is in a Photos library that can be changed from here.") }
            return try start("Adding to the album “\(name)”", commit: { $0 }) { job in
                var n = 0
                for (s, keys) in list where !job.isCancelled { n += try Actions.putInAlbum(s, keys: keys, library: s.kind == .library, album: name, job: job).count }
                return "\(n) photos are in the album “\(name)” in Photos"
            }
        case "copy":
            try free()
            let list = rows.compactMap { r in (r.library != nil ? cat.sourceOrLibrary(Catalog.split(r.item.id).0).map { ($0, r.photo) } : cat.photo(r.item.id)).map { (r.item.id, $0.0, $0.1) } }
            unlock()
            guard let dest = choose("Choose the folder to copy \(photos(list.count)) into (by date: YYYY/MM/DD)", "Copy Here", true, [], true) else { return #"{"cancelled":true}"# }
            try free()
            try leaveOutDestination(dest)
            return try start("Copying \(photos(list.count))", commit: { "Explore: \($0)" }) { [cat] job in try Actions.copy(cat, list, to: dest, job: job) }
        default: throw AppError("Unknown request explore/\(what)")
        }
    }
}
