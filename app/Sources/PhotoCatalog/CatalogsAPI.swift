import Foundation
import Photos

// What the Catalogs tab asks for: the list, one catalog's folders and photos, its checks (missing files, photos in more than
// one catalog) and what puts them right.

extension API {
    struct CatalogRow: Encodable { var id: String; var kind: String; var name: String; var path: String; var place: String; var here: Bool; var machine: String?
        var photos: Int; var videos: Int; var bytes: Int64; var prepared: Int; var read: String?
        var missing: Int                // files not where the catalog says, or that no list knows
        var unlisted: Int               // files there, but in no list
        var multi: Int                  // in another catalog too
        var leaving: Int                // being taken out
        var broken: Int                 // local: folders not found; a library or .lrcat that is not at its place: 1
        var folders: Int
        var hidden: Bool
        var zip: Bool                   // a zipped Lightroom catalog: only read
        var out: String? = nil          // a Photos library whose photos are all in this folder now
        var linked: String? = nil }     // the Lightroom catalog made from this Photos library, or the other way round

    /// Every catalog, the hidden ones too.
    func catalogRows() -> [CatalogRow] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let multi = cat.multiCounts()
        func row(_ id: String, _ kind: String, _ name: String, _ c: Content) -> CatalogRow {
            CatalogRow(id: id, kind: kind, name: name, path: "", place: "", here: true, machine: nil, photos: c.items.count, videos: c.videos, bytes: c.bytes, prepared: c.prepared, read: nil,
                       missing: c.count(.missing) + c.count(.unknown), unlisted: c.count(.unlisted), multi: multi[id] ?? c.multi, leaving: c.items.filter(\.leaving).count, broken: 0, folders: 0, hidden: cat.isHidden(id), zip: cat.sources[id]?.isZip == true)
        }
        return cat.locals.compactMap { l in
            guard let c = cat.content(l.id) else { return nil }
            let fs = folderRows(l)
            var r = row(l.id, "local", l.name, c)
            r.folders = fs.count; r.broken = fs.filter { $0.state == "gone" }.count
            r.here = fs.isEmpty || fs.contains { $0.state == "ok" }      // none: photos added one by one
            r.place = Set(fs.map(\.place)).sorted().joined(separator: ", ")
            return r
        } + cat.sources.values.filter { $0.kind != .folder }.sorted { $0.name < $1.name }.compactMap { s in
            guard let c = cat.content(s.id) else { return nil }
            var r = row(s.id, s.kind.rawValue, s.name, c)
            r.path = s.path; r.place = Place.label(s, nil); r.here = Place.sourceHere(s); r.machine = s.machine; r.read = s.imported
            r.out = s.out
            r.linked = s.kind == .library ? lightroomOf(s.id)?.id : s.library.flatMap { cat.sources[$0]?.id }
            if s.kind == .lightroom, let v = Place.volume(s.path) { r.place = "drive \(v)" }
            if s.kind != .photos, !r.here, shouldBeHere(s.path, s.machine) { r.broken = 1 }
            return r
        }
    }

    /// Its Mac is this one, or its drive is connected: what is not found is not there.
    private func shouldBeHere(_ path: String, _ machine: String?) -> Bool {
        Place.volume(path).map { FileManager.default.fileExists(atPath: "/Volumes/" + $0) } ?? (machine == Machine.name)
    }

    // MARK: a local catalog's folders

    struct FolderRow: Encodable { var source: String; var dir: String; var path: String; var place: String; var photos: Int
        var state: String               // ok, away (its Mac or drive is not here; the list is), nolist (its list is not on this Mac), gone
        var own: Bool; var suggestion: Suggestion? }

    func folderRows(_ l: LocalCatalog) -> [FolderRow] {
        var out: [FolderRow] = []
        for f in l.folders where f.out != true {
            let own = Marks.ownParent(f.dir), dir = own ?? f.dir
            guard let s = cat.sources[f.source] else {
                out.append(FolderRow(source: f.source, dir: f.dir, path: f.dir, place: "?", photos: 0, state: "gone", own: own != nil)); continue
            }
            if cat.photos[s.id]?[f.dir] != nil { continue }        // one photo taken in by itself
            let path = dir.isEmpty ? s.path : (s.path as NSString).appendingPathComponent(dir)
            let marks = l.marks(s.id), pre = dir.isEmpty ? "" : dir + "/"
            let n = (cat.photos[s.id] ?? [:]).keys.filter { (pre.isEmpty || $0.hasPrefix(pre)) && (own == nil || Marks.parent($0) == dir) && marks.photo($0) }.count
            let reach = shouldBeHere(s.path, s.machine), there = reach && FileManager.default.fileExists(atPath: path)
            let state: String
            if s.bm != nil {
                if let sf = cat.shared[s.id], sf.read { state = there ? "ok" : reach || (!dir.isEmpty && sf.count[dir] == nil) ? "gone" : "away" }
                else { state = bm != nil && cat.shared[s.id] == nil && !cat.shared.isEmpty ? "gone" : "nolist" }
            } else { state = there ? "ok" : reach ? "gone" : "away" }
            out.append(FolderRow(source: s.id, dir: f.dir, path: path, place: Place.label(s, nil), photos: n, state: state, own: own != nil))
        }
        return out.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    // MARK: missing files

    /// Where the files of a missing folder seem to be now.
    struct Suggestion: Encodable { var path: String; var found: Int; var of: Int; var place: String }
    struct MissingRow: Encodable { var dir: String; var own: Bool; var photos: Int; var of: Int; var unknown: Bool; var place: String; var names: [String]; var suggestion: Suggestion? }

    private func isMissing(_ s: Content.Status) -> Bool { s == .missing || s == .unknown }

    private func rows(_ c: Content, _ chosen: (Content.Item) -> Bool) -> [Whole.Row] {
        var files: [String: (total: Int, chosen: Int)] = [:]
        for i in c.items { files[i.dir, default: (0, 0)].total += 1; if chosen(i) { files[i.dir]!.chosen += 1 } }
        return Whole.rows(files, parent: Whole.absolute)
    }

    private func under(_ i: Content.Item, _ dir: String, own: Bool) -> Bool { i.dir == dir || (!own && i.dir.hasPrefix(dir + "/")) }

    func missingRows(_ s: Source, _ c: Content) -> [MissingRow] {
        var out: [MissingRow] = [], want: [String: [String]] = [:]
        let lost = c.items.filter { isMissing($0.status) }
        for r in rows(c, { self.isMissing($0.status) }) {
            let mine = lost.filter { under($0, r.dir, own: r.own) }
            if !r.own { want[r.dir] = mine.map { relative($0, r.dir) } }
            out.append(MissingRow(dir: r.dir, own: r.own, photos: r.chosen, of: r.total, unknown: mine.allSatisfy { $0.status == .unknown },
                                  place: Place.volume(r.dir).map { "drive \($0)" } ?? s.machine ?? "a Mac", names: r.own ? mine.prefix(100).map(\.name) : []))
        }
        let found = suggest(want, machine: s.machine)
        for i in out.indices where !out[i].own { out[i].suggestion = found[out[i].dir] }
        return out
    }

    private func relative(_ i: Content.Item, _ dir: String) -> String { i.dir == dir ? i.name : String(i.dir.dropFirst(dir.count + 1)) + "/" + i.name }

    /// For each missing folder and its files (relative paths): the place in the lists that holds files of the same names in the
    /// same subfolders, drives not connected included.
    func suggest(_ wanted: [String: [String]], machine: String?) -> [String: Suggestion] {
        guard !wanted.isEmpty else { return [:] }
        let low = { (x: String) in x.precomposedStringWithCanonicalMapping.lowercased() }
        let last = Catalog.last
        var names: [String: [(String, String)]] = [:]       // file name → (folder, "/" + relative path) of a few files of each folder
        for (dir, files) in wanted {
            let n = min(files.count, 40)
            for i in 0..<n { let rel = files[i * files.count / n]; names[low(last(rel)), default: []].append((dir, "/" + low(rel))) }
        }
        struct Spot: Hashable { var source: String; var base: String }
        var votes: [String: [Spot: Int]] = [:]
        for s in cat.sources.values where s.kind == .folder && (s.machine == nil || s.machine == machine ?? Machine.name) {
            let keys = Array((cat.photos[s.id] ?? [:]).keys)
            let hits = Catalog.inParts(keys.count) { r -> [(String, Spot)] in
                keys[r].flatMap { k -> [(String, Spot)] in
                    guard let ws = names[low(last(k))] else { return [] }
                    let full = (s.path + "/" + k).precomposedStringWithCanonicalMapping, l = full.lowercased()
                    return ws.compactMap { l.hasSuffix($0.1) ? ($0.0, Spot(source: s.id, base: String(full.dropLast($0.1.count)))) : nil }
                }
            }
            for h in hits { for (dir, spot) in h { votes[dir, default: [:]][spot, default: 0] += 1 } }
        }
        var out: [String: Suggestion] = [:]
        for (dir, spots) in votes {
            let files = wanted[dir]!
            var best: Suggestion?
            // the most files; then a place that can be read now
            let order = spots.sorted { ($0.value, $1.key.base) > ($1.value, $0.key.base) }.prefix(5).map(\.key)
            for spot in order.filter({ dirThere($0.base) }) + order.filter({ !dirThere($0.base) }) where low(spot.base) != low(dir) {
                // a few files with common names prove little: the folder's name must be the same too
                if files.count < 5, low((spot.base as NSString).lastPathComponent) != low((dir as NSString).lastPathComponent) { continue }
                guard let s = cat.sources[spot.source], let m = cat.photos[s.id] else { continue }
                let skip = s.path.count + 1, inside = spot.base == s.path ? "" : spot.base.hasPrefix(s.path + "/") ? spot.base.dropFirst(skip) + "/" : nil
                let n = files.filter { f in inside.map { m[$0 + f] != nil } ?? listed(spot.base + "/" + f, s.id) }.count
                if n * 2 >= files.count, n > best?.found ?? 0 { best = Suggestion(path: spot.base, found: n, of: files.count, place: Place.label(s, nil)) }
            }
            out[dir] = best
        }
        return out
    }

    private func dirThere(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }

    private func listed(_ path: String, _ sid: String) -> Bool {
        guard let s = cat.sources[sid], path.hasPrefix(s.path + "/") else { return false }
        return cat.photos[sid]?[String(path.dropFirst(s.path.count + 1))] != nil
    }

    /// How many of a missing folder's files are in `new`: on disk when it can be read, else in the lists.
    private func found(_ files: [String], in new: String) -> Int {
        if FileManager.default.fileExists(atPath: new) { return files.filter { FileManager.default.fileExists(atPath: new + "/" + $0) }.count }
        return cat.sources.values.filter { $0.kind == .folder }.map { s in files.filter { listed(new + "/" + $0, s.id) }.count }.max() ?? 0
    }

    // MARK: photos

    struct ItemView: Encodable { var id: String; var entry: String?; var name: String; var path: String; var taken: String?; var size: Int64?; var video: Bool; var here: Bool
        var status: String; var leaving: Bool; var others: [String]; var decision: String?; var kind: String }

    /// A photo as the page shows it (Catalogs, Explore).
    func itemView(_ i: Content.Item, others: [String]) -> ItemView {
        let x = cat.photoOrVideo(i.id), s = x?.0, p = x?.1
        return ItemView(id: i.id, entry: i.entry, name: i.name, path: s.flatMap { s in p.flatMap { Place.file(s, $0) } } ?? "", taken: p?.taken, size: p?.size, video: p?.video == true,
                        here: s != nil && p != nil && Place.here(s!, p!), status: i.status.rawValue, leaving: i.leaving, others: others,
                        decision: cat.decisions[i.id]?.action, kind: s?.kind.rawValue ?? "")
    }

    /// Whether a photo of this catalog is in no other one (not hidden), as this file or as a copy.
    private func onlyHere(_ i: Content.Item, _ id: String, _ pictures: [String: Set<String>]) -> Bool {
        !i.leaving && i.others.isEmpty && (pictures[i.id] ?? []).subtracting([id]).isEmpty
    }

    /// The photos of a catalog under a folder. `filter`: missing, multi (in another catalog too), only (in no other), leaving.
    private func photosView(_ id: String, _ c: Content, _ body: [String: Any]) throws -> String {
        let dir = body["dir"] as? String ?? "", filter = body["filter"] as? String ?? ""
        let offset = max(0, body["offset"] as? Int ?? 0), limit = min(max(1, body["limit"] as? Int ?? 120), 1000)
        let pictures = filter == "multi" || cat.groups.count > 0 ? cat.pictureCatalogs() : [:]
        func others(_ i: Content.Item) -> [String] { i.leaving ? [] : Set(i.others).union(pictures[i.id] ?? []).subtracting([id]).sorted() }
        let list = c.items.filter { i in
            guard dir.isEmpty || i.dir == dir || i.dir.hasPrefix(dir + "/") else { return false }
            switch filter { case "missing": return isMissing(i.status); case "multi": return !others(i).isEmpty; case "only": return onlyHere(i, id, pictures); case "leaving": return i.leaving; default: return true }
        }
        let page = list.dropFirst(offset).prefix(limit).map { itemView($0, others: others($0).map(cat.catalogName)) }
        struct Page: Encodable { var total: Int; var photos: [ItemView]; var ids: [String]? }
        // to choose all of them, not only those shown
        return try JSON.string(Page(total: list.count, photos: Array(page), ids: filter == "multi" ? list.map { $0.entry ?? $0.id } : nil))
    }

    // MARK: requests

    private func local(_ body: [String: Any]) throws -> LocalCatalog {
        guard let id = body["id"] as? String, let l = cat.catalogs[id], l.deleted != true else { throw AppError("Unknown local catalog.") }
        return l
    }
    private func free() throws { guard !busy else { throw AppError("Wait until the running task ends.") } }

    func catalogRequest(_ what: String, _ body: [String: Any]) throws -> String {
        let id = body["id"] as? String ?? ""
        func content() throws -> Content { if id == Self.looseId { return looseCatalog().content }; guard let c = cat.content(id) else { throw AppError("Unknown catalog.") }; return c }
        switch what {
        case "new":
            let name = (body["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw AppError("Give the catalog a name.") }
            if let same = cat.locals.first(where: { $0.name.lowercased() == name.lowercased() }) { throw AppError("There is already a \(same.hidden == true ? "hidden " : "")local catalog named \(name).") }
            let c = LocalCatalog(id: "C" + String(UUID().uuidString.prefix(8)).lowercased(), name: name, added: isoNow(), changed: isoNow(), folders: [])
            cat.lock.lock(); cat.catalogs[c.id] = c; cat.lock.unlock()
            try cat.saveCatalogs()
            git.commit("New local catalog \(name)")
            return try json(["id": c.id, "name": name])
        case "rename":
            let l = try local(body), name = (body["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw AppError("No name.") }
            try cat.updateCatalog(l.id) { $0.name = name }
            git.commit("Rename \(l.name) to \(name)")
        case "hide":
            try free()
            let on = body["on"] as? Bool ?? true, name = cat.catalogName(id)
            try cat.setHidden(id, on)
            git.commit("\(on ? "Hide" : "Show") \(name)")
            return try json(["name": name, "hidden": on])
        case "delete":
            try free()
            let l = try local(body)
            try cat.updateCatalog(l.id) { $0.deleted = true; $0.folders = [] }
            try cat.dropUnusedFolders()
            git.commit("Remove the local catalog \(l.name)")
        case "open":
            cat.lock.lock(); defer { cat.lock.unlock() }
            let c = id == Self.looseId ? looseCatalog(fresh: true).content : try content()
            struct Unlisted: Encodable { var dir: String; var photos: Int }
            struct Open: Encodable { var row: CatalogRow; var folders: [FolderRow]?; var single: Int; var missing: [MissingRow]; var unlisted: [Unlisted]; var left: Int; var only: Int; var takeOut: String }
            guard let row = id == Self.looseId ? looseRow(c) : catalogRows().first(where: { $0.id == id }) else { throw AppError("Unknown catalog.") }
            var folders = cat.catalogs[id].map(folderRows)
            if folders != nil {
                // what was known of a missing folder's photos says where they are now
                for (i, f) in folders!.enumerated() where f.state == "gone" && !f.own {
                    let pre = f.dir.isEmpty ? "" : f.dir + "/"
                    let known = Set((cat.spare[f.source] ?? [:]).keys).union((cat.photos[f.source] ?? [:]).keys).filter { $0.hasPrefix(pre) }.map { String($0.dropFirst(pre.count)) }
                    if !known.isEmpty { folders![i].suggestion = suggest([f.path: known], machine: cat.sources[f.source]?.machine)[f.path] }
                }
            }
            let s = cat.sources[id], pictures = cat.pictureCatalogs()
            return try JSON.string(Open(row: row, folders: folders, single: cat.catalogs[id]?.folders.filter { $0.out != true && cat.photos[$0.source]?[$0.dir] != nil }.count ?? 0, missing: s?.kind == .lightroom ? missingRows(s!, c) : [],
                                        unlisted: rows(c) { $0.status == .unlisted }.map { Unlisted(dir: $0.dir, photos: $0.chosen) }, left: c.count(.out), only: c.items.reduce(0) { $0 + (onlyHere($1, id, pictures) ? 1 : 0) }, takeOut: Lightroom.takeOut))
        case "to-lightroom": return try libraryToLightroom(body)
        case "move-out": return try moveOut(body)
        case "folders":
            cat.lock.lock(); defer { cat.lock.unlock() }
            let c = try content(), dir = body["dir"] as? String ?? ""
            struct Dir: Encodable { var dir: String; var name: String; var photos: Int; var folders: Int }
            let top = id == Self.looseId && dir.isEmpty
            let list = c.children(dir).map { Dir(dir: $0.dir, name: top ? looseName($0.dir) : $0.name, photos: c.total[$0.dir] ?? 0, folders: c.kids[$0.dir]?.count ?? 0) }
            return try JSON.string(top ? list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } : list)
        case "loose": return try looseFolder(body["dir"] as? String ?? "")
        case "photos":
            cat.lock.lock(); defer { cat.lock.unlock() }
            return try photosView(id, content(), body)
        case "include":
            // a folder of Backup Manager's drives, taken in or left out; `loose`: only what is in no catalog in it
            try free()
            let l = try local(body), dir = body["dir"] as? String ?? "", on = body["on"] as? Bool ?? true
            guard let sid = body["source"] as? String, let s = cat.sources[sid], s.kind == .folder else { throw AppError("Unknown folder.") }
            let dirs = on && body["loose"] as? Bool == true ? looseCatalog(fresh: true).folders(cat, sid, dir).map(\.dir) : [dir]
            guard !dirs.isEmpty else { throw AppError("Nothing in no catalog there any more.") }
            if on { for d in dirs { try takeIn(s, d) } }
            try cat.updateCatalog(l.id) { c in var m = c.marks(sid); for d in dirs { m.set(d, on) }; c.set(sid, m) }
            if !on { try letGo(sid) }
            git.commit("\(l.name): \(on ? "take in" : "leave out") \(s.name)\(dir.isEmpty ? "" : "/" + dir)")
        case "add-folder":
            try free()
            let l = try local(body)
            guard let u = (body["path"] as? String).map({ URL(fileURLWithPath: $0) }) ?? choose("Choose a folder with photos to add to \(l.name)", "Add", true, [], false) else { return #"{"cancelled":true}"# }
            let path = u.standardizedFileURL.path
            try addFolder(path) { [self] sid, dir in
                try cat.updateCatalog(l.id) { c in var m = c.marks(sid); m.set(dir, true); c.set(sid, m) }
                git.commit("\(l.name): take in \(path)")
            }
            // a folder that was in the lists already (else the task that lists it reads them)
            let its = Set(cat.catalogs[l.id]?.folders.map(\.source) ?? [])
            if !busy, detailsWaiting(its) {
                _ = try start("Reading details", commit: { "Read details: \($0)" }) { [self] job in try prepare(job, catalogs: [l.id], fingerprints: false) }
            }
            onChange()
            return try json(["name": u.lastPathComponent])
        case "map-check":
            cat.lock.lock(); let c = try content(); cat.lock.unlock()
            guard let dir = body["dir"] as? String else { throw AppError("Unknown folder.") }
            guard let u = (body["new"] as? String).map({ URL(fileURLWithPath: $0) }) ?? choose("Choose where \(dir) is now", "Choose", true, [], false) else { return #"{"cancelled":true}"# }
            let path = u.standardizedFileURL.path
            guard path != dir else { throw AppError("That is the place the catalog has already.") }
            let files = c.items.filter { isMissing($0.status) && under($0, dir, own: false) }.map { relative($0, dir) }
            let n = found(files, in: path)
            guard n > 0 else { throw AppError("None of the \(files.count) photos of \(dir) are in \(path). Choose the folder that took its place.") }
            return try json(["path": path, "found": n, "of": files.count])
        case "map":
            // a local catalog's folder is somewhere else now
            try free()
            let l = try local(body)
            guard let sid = body["source"] as? String, let dir = body["dir"] as? String else { throw AppError("Unknown folder.") }
            if let s = cat.sources[sid], s.bm == nil, dir.isEmpty, body["new"] == nil { return try relocate(sid) }
            guard let u = (body["new"] as? String).map({ URL(fileURLWithPath: $0) }) ?? choose("Choose where the folder is now", "Choose", true, [], false) else { return #"{"cancelled":true}"# }
            let new = u.standardizedFileURL.path
            try addFolder(new) { [self] nsid, ndir in
                guard (nsid, ndir) != (sid, dir) else { throw AppError("That is the place the catalog has already.") }
                var n = 0
                if Marks.ownParent(dir) == nil { n = try cat.carry(from: (sid, dir), to: (nsid, ndir)) }
                try cat.updateCatalog(l.id) { c in
                    // what was left out inside it stays left out
                    var old = c.marks(sid), pre = dir.isEmpty ? "" : dir + "/"
                    if Marks.ownParent(dir) != nil { pre = "\u{0}" }
                    let inner = old.m.filter { $0.key != dir && $0.key.hasPrefix(pre) }
                    old.m = old.m.filter { $0.key != dir && !$0.key.hasPrefix(pre) }
                    c.set(sid, old)
                    var m = c.marks(nsid); m.set(ndir, true)
                    for (k, v) in inner { m.m[(ndir.isEmpty ? "" : ndir + "/") + k.dropFirst(pre.count)] = v }
                    c.set(nsid, m)
                }
                try letGo(sid)
                git.commit("\(l.name): \(dir.isEmpty ? sid : dir) is now \(new)\(n > 0 ? " (\(n) photos recognized)" : "")")
            }
            onChange()
            return try json(["path": new])
        case "refresh":
            if cat.catalogs[id] == nil { return try startImport(id) }
            let l = try local(body)
            let list = Set(l.folders.map(\.source)).compactMap { cat.sources[$0] }.sorted { $0.name < $1.name }
            let here = list.filter(Place.sourceHere)
            guard !here.isEmpty else { throw AppError(list.isEmpty ? "\(l.name) has no folders yet." : "None of the folders of \(l.name) can be read from here now.") }
            return try start("Refreshing \(l.name)", commit: { "Refresh \(l.name): \($0)" }) { [self] job in
                var out: [String] = []
                for s in here where !job.isCancelled {
                    job.detail = s.name
                    let r = s.bm != nil ? try scanNow(s) : try Importer.listFolder(s, cat: cat, task: job).text
                    if s.bm == nil { try cat.updateSource(s.id) { $0.imported = isoNow() } }
                    job.say("\(s.name): \(r)"); out.append("\(s.name): \(r)")
                }
                for s in list where !Place.sourceHere(s) { job.say("\(s.name) is on \(Place.label(s, nil)): not refreshed") }
                return out.joined(separator: "; ") + readDetails(job, Set(here.map(\.id))) + (here.count < list.count ? "; \(list.count - here.count) not here now" : "")
            }
        case "take-out": return try takeOut(id, body)
        case "stay":
            // Photos can't say what was taken out of the album: the user does
            guard let s = cat.sources[id], s.kind == .library || s.kind == .photos else { throw AppError("In Lightroom, take them out of the collection “\(Lightroom.takeOut)”, then read the catalog again.") }
            try cat.setLeaving(id, (cat.photos[id] ?? [:]).filter { $0.value.leaving != nil }.map(\.key), nil)
            git.commit("\(s.name): nothing to take out")
        default: throw AppError("Unknown request catalog/\(what)")
        }
        return #"{"ok":true}"#
    }

    /// A folder of Backup Manager's that was left out of PhotoCatalog, or is a backup copy, is listed when a catalog takes it.
    private func takeIn(_ s: Source, _ dir: String) throws {
        guard s.bm != nil, let bm else { return }
        let ex = Exclusions(s), out = Marks.ownParent(dir).map(ex.hasFiles(in:)) ?? ex.has(dir)
        guard out || !cat.inUse(s) else { return }
        try include(s.id, dir, true)
        try cat.follow(bm, only: s.id)
    }

    /// No catalog takes a backup copy, or a folder added by hand, any more: it is not listed any more.
    private func letGo(_ sid: String) throws {
        if let s = cat.sources[sid], s.bm != nil, s.useCopy == true, !cat.locals.contains(where: { !$0.marks(sid).m.isEmpty }) {
            try include(sid, "", false)
            if let bm { try cat.follow(bm, only: sid) }
        }
        try cat.dropUnusedFolders()
    }

    /// Finds the folder in the lists (or adds it: Backup Manager keeps it when it is there), then `then` with its source and
    /// its place in it. A new one is listed in the background.
    func addFolder(_ path: String, then: @escaping (String, String) throws -> Void) throws {
        var isDir: ObjCBool = false
        let there = FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        let p = path.precomposedStringWithCanonicalMapping, machine = Place.machine(for: p)
        // the innermost folder that holds it; not a backup copy
        let known = cat.sources.values.filter { s in
            let q = s.path.precomposedStringWithCanonicalMapping.lowercased()
            return s.kind == .folder && s.machine == machine && (s.bm == nil || cat.shared[s.id].map { $0.copyOf == nil } == true) && (p.lowercased() == q || p.lowercased().hasPrefix(q + "/"))
        }.max { $0.path.count < $1.path.count }
        if let s = known {
            let dir = String(p.dropFirst(s.path.precomposedStringWithCanonicalMapping.count + 1))
            guard there || dir.isEmpty || cat.shared[s.id]?.count[dir] != nil else { throw AppError("\(path) is not there.") }
            try takeIn(s, dir)
            return try then(s.id, dir)
        }
        guard there else { throw AppError("\(path) is not on this Mac now.") }
        if bm != nil { return try addToBackupManager(p) { try then($0, "") } }
        var s = Source(id: "S" + String(UUID().uuidString.prefix(8)).lowercased(), kind: .folder, path: path, name: (path as NSString).lastPathComponent, machine: machine, user: Machine.user, added: isoNow())
        if let v = Place.volume(path) { s.name += " (\(v))" }
        let new = s
        _ = try start("Listing \(s.name)", commit: { "List \(new.name): \($0)" }) { [self] job in
            try cat.addSource(new)
            let r = try Importer.listFolder(new, cat: cat, task: job).text
            try cat.updateSource(new.id) { $0.imported = isoNow() }
            // once its files are known: what was known of them in another place can come with them
            try then(new.id, "")
            return r + readDetails(job, [new.id])
        }
    }

    /// Without Backup Manager, nothing lists the folders of a Lightroom catalog's photos: they are listed as the catalog is
    /// read (in no local catalog; only so that its photos are known).
    func listFolders(of l: Source, _ job: Job) throws -> String {
        guard bm == nil, let c = cat.content(l.id) else { return "" }
        var n = 0
        for r in rows(c, { $0.status == .unlisted }) where !job.isCancelled && !r.dir.contains(".photoslibrary/") {
            var s = Source(id: "S" + String(UUID().uuidString.prefix(8)).lowercased(), kind: .folder, path: r.dir, name: (r.dir as NSString).lastPathComponent, machine: Place.machine(for: r.dir), user: Machine.user, added: isoNow())
            if let v = Place.volume(r.dir) { s.name += " (\(v))" }
            // one listed a moment ago may hold it already
            guard !cat.sources.values.contains(where: { $0.kind == .folder && (r.dir == $0.path || r.dir.hasPrefix($0.path + "/")) && $0.machine == s.machine }) else { continue }
            try cat.addSource(s)
            _ = try Importer.listFolder(s, cat: cat, task: job)
            try cat.updateSource(s.id) { $0.imported = isoNow() }
            n += 1
        }
        return n == 0 ? "" : "; \(n) of its folders listed"
    }

    // MARK: taking photos out of a catalog

    /// Photos in more than one catalog, taken out of this one: a local catalog leaves them out; in Lightroom they go to a
    /// collection and in Photos to an album, for the user to remove there. Never the last catalog a picture is in: hidden and zipped
    /// ones don't count.
    private func takeOut(_ id: String, _ body: [String: Any]) throws -> String {
        let want = Set(body["ids"] as? [String] ?? []), backup = body["backup"] as? Bool ?? true
        cat.lock.lock(); defer { cat.lock.unlock() }
        guard let c = cat.content(id) else { throw AppError("Unknown catalog.") }
        guard cat.sources[id]?.isZip != true else { throw AppError("\(cat.catalogName(id)) is zipped: it is only read, never changed.") }
        let pictures = cat.pictureCatalogs(), zips = Set(cat.sources.values.filter(\.isZip).map(\.id))
        let chosen = c.items.filter { !$0.leaving && want.contains($0.entry ?? $0.id) }
        let list = chosen.filter { !Set($0.others).union(pictures[$0.id] ?? []).subtracting([id]).subtracting(zips).isEmpty }
        guard !list.isEmpty else { throw AppError("Choose photos that are in another catalog too" + (zips.isEmpty ? "." : " (a zipped one doesn't count).")) }
        let stay = chosen.count - list.count, note = stay > 0 ? "; \(stay) stay: they are in no other catalog\(zips.isEmpty ? "" : " that isn't zipped")" : ""
        if let l = cat.catalogs[id] {
            try free()
            try cat.updateCatalog(id) { c in
                for (sid, xs) in Dictionary(grouping: list.map { Catalog.split($0.id) }, by: \.0) { var m = c.marks(sid); for x in xs { m.setPhoto(x.1, false) }; c.set(sid, m) }
            }
            git.commit("\(l.name): \(list.count) photos taken out")
            return try json(["message": "\(list.count) photos taken out of \(l.name)\(note)"])
        }
        guard let s = cat.sources[id] else { throw AppError("Unknown catalog.") }
        guard Place.sourceHere(s) else { throw AppError("\(s.name) is on \(Place.label(s, nil)): do this where it is.") }
        let name = Lightroom.takeOut
        if s.kind == .lightroom {
            try Lightroom.checkClosed(s.path)
            let keys = list.compactMap { $0.entry.map { Catalog.split($0).1 } }
            return try start("Taking photos out of \(s.name)", commit: { "\(s.name): \($0)" }) { [cat] job in
                _ = try Lightroom.prepare(s.path, backup: backup, job: job)
                let n = try Lightroom.mark(s.path, paths: keys, name: name, keyword: false)
                try cat.setLeaving(id, keys, isoNow())
                return "\(n) photos are in the collection “\(name)” of \(s.name). In Lightroom, open it, select all and remove them from the catalog (not from disk), then read the catalog again" + note
            }
        }
        let keys = list.map { Catalog.split($0.id).1 }, library = s.kind == .library
        return try start("Taking photos out of \(s.name)", commit: { "\(s.name): \($0)" }) { [cat] job in
            let done = try Actions.putInAlbum(s, keys: keys, library: library, album: name, job: job)
            try cat.setLeaving(id, done, isoNow())
            return "\(done.count) photos are in the album “\(name)” in Photos: delete them there, then refresh \(s.name)" + note
        }
    }
}
