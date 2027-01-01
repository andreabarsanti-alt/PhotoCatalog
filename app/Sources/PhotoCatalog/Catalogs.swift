import Foundation

// Photos belong to catalogs: Lightroom catalogs, Photos libraries, and local catalogs (folders put together here). The
// folder sources (Backup Manager's drives, folders added by hand) only say which files exist and what is known of them: a
// folder photo is in the local catalogs that take its folder, and in the Lightroom catalogs that list its file. A photo in
// no catalog takes no part in Duplicates, Clean and Export.

/// A local catalog: folders of the folder sources. The nearest mark around a file decides (a folder taken in, a folder in
/// it left out). Deleting leaves a line marked deleted, so that a Sync does not bring it back.
struct LocalCatalog: Codable {
    var id: String
    var name: String
    var added: String
    var changed: String             // the newest wins after a Sync
    var folders: [Mark]
    var deleted: Bool? = nil
    var hidden: Bool? = nil         // left out of everything but its own page
    /// `dir`: a folder of the source ("" all of it), "x/." the files directly in x, or one photo's key.
    struct Mark: Codable { var source: String; var dir: String; var out: Bool? = nil }

    func marks(_ source: String) -> Marks { Marks(m: Dictionary(folders.filter { $0.source == source }.map { ($0.dir, $0.out != true) }, uniquingKeysWith: { _, b in b })) }
    mutating func set(_ source: String, _ x: Marks) {
        folders = folders.filter { $0.source != source }
        // nothing taken in: nothing to remember
        if x.m.values.contains(true) { folders += x.m.map { Mark(source: source, dir: $0.key, out: $0.value ? nil : true) } }
        folders.sort { ($0.source, $0.dir) < ($1.source, $1.dir) }
    }
}

/// What a local catalog takes (true) and leaves (false) of one source.
struct Marks {
    var m: [String: Bool] = [:]

    func folder(_ dir: String) -> Bool {
        var d = dir
        while true {
            if let v = m[d] { return v }
            if d.isEmpty { return false }
            d = d.lastIndex(of: "/").map { String(d[..<$0]) } ?? ""
        }
    }
    func files(in dir: String) -> Bool { m[Exclusions.own(dir)] ?? folder(dir) }
    func photo(_ key: String) -> Bool { m[key] ?? files(in: Self.parent(key)) }
    static func parent(_ key: String) -> String { key.utf8.lastIndex(of: 47).map { String(key[..<$0]) } ?? "" }

    /// "on", "off", or "part" when something in it is marked otherwise.
    func state(_ dir: String) -> String {
        if let p = Self.ownParent(dir) { return files(in: p) ? "on" : "off" }
        let v = folder(dir)
        return m.contains { $0.value != v && $0.key != dir && (dir.isEmpty || $0.key.hasPrefix(dir + "/")) } ? "part" : v ? "on" : "off"
    }
    /// The folder whose own files "x/." stands for.
    static func ownParent(_ dir: String) -> String? { dir == "." ? "" : dir.hasSuffix("/.") ? String(dir.dropLast(2)) : nil }

    /// Takes a folder (or a folder's own files) in or leaves it out, whatever was marked inside it.
    mutating func set(_ dir: String, _ on: Bool) {
        m = dir.isEmpty ? [:] : m.filter { $0.key != dir && !$0.key.hasPrefix(dir + "/") }
        if (Self.ownParent(dir).map(files(in:)) ?? folder(dir)) != on { m[dir] = on }
    }
    mutating func setPhoto(_ key: String, _ on: Bool) { m[key] = nil; if photo(key) != on { m[key] = on } }
}

/// The last Find duplicates: when, by what, on which catalogs (none: all).
struct Search: Codable { var at: String; var signals: [String]; var and: Bool; var catalogs: [String]? = nil }

extension Catalog {
    /// The local catalogs, the hidden ones too.
    var locals: [LocalCatalog] { lock.lock(); defer { lock.unlock() }; return catalogs.values.filter { $0.deleted != true }.sorted { $0.name < $1.name } }

    /// The catalogs a photo is in (ids): a Photos library's own, a folder photo's local ones and the Lightroom ones that list
    /// it; for a Lightroom entry, those of its file. Catalogs it is being taken out of don't count, nor hidden ones, except
    /// `opened`: the one whose page is shown.
    func catalogs(of pid: String, opened: String? = nil) -> [String] { let (s, k) = Self.split(pid); return catalogs(s, k, opened: opened) }
    func catalogs(_ sid: String, _ key: String, opened: String? = nil) -> [String] {
        lock.lock(); defer { lock.unlock() }
        guard let s = sources[sid] else { return [] }
        func listing(_ entries: [String]) -> [String] {
            entries.compactMap { e in let (l, k) = Self.split(e); return photos[l]?[k].map { $0.leaving == nil && $0.marked == nil } == true ? l : nil }
        }
        var out: [String]
        switch s.kind {
        case .library, .photos:
            out = photos[sid]?[key]?.leaving == nil && (s.hidden != true || sid == opened) ? [sid] : []
            if let es = lightroom.folder[Self.id(sid, key)] { out += listing(es) }
        case .lightroom:
            let id = Self.id(sid, key)
            if let f = lightroom.entry[id]?.first { return catalogs(of: f, opened: opened) }
            out = listing((s.hidden != true || sid == opened ? [id] : []) + (sharedEntries[id] ?? []))
        case .folder:
            out = localCatalogs(sid, key).filter { $0 == opened || catalogs[$0]?.hidden != true }
            if let es = lightroom.folder[Self.id(sid, key)] { out += listing(es) }
        }
        if out.count > 1 { var seen = Set<String>(); out = out.filter { seen.insert($0).inserted } }
        return out
    }

    func isHidden(_ id: String) -> Bool { (catalogs[id]?.hidden ?? sources[id]?.hidden) == true }

    /// The hidden catalogs that have this file (as this photo, or as the same file in another folder source).
    func hiddenCatalogs(of pid: String) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        var out = Set<String>()
        for id in [pid] + (twins[pid] ?? []) {
            let (s, k) = Self.split(id)
            guard sources[s]?.kind == .folder else { continue }
            out.formUnion(localCatalogs(s, k).filter(isHidden))
            for e in lightroom.hidden[id] ?? [] { let (l, x) = Self.split(e); if let p = photos[l]?[x], p.leaving == nil, p.marked == nil { out.insert(l) } }
        }
        return out
    }

    /// Every local catalog that takes the photo, the hidden ones too.
    private func localCatalogs(_ sid: String, _ key: String) -> [String] {
        let marks: [(String, Marks)]
        if let c = marksCache[sid] { marks = c } else {
            marks = locals.map { ($0.id, $0.marks(sid)) }.filter { !$0.1.m.isEmpty }
            marksCache[sid] = marks
        }
        if marks.isEmpty { return [] }
        let dir = Marks.parent(key), base: [String]
        if let b = dirCache[sid]?[dir] { base = b } else { base = marks.filter { $0.1.files(in: dir) }.map(\.0); dirCache[sid, default: [:]][dir] = base }
        guard marks.contains(where: { $0.1.m[key] != nil }) else { return base }
        return marks.filter { $0.1.photo(key) }.map(\.0)
    }

    func isMember(_ pid: String) -> Bool { !catalogs(of: pid).isEmpty }

    /// In a scope, "All photos": also the folder photos in no catalog.
    static let everything = "everything"
    static func all(_ scope: [String]?) -> Bool { scope?.contains(everything) == true }

    /// A folder photo in no catalog at all, not even a hidden one: only All photos has it.
    func isLoose(_ pid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let (s, k) = Self.split(pid)
        return sources[s]?.kind == .folder && photos[s]?[k] != nil && !isMember(pid) && hiddenCatalogs(of: pid).isEmpty
    }

    /// Whether decisions on a photo count: it is in a catalog, or in none but it was decided, or is in a group, through All photos.
    func isUsed(_ pid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if isMember(pid) { return true }
        if groupedCache == nil { groupedCache = Set(groups.flatMap(\.photos)) }
        return (decisions[pid]?.loose == true || groupedCache!.contains(pid)) && isLoose(pid)
    }

    /// Whether a photo is in one of these catalogs (none: in any; `everything`: or in none) and on one of these drives or Macs ("place:" and the
    /// name `Place.label` gives; none: anywhere).
    func inScope(_ scope: [String]?) -> (String) -> Bool {
        guard let scope, !scope.isEmpty else { return isMember }
        let s = Set(scope.filter { !$0.hasPrefix(Self.placeMark) })
        let member: (String) -> Bool = s.contains(Self.everything) ? { self.isMember($0) || self.isLoose($0) } : s.isEmpty ? isMember : { self.catalogs(of: $0).contains(where: s.contains) }
        guard let on = sourcesOn(scope) else { return member }
        return { on.contains(Self.split($0).0) && member($0) }
    }
    static let placeMark = "place:"

    /// The sources on the drives or Macs a scope names (nil: it names none, so all).
    func sourcesOn(_ scope: [String]?) -> Set<String>? {
        let places = Set((scope ?? []).filter { $0.hasPrefix(Self.placeMark) }.map { String($0.dropFirst(Self.placeMark.count)) })
        guard !places.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        return Set((Array(sources.values) + finalCuts.values.map(\.source)).filter { places.contains(Place.label($0, nil)) }.map(\.id))
    }

    /// Name of a catalog of any kind (or of a drive a search was limited to).
    func catalogName(_ id: String) -> String { id == Self.everything ? "all photos" : id.hasPrefix(Self.placeMark) ? String(id.dropFirst(Self.placeMark.count)) : catalogs[id]?.name ?? sources[id]?.name ?? id }

    /// Photo → the catalogs that hold the same picture, as this file or as a copy (groups of the same picture, discards left out).
    func pictureCatalogs() -> [String: Set<String>] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: Set<String>] = [:]
        for g in groups where g.signals["phash"] == true {
            let c = g.photos.reduce(into: Set<String>()) { if decisions[$1]?.action != "discard" { $0.formUnion(catalogs(of: $1)) } }
            for id in g.photos { out[id, default: []].formUnion(c) }
        }
        return out
    }

    // MARK: changes

    /// Before 4.0 every folder added by hand was in the catalog: they go to one local catalog. Backup Manager's drives do not
    /// (folders are chosen from them). Once: the file is there from then on. True when it was made.
    func startCatalogs() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !FileManager.default.fileExists(atPath: catalogsFile.path) else { return false }
        let mine = sources.values.filter { $0.kind == .folder && $0.bm == nil }.sorted { $0.id < $1.id }
        if !mine.isEmpty { catalogs["Cfolders"] = LocalCatalog(id: "Cfolders", name: "Folders", added: isoNow(), changed: isoNow(), folders: mine.map { .init(source: $0.id, dir: "") }) }
        try saveCatalogs()
        return true
    }

    func updateCatalog(_ id: String, _ f: (inout LocalCatalog) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard var c = catalogs[id], c.deleted != true else { throw AppError("Unknown local catalog.") }
        f(&c); c.changed = isoNow(); catalogs[id] = c
        try saveCatalogs()
        try pruneGroups()
    }

    /// Groups lose the photos that are in no catalog any more, unless they come from All photos (`all`; else what the last
    /// search was). Their decisions stay, and count again if they come back.
    func pruneGroups(all: Bool? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        let all = all ?? Self.all(search?.catalogs)
        var changed = false
        groups = groups.compactMap { g in
            let left = g.photos.filter { let (s, k) = Self.split($0); return photos[s]?[k] == nil || isMember($0) || (all && isLoose($0)) }
            if left.count == g.photos.count { return g }
            changed = true
            var g = g; g.photos = left
            return left.count >= 2 ? g : nil
        }
        if changed { try saveGroups() }
    }

    /// Folders added by hand that no catalog uses any more are forgotten. (Backup Manager's are only an index: they stay.)
    func dropUnusedFolders() throws {
        for s in sources.values where s.kind == .folder && s.bm == nil {
            if !locals.contains(where: { $0.marks(s.id).m.values.contains(true) }), Lightroom.entriesInside(self, folder: s).isEmpty { try removeSource(s.id) }
        }
    }

    /// What is known of the photos of a folder that moved (details, fingerprints, decisions) goes to the files of the same
    /// name and size in its new place. Returns how many.
    func carry(from old: (String, String), to new: (String, String)) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        guard old != new, var m = photos[new.0] else { return 0 }
        let pre = old.1.isEmpty ? "" : old.1 + "/", to = new.1.isEmpty ? "" : new.1 + "/"
        var n = 0
        for (k, p) in (spare[old.0] ?? [:]).merging(photos[old.0] ?? [:], uniquingKeysWith: { _, b in b }) where p.known && k.hasPrefix(pre) {
            let nk = to + k.dropFirst(pre.count)
            guard let q = m[nk], !q.known, q.size == p.size else { continue }
            var x = p; x.key = nk; x.name = q.name; x.mtime = q.mtime
            m[nk] = x; n += 1
            let a = Self.id(old.0, k), b = Self.id(new.0, nk)
            if let d = decisions[a], d.done == nil, decisions[b] == nil { decisions[b] = Decision(id: b, action: d.action, at: d.at, done: nil, by: d.by, loose: d.loose); decisions[a] = nil }
            if let t = tags[a], tags[b] == nil { tags[b] = Tagged(id: b, tags: t.tags, at: t.at); tags[a] = nil }
        }
        guard n > 0 else { return 0 }
        setPhotos(new.0, m)
        try savePhotos(new.0); try saveDecisions(); try saveTags()
        return n
    }

    /// Marks photos of a Lightroom catalog or Photos library as being taken out of it (nil: they stay after all).
    func setLeaving(_ sid: String, _ keys: [String], _ when: String?) throws {
        lock.lock(); defer { lock.unlock() }
        guard var m = photos[sid] else { return }
        for k in keys { m[k]?.leaving = when }
        setPhotos(sid, m); try savePhotos(sid); try pruneGroups()
    }
}

// MARK: - What is in a catalog, by folder

/// The fewest folders that hold the chosen files: a folder whose files are all chosen is one row, not its subfolders.
enum Whole {
    struct Row { var dir: String; var own: Bool; var chosen: Int; var total: Int }     // own: only the files directly in it

    /// `files`: folder → (files directly in it, those chosen).
    static func rows(_ files: [String: (total: Int, chosen: Int)], parent: (String) -> String?) -> [Row] {
        var all: [String: (Int, Int)] = [:]
        for (dir, n) in files { var d: String? = dir; while let x = d { all[x, default: (0, 0)].0 += n.total; all[x]!.1 += n.chosen; d = parent(x) } }
        var out: [String: Row] = [:]
        for (dir, n) in files where n.chosen > 0 {
            guard all[dir]!.0 == all[dir]!.1 else { out[dir + "/."] = Row(dir: dir, own: true, chosen: n.chosen, total: n.total); continue }
            // the folder highest up that is whole; of those with the same files, the innermost
            var best = dir, d = dir
            while let up = parent(d), let a = all[up], a.0 == a.1 { if a.0 > all[best]!.0 { best = up }; d = up }
            out[best] = Row(dir: best, own: false, chosen: all[best]!.1, total: all[best]!.0)
        }
        return out.values.sorted { $0.dir.localizedStandardCompare($1.dir) == .orderedAscending }
    }
    static func relative(_ d: String) -> String? { d.isEmpty ? nil : Marks.parent(d) }
    /// Of an absolute folder; none above a drive, or a folder at the top of a Mac's disk.
    static func absolute(_ d: String) -> String? {
        let up = (d as NSString).deletingLastPathComponent
        return up == "/" || up == "/Volumes" || up.isEmpty ? nil : up
    }
}

final class Content {
    enum Status: String { case ok, missing      // not where the catalog says
        case unknown                            // its drive or Mac is not here, and no list says what is on it
        case unlisted                           // there, but in no list: PhotoCatalog knows nothing of the file
        case out }                              // left out of PhotoCatalog, or a type it does not list
    struct Item { var id: String; var entry: String?; var dir: String; var name: String; var status: Status; var others: [String]; var leaving: Bool }
    var items: [Item] = []
    var own: [String: Int] = [:], total: [String: Int] = [:], kids: [String: [String]] = [:]
    var videos = 0, bytes: Int64 = 0, prepared = 0
    func count(_ s: Status) -> Int { items.reduce(0) { $0 + ($1.status == s ? 1 : 0) } }
    var multi: Int { items.reduce(0) { $0 + ($1.others.isEmpty || $1.leaving ? 0 : 1) } }

    fileprivate func finish(library: Bool) {
        let by = Dictionary(grouping: items) { $0.dir }
        own = by.mapValues(\.count)
        items = by.keys.sorted().flatMap { by[$0]!.sorted { $0.name < $1.name } }
        var seen = Set<String>()
        for (dir, n) in own {
            var d = dir
            while !d.isEmpty {
                total[d, default: 0] += n
                let up = (library ? Whole.relative(d) : Whole.absolute(d)) ?? ""
                if seen.insert(d).inserted { kids[up, default: []].append(d) }
                d = up
            }
            total["", default: 0] += n
        }
        for k in kids.keys { kids[k]!.sort { $0.localizedStandardCompare($1) == .orderedAscending } }
    }

    /// The subfolders of `dir`; a folder holding only one folder is shown together with it.
    func children(_ dir: String) -> [(dir: String, name: String)] {
        (kids[dir] ?? []).map { c in
            var x = c
            while own[x] == nil, let k = kids[x], k.count == 1 { x = k[0] }
            let name = dir.isEmpty ? (x.hasPrefix("/Volumes/") ? String(x.dropFirst(9)) : x) : String(x.dropFirst(dir.count + 1))
            return (x, name)
        }
    }
}

extension Catalog {
    static func last(_ key: String) -> String { key.utf8.lastIndex(of: 47).map { String(key[key.utf8.index(after: $0)...]) } ?? key }

    /// Everything in a catalog. Kept until photos or catalogs change, or a drive is connected.
    func content(_ id: String) -> Content? {
        lock.lock(); defer { lock.unlock() }
        let now = "\(version) " + ((try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []).sorted().joined(separator: "/")
        if contentStamp != now { contentCache = [:]; contentStamp = now }
        if let c = contentCache[id] { return c }
        let c = Content()
        func count(_ s: Source, _ p: Photo) {
            if p.video == true { c.videos += 1 }
            c.bytes += p.size ?? 0
            if Importer.prepared(s, p) { c.prepared += 1 }
        }
        if let l = catalogs[id], l.deleted != true {
            for sid in Set(l.folders.map(\.source)) {
                guard let s = sources[sid] else { continue }
                for (k, p) in photos[sid] ?? [:] {
                    let cs = catalogs(sid, k, opened: id)
                    guard cs.contains(id) else { continue }
                    c.items.append(.init(id: Self.id(sid, k), entry: nil, dir: Marks.parent(s.path + "/" + k), name: Self.last(k),
                                         status: .ok, others: cs.filter { $0 != id }, leaving: false))
                    count(s, p)
                }
            }
            c.finish(library: false)
        } else if let s = sources[id], s.kind != .folder {
            if s.kind == .lightroom {
                let finder = FileFinder(self, s)
                for (k, p) in photos[id] ?? [:] where p.marked == nil {
                    let e = Self.id(id, k), f = lightroom.entry[e]?.first
                    // the library whose originals it lists is not another catalog: it is where they are
                    let home = f.map { Self.split($0).0 }.flatMap { sources[$0]?.kind == .library ? $0 : nil }
                    let cs = catalogs(of: f ?? e, opened: id).filter { $0 != home }
                    c.items.append(.init(id: f ?? e, entry: e, dir: Marks.parent(k), name: home.flatMap { photos[$0]?[Self.split(f!).1]?.orig } ?? Self.last(k),
                                         status: f != nil ? .ok : finder.status(k), others: cs.filter { $0 != id }, leaving: p.leaving != nil))
                    if let f { let (fs, fk) = Self.split(f); if let src = sources[fs], let q = photos[fs]?[fk] { count(src, q) } }
                    else if p.video == true { c.videos += 1 }
                }
            } else {
                for (k, p) in photos[id] ?? [:] {
                    let t = p.taken ?? p.added ?? "", dir = t.count >= 7 ? "\(t.prefix(4))/\(t.dropFirst(5).prefix(2))" : "No date"
                    c.items.append(.init(id: Self.id(id, k), entry: nil, dir: dir, name: p.orig ?? p.name ?? k, status: .ok, others: [], leaving: p.leaving != nil))
                    count(s, p)
                }
            }
            c.finish(library: s.kind != .lightroom)
        } else { return nil }
        contentCache[id] = c
        return c
    }

    /// How many photos of each catalog are in another one too (the same file, or a copy).
    func multiCounts() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: Int] = [:]
        for id in catalogIds { out[id] = content(id)?.multi ?? 0 }
        for (id, all) in pictureCatalogs() where all.count > 1 && decisions[id]?.action != "discard" {
            let mine = catalogs(of: id)
            if mine.count == 1 { out[mine[0], default: 0] += 1 }       // in several as one file: counted already
        }
        return out
    }

    /// The catalogs of every kind, without the hidden ones.
    var catalogIds: [String] { locals.filter { $0.hidden != true }.map(\.id) + sources.values.filter { $0.kind != .folder && $0.hidden != true }.map(\.id) }
}

/// Where the files of a Lightroom catalog are when no folder photo is one: gone, or nobody knows.
final class FileFinder {
    private let lists: [(prefix: String, source: Source, out: Exclusions)], me: Bool, machine: String?
    private var dirs: [String: Dir] = [:]
    init(_ cat: Catalog, _ l: Source) {
        machine = l.machine; me = l.machine == Machine.name
        lists = cat.sources.values.compactMap { s in
            guard s.kind == .folder, s.bm != nil ? cat.shared[s.id]?.read == true : s.imported != nil, let k = Place.fileKey(s, Photo(key: "x")) else { return nil }
            return (String(k.dropLast()), s, Exclusions(s))
        }
    }

    private func exists(_ d: String) -> Bool { FileManager.default.fileExists(atPath: d) }

    /// What can be said of a folder's files, found once per folder.
    private struct Dir { var there: Bool; var reachable: Bool; var covered: Bool; var out: Bool }
    private func look(_ dir: String) -> Dir {
        if let d = dirs[dir] { return d }
        let reachable = Place.volume(dir + "/x").map { exists("/Volumes/" + $0) } ?? me, c = covering(dir + "/x")
        let d = Dir(there: reachable && exists(dir), reachable: reachable, covered: c != nil, out: c.map { $0.out.hasFiles(in: Marks.parent($0.key)) } ?? false)
        dirs[dir] = d
        return d
    }

    func status(_ path: String) -> Content.Status {
        let d = look(Marks.parent(path)), e = (path as NSString).pathExtension.lowercased()
        let known = Media.imageExtensions.contains(e) || Media.videoExtensions.contains(e)
        if d.there, exists(path) { return known && !d.out ? .unlisted : .out }
        if d.reachable { return .missing }
        // the list of a drive or Mac not here: it says nothing of what is left out, or of other types of file
        return d.covered ? (d.out || !known ? .out : .missing) : .unknown
    }

    private func covering(_ path: String) -> (out: Exclusions, key: String)? {
        let f = ((path as NSString).standardizingPath).precomposedStringWithCanonicalMapping
        let k = (Place.volume(path) != nil ? "" : "\(machine ?? "?"):") + f.lowercased()
        return lists.first { k.hasPrefix($0.prefix) }.map { l in (l.out, String(f.dropFirst(l.source.path.precomposedStringWithCanonicalMapping.count + 1))) }
    }
}
