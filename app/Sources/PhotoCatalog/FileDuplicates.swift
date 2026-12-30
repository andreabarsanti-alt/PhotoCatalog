import Foundation

// Duplicates (File): the photos and videos that Backup Manager's lists have more than once on one physical drive. Read
// from its data each time and never stored, so it can't differ from it. The rule is Backup Manager's (`SuperTree.copyKey`, its
// Duplicates tab): same name, in a folder of the same name, same size and date; a drive's volumes together, a Mac's folders too.
// The extra copies are moved away (never deleted) after their content was compared, and Backup Manager is told. Those that Lightroom
// uses can be moved too: its catalogs are first changed to point to the copy that stays.

enum FileDuplicates {
    struct Root: Hashable { var item: String; var path: String }                // a volume or Mac folder, and a folder on it ("" its top)
    /// One file: `tail` is its path in each of the group's folders.
    struct File { var tail: String; var size: Int64; var mtime: Int64 }
    struct Group { var id: String; var roots: [Root]; var files: [File]
        var bytes: Int64 { files.reduce(0) { $0 + $1.size } * Int64(roots.count - 1) } }
    struct Drive { var id: String; var label: String; var items: [String]; var scanned: String?; var groups: [Group]
        var files: Int { groups.reduce(0) { $0 + $1.files.count } }
        var extra: Int { groups.reduce(0) { $0 + $1.files.count * ($1.roots.count - 1) } }
        var bytes: Int64 { groups.reduce(0) { $0 + $1.bytes } } }

    /// What Lightroom catalogs list (their ids): by file, and the files by their path without extension, for those that go with them (`API.lists`).
    struct LightroomUse { var files: [String: [String]] = [:]; var beside: [String: [String]] = [:] }

    /// What can be done with one file of a group in one of its folders.
    enum Standing {
        case free, fixed
        case repoint([Root], [String])      // Lightroom uses it: the folders whose copy its catalogs can point to, and those catalogs
        case merge([Root], [String])        // the same, but a catalog lists every other copy too: this one becomes a virtual copy there
        case with([String], [String])       // goes with these photos of the same folder, which can be repointed (their `tail`s); their catalogs
        case stays(String, [String])        // Lightroom uses it, or a photo it goes with, and that can't be changed: why, and the catalogs
    }

    /// Where the files moved away go, in the folder chosen: never counted as duplicates again.
    static let folder = "PhotoCatalog Duplicates"

    static func join(_ a: String, _ b: String) -> String { a.isEmpty ? b : b.isEmpty ? a : a + "/" + b }

    /// Not to be moved on its own: hidden, a Lightroom catalog, or inside an app's library or package.
    static func fixed(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.contains { $0.hasPrefix(".") || BackupManager.isPackage($0) } || (parts.last?.lowercased().contains(".lrcat") ?? false)
    }

    /// A photo or video, by its name.
    static func isMedia(_ path: String) -> Bool {
        let e = (path as NSString).pathExtension.lowercased()
        return Media.imageExtensions.contains(e) || Media.videoExtensions.contains(e)
    }
    static func isSidecar(_ path: String) -> Bool { (path as NSString).pathExtension.lowercased() == "xmp" }

    /// The photos and videos of a group, with the .xmp of those: other files are Backup Manager's business.
    static func media(_ files: [File]) -> [File] {
        var with = Set<String>()        // photo.xmp, and photo.cr2.xmp
        for f in files where isMedia(f.tail) { with.insert(f.tail.lowercased()); with.insert((f.tail as NSString).deletingPathExtension.lowercased()) }
        return files.filter { isMedia($0.tail) || (isSidecar($0.tail) && with.contains(($0.tail as NSString).deletingPathExtension.lowercased())) }
    }

    /// The duplicates among the lists of one drive, photos and videos only; not those whose copies can all not be moved (`fixed`). `gone`: paths moved away that Backup Manager was not told of yet.
    static func groups(_ bm: BackupManager, _ items: [BackupManager.Item], gone: Set<String>) throws -> [Group] {
        struct Stamp: Hashable { var size: Int64; var mtime: Int64 }
        // only files sharing size and date with another can be duplicates: only their paths are read
        var count: [Stamp: Int] = [:]
        for i in items { try bm.lines(i.id) { _, size, mtime in count[Stamp(size: size, mtime: mtime), default: 0] += 1 } }
        var found: [String: (size: Int64, mtime: Int64, places: [Root])] = [:], seen = Set<String>()
        for i in items {
            try bm.lines(i.id) { raw, size, mtime in
                guard count[Stamp(size: size, mtime: mtime)]! > 1 else { return }
                let path = BackupManager.unescape(String(decoding: raw, as: UTF8.self)), full = i.path + "/" + path
                guard isMedia(path) || isSidecar(path) else { return }
                if path.contains(folder), path.split(separator: "/").contains(Substring(folder)) { return }
                if !gone.isEmpty, gone.contains(full.precomposedStringWithCanonicalMapping.lowercased()) { return }
                if i.machine != nil, !seen.insert(full).inserted { return }       // a listed Mac folder inside another: one file
                // a Mac folder's own name is the parent of the files at its top
                let parts = (i.machine != nil ? i.name + "/" + path : path).split(separator: "/", omittingEmptySubsequences: false)
                let key = "\(parts.count > 1 ? parts[parts.count - 2] : "")\t\(parts.last!)\t\(size)\t\(mtime)"
                found[key, default: (size, mtime, [])].places.append(Root(item: i.id, path: path))
            }
        }
        // by the folders holding them, without the end their paths have in common
        var out: [[Root]: [File]] = [:]
        for f in found.values where f.places.count > 1 && !f.places.allSatisfy({ fixed($0.path) }) {
            let paths = f.places.map { $0.path.split(separator: "/", omittingEmptySubsequences: false) }
            var n = 0
            while paths.allSatisfy({ $0.count > n && $0[$0.count - 1 - n] == paths[0][paths[0].count - 1 - n] }) { n += 1 }
            n = max(n, 1)
            let roots = zip(f.places, paths).map { Root(item: $0.item, path: $1.dropLast(n).joined(separator: "/")) }
                .sorted { ($0.path, $0.item) < ($1.path, $1.item) }
            out[roots, default: []].append(File(tail: paths[0].suffix(n).joined(separator: "/"), size: f.size, mtime: f.mtime))
        }
        return out.compactMap { roots, all in
            let files = media(all)
            return files.isEmpty ? nil : Group(id: roots.map { $0.item + ":" + $0.path }.joined(separator: "\n"), roots: roots, files: files.sorted { ($1.size, $0.tail) < ($0.size, $1.tail) })
        }.sorted { ($1.bytes, $0.id) < ($0.bytes, $1.id) }
    }
}

extension BackupManager {
    private struct Vol: Decodable { var diskId: String?; var obsolete: Obsolete? }
    /// Whatever it says, it is there.
    private struct Obsolete: Decodable { init(from d: Decoder) throws {} }

    /// Every line of a list: the path as written (`unescape`), size and date.
    func lines(_ id: String, _ each: (UnsafeRawBufferPointer.SubSequence, Int64, Int64) -> Void) throws {
        for u in lists(id) {
            let data = try Data(contentsOf: u, options: .mappedIfSafe)
            data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                var i = 0, first = true
                while i < b.count {
                    var end = i, tab = -1
                    while end < b.count, b[end] != 10 { if tab < 0, b[end] == 9 { tab = end }; end += 1 }
                    defer { i = end + 1; first = false }
                    guard !first, tab > i else { continue }
                    var n: [Int64] = [0, 0], k = 0, negative = false
                    for x in b[(tab + 1)..<end] {
                        if x == 9 { if negative { n[k] = -n[k]; negative = false }; k += 1; if k > 1 { break } }
                        else if x == 45 { negative = true } else if x >= 48, x <= 57 { n[k] = n[k] * 10 + Int64(x - 48) }
                    }
                    if negative, k < 2 { n[k] = -n[k] }
                    each(b[i..<tab], n[0], n[1])
                }
            }
        }
    }

    /// The physical drives (a Mac is one), with their volumes or folders that have a list. Volumes marked obsolete are left out.
    func drives() throws -> [(id: String, label: String, items: [Item])] {
        func read<T: Decodable>(_ f: String, _ t: T.Type) throws -> T { try JSON.decoder.decode(t, from: Data(contentsOf: root.appendingPathComponent(f))) }
        let vols = try read("volumes.json", [String: Vol].self)
        let disks = (try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("disks.json")))) as? [String: [String: Any]] ?? [:]
        var by: [String: [Item]] = [:]
        for i in try items() {
            if let m = i.machine { by["MAC-" + m, default: []].append(i) }
            else if let v = vols[i.id], v.obsolete == nil { by[v.diskId ?? i.id, default: []].append(i) }
        }
        return by.map { id, its in (id, (disks[id]?["label"] ?? disks[id]?["name"]) as? String ?? its[0].machine ?? its[0].name, its.sorted { $0.id < $1.id }) }
    }

    /// Why a volume or Mac folder can't be reached now; nil: it can.
    static func away(_ i: Item) -> String? {
        if let m = i.machine {
            if m != Machine.name { return "on \(m)" }
            return FileManager.default.isReadableFile(atPath: i.path) ? nil : "in another account (\(i.user ?? "?"))"
        }
        guard FileManager.default.fileExists(atPath: i.path) else { return "drive not connected" }
        // another drive of the same name
        if let u = (try? URL(fileURLWithPath: i.path).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString, u.uppercased() != i.id.uppercased() { return "drive not connected" }
        return nil
    }
}

// MARK: - Requests

extension API {
    /// Every drive with its duplicates, from Backup Manager's lists as they are now (made again only when a list changed).
    private func fileDuplicates() throws -> (bm: BackupManager, items: [String: BackupManager.Item], drives: [FileDuplicates.Drive]) {
        guard let bm else { throw AppError("Backup Manager's data is not on this Mac.") }
        fileDupLock.lock(); defer { fileDupLock.unlock() }
        cat.lock.lock(); let gone = Set(cat.waiting.paths.filter(\.value).keys.map { $0.precomposedStringWithCanonicalMapping.lowercased() }); cat.lock.unlock()
        let all = try bm.drives()
        let items = Dictionary(all.flatMap(\.items).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out = [FileDuplicates.Drive?](repeating: nil, count: all.count), failed: Error?
        let l = NSLock()
        DispatchQueue.concurrentPerform(iterations: all.count) { n in
            let d = all[n]
            let stamp = d.items.map { "\($0.id) \($0.path) \(bm.stamp($0.id)?.timeIntervalSince1970 ?? 0)" }.joined(separator: "|") + "\(gone.hashValue)"
            l.lock(); let had = fileDupCache[d.id]; l.unlock()
            do {
                let g = try had?.stamp == stamp ? had!.groups : FileDuplicates.groups(bm, d.items, gone: gone)
                l.lock(); fileDupCache[d.id] = (stamp, g)
                out[n] = .init(id: d.id, label: d.label, items: d.items.map(\.id), scanned: d.items.compactMap(\.scanned).min(), groups: g); l.unlock()
            } catch { l.lock(); failed = error; l.unlock() }
        }
        if let failed { throw failed }
        return (bm, items, out.compactMap { $0 }.sorted { ($1.bytes, $0.label) < ($0.bytes, $1.label) })
    }

    private static let beside = "/*"
    /// The Lightroom catalog that lists a file, or the photo it goes with: Lightroom does not list a photo's .xmp, nor the JPG of a RAW + JPG pair.
    func lists(_ listed: [String: String], _ key: String) -> String? {
        let stem = (key as NSString).deletingPathExtension      // photo.xmp, and photo.cr2.xmp
        return listed[key] ?? listed[stem + Self.beside] ?? listed[(stem as NSString).deletingPathExtension + Self.beside]
    }

    /// The files that Lightroom catalogs list (hidden and zipped ones too) → the catalog's name. Moved, they would be missing there.
    func inLightroom() -> [String: String] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        if let c = fileDupListed, c.version == cat.version { return c.files }
        var m: [String: String] = [:]
        for s in cat.sources.values where s.kind == .lightroom {
            for p in (cat.photos[s.id] ?? [:]).values where p.marked == nil && p.leaving == nil {
                if let k = Place.fileKey(s, p) { m[k] = s.name; m[(k as NSString).deletingPathExtension + Self.beside] = s.name }
            }
        }
        fileDupListed = (cat.version, m)
        return m
    }

    /// The same, with every catalog that lists a file.
    private func lightroomUse() -> FileDuplicates.LightroomUse {
        cat.lock.lock(); defer { cat.lock.unlock() }
        if let c = fileDupUse, c.version == cat.version { return c.use }
        var u = FileDuplicates.LightroomUse()
        for s in cat.sources.values where s.kind == .lightroom {
            for p in (cat.photos[s.id] ?? [:]).values where p.marked == nil && p.leaving == nil {
                guard let k = Place.fileKey(s, p) else { continue }
                if u.files[k] == nil { u.beside[(k as NSString).deletingPathExtension, default: []].append(k) }
                u.files[k, default: []].append(s.id)
            }
        }
        fileDupUse = (cat.version, u)
        return u
    }

    /// What can be done with each file of a group in one of its folders, in the order of its files. `away`: the volumes and folders not reachable now.
    private func standings(_ g: FileDuplicates.Group, _ n: Int, _ items: [String: BackupManager.Item], _ use: FileDuplicates.LightroomUse, away: (String) -> Bool) -> [FileDuplicates.Standing] {
        let r = g.roots[n], i = items[r.item]!
        // why a catalog can't be changed from here
        var known: [String: String?] = [:]
        func locked(_ id: String) -> String? {
            if let k = known[id] { return k }
            let s = cat.sources[id], w = s == nil ? "its catalog is not in PhotoCatalog any more" : s!.isZip ? "a zipped catalog is never changed" : s!.hidden == true ? "a hidden catalog is not changed: show it first" : !Place.sourceHere(s!) ? "its catalog can't be reached now" : nil
            known[id] = .some(w)
            return w
        }
        var out: [FileDuplicates.Standing] = [], can: [String: String] = [:]        // key → tail, of those that can be repointed
        for f in g.files {
            let p = FileDuplicates.join(r.path, f.tail), key = fileKey(i, p)
            guard !FileDuplicates.fixed(p) else { out.append(.fixed); continue }
            guard let ids = use.files[key] else { out.append(.free); continue }
            if let w = ids.lazy.compactMap(locked).first { out.append(.stays(w, ids)); continue }
            let there = g.roots.indices.filter { $0 != n }.map { g.roots[$0] }.filter { !FileDuplicates.fixed(FileDuplicates.join($0.path, f.tail)) }
            // better one these catalogs don't list; else this photo becomes a virtual copy of that one there
            func twice(_ o: FileDuplicates.Root) -> Bool { !Set(use.files[fileKey(items[o.item]!, FileDuplicates.join(o.path, f.tail))] ?? []).isDisjoint(with: ids) }
            let near = there.filter { !away($0.item) }, targets = near.filter { !twice($0) } + near.filter(twice)
            if near.isEmpty { out.append(.stays(there.isEmpty ? "the other copies are hidden or inside a library" : "the other copy can't be reached now", ids)); continue }
            can[key] = f.tail
            if targets.allSatisfy(twice) { out.append(.merge(targets, ids)) } else { out.append(.repoint(targets, ids)) }
        }
        for (x, f) in g.files.enumerated() {
            guard case .free = out[x] else { continue }
            let stem = (fileKey(i, FileDuplicates.join(r.path, f.tail)) as NSString).deletingPathExtension
            let photos = (use.beside[stem] ?? []) + (use.beside[(stem as NSString).deletingPathExtension] ?? [])
            guard !photos.isEmpty else { continue }
            let ids = Array(Set(photos.flatMap { use.files[$0] ?? [] })), tails = photos.compactMap { can[$0] }
            out[x] = tails.count == photos.count ? .with(tails, ids) : .stays("the photo it goes with stays there", ids)
        }
        return out
    }

    private func fileKey(_ i: BackupManager.Item, _ path: String) -> String {
        let p = ((i.path + "/" + path) as NSString).standardizingPath.precomposedStringWithCanonicalMapping.lowercased()
        return i.machine.map { "\($0):\(p)" } ?? p
    }

    func fileDuplicatesRequest(_ what: String, _ body: [String: Any]) throws -> String {
        let (bm, items, drives) = try fileDuplicates()
        func shown(_ r: FileDuplicates.Root) -> String { let i = items[r.item]!; return FileDuplicates.join(i.machine != nil ? i.path : i.name, r.path) }
        if what.isEmpty {
            struct Row: Encodable { var id: String; var label: String; var scanned: String?; var files: Int; var extra: Int; var bytes: Int64; var here: Bool }
            return try JSON.string(drives.map { d in Row(id: d.id, label: d.label, scanned: d.scanned, files: d.files, extra: d.extra, bytes: d.bytes, here: d.items.contains { BackupManager.away(items[$0]!) == nil }) })
        }
        guard let d = drives.first(where: { $0.id == body["drive"] as? String }) else { throw AppError("This drive is not in Backup Manager's lists any more.") }
        switch what {
        case "drive":
            struct Folder: Encodable { var shown: String; var movable = 0; var bytes: Int64 = 0; var away: String?; var fixed = 0; var catalogs: [String: Int] = [:]
                // used by Lightroom: how many by catalog; those that can move once the catalogs `changes` point to another copy, the local catalogs they leave; why the others stay
                var lightroom: [String: Int] = [:]; var repoint = 0; var merge = 0; var changes: [String] = []; var leaves: [String: Int] = [:]; var stays: [String: Int] = [:] }
            struct FileView: Encodable { var name: String; var size: Int64; var mtime: Int64 }
            struct GroupView: Encodable { var id: String; var folders: [Folder]; var files: Int; var bytes: Int64; var list: [FileView] }
            struct View: Encodable { var id: String; var label: String; var scanned: String?; var files: Int; var extra: Int; var bytes: Int64; var total: Int; var groups: [GroupView] }
            let limit = min(max(1, body["limit"] as? Int ?? 50), 2000), use = lightroomUse()
            let away = Dictionary(d.items.map { ($0, BackupManager.away(items[$0]!)) }, uniquingKeysWith: { a, _ in a })
            cat.lock.lock(); defer { cat.lock.unlock() }
            let groups = d.groups.prefix(limit).map { g in
                GroupView(id: g.id, folders: g.roots.indices.map { n in
                    var f = Folder(shown: shown(g.roots[n]), away: away[g.roots[n].item] ?? nil)
                    let r = g.roots[n], sid = Catalog.sharedId(r.item)
                    var changes = Set<String>()
                    func used(_ ids: [String]) { for l in ids { f.lightroom[cat.catalogName(l), default: 0] += 1 } }
                    for (x, s) in zip(g.files, standings(g, n, items, use, away: { (away[$0] ?? nil) != nil })) {
                        switch s {
                        case .fixed: f.fixed += 1
                        case .stays(let why, let ids): used(ids); f.stays[why, default: 0] += 1
                        case .repoint(_, let ids), .merge(_, let ids), .with(_, let ids):
                            if case .merge = s { f.merge += 1 }
                            used(ids); f.repoint += 1; changes.formUnion(ids)
                            for c in cat.catalogs(sid, FileDuplicates.join(r.path, x.tail)) where cat.sources[c]?.kind != .lightroom { f.leaves[cat.catalogName(c), default: 0] += 1 }
                        case .free:
                            f.movable += 1; f.bytes += x.size
                            for c in cat.catalogs(sid, FileDuplicates.join(r.path, x.tail)) { f.catalogs[cat.catalogName(c), default: 0] += 1 }
                        }
                    }
                    f.changes = changes.map { cat.catalogName($0) }.sorted()
                    return f
                }, files: g.files.count, bytes: g.bytes, list: g.files.prefix(100).map { FileView(name: $0.tail, size: $0.size, mtime: $0.mtime) })
            }
            return try JSON.string(View(id: d.id, label: d.label, scanned: d.scanned, files: d.files, extra: d.extra, bytes: d.bytes, total: d.groups.count, groups: groups))
        case "reveal", "move":
            guard let g = d.groups.first(where: { $0.id == body["group"] as? String }), let n = body["from"] as? Int, g.roots.indices.contains(n) else {
                throw AppError("Backup Manager's lists changed: these files are not duplicates there any more.")
            }
            let r = g.roots[n], i = items[r.item]!
            if let a = BackupManager.away(i) { throw AppError("\(i.name) can't be reached now: \(a).") }
            if what == "reveal" {
                let p = FileDuplicates.join(FileDuplicates.join(i.path, r.path), body["file"] as? String ?? "")
                guard !p.split(separator: "/").contains(".."), FileManager.default.fileExists(atPath: p) else { throw AppError("It is not there any more: scan the drive in Backup Manager.") }
                reveal(URL(fileURLWithPath: p))
                return #"{"ok":true}"#
            }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            // with those Lightroom uses: its catalogs are changed, so it must be closed
            let withLightroom = body["lightroom"] as? Bool ?? false, backup = body["backup"] as? Bool ?? true
            if withLightroom {
                var ids = Set<String>()
                for s in standings(g, n, items, lightroomUse(), away: { BackupManager.away(items[$0]!) != nil }) {
                    switch s { case .repoint(_, let c), .merge(_, let c): ids.formUnion(c); default: break }
                }
                for l in ids { if let s = cat.sources[l] { try Lightroom.checkClosed(s.path) } }
            }
            guard let dest = choose("Choose where to move the \(g.files.count) duplicates in \(shown(r)). They go in a folder “\(FileDuplicates.folder)” there", "Move Here", true, [], true) else { return #"{"cancelled":true}"# }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            let to = dest.lastPathComponent == FileDuplicates.folder ? dest : dest.appendingPathComponent(FileDuplicates.folder)
            try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            try leaveOutDestination(to)
            return try start("Moving duplicates from \(shown(r))", commit: { "Duplicates (File), \(d.label): \($0)" }) { [self] job in
                try moveDuplicates(g, from: n, items: items, to: to, lightroom: withLightroom, backup: backup, job: job)
            }
        default: throw AppError("Unknown request file-duplicates/\(what)")
        }
    }

    /// Moves a group's files out of one of its folders. Each is first compared, byte by byte, with a copy that stays: one that is
    /// there as listed, is another file (not a hard link) and is not discarded. Any doubt: it stays where it is.
    /// With `lightroom`, those that Lightroom uses too: all are compared, then the catalogs are changed to point to the copies that
    /// stay, and only then the files are moved. Stopped at any point, the catalogs point to files that are there.
    private func moveDuplicates(_ g: FileDuplicates.Group, from: Int, items: [String: BackupManager.Item], to: URL, lightroom withLightroom: Bool, backup: Bool, job: Job) throws -> String {
        typealias File = FileDuplicates.File
        typealias Root = FileDuplicates.Root
        let fm = FileManager.default, r = g.roots[from], i = items[r.item]!
        let others = g.roots.indices.filter { $0 != from && BackupManager.away(items[g.roots[$0].item]!) == nil }.map { g.roots[$0] }
        let standing = standings(g, from, items, lightroomUse(), away: { BackupManager.away(items[$0]!) != nil })
        func rel(_ f: File) -> String { FileDuplicates.join(r.path, f.tail) }
        func full(_ r: Root, _ f: File) -> String { items[r.item]!.path + "/" + FileDuplicates.join(r.path, f.tail) }
        func asListed(_ path: String, _ f: File) -> Bool {
            var s = stat()
            return lstat(path, &s) == 0 && s.st_mode & S_IFMT == S_IFREG && Int64(s.st_size) == f.size && Int64(s.st_mtimespec.tv_sec) == f.mtime
        }
        func id(_ r: Root, _ f: File) -> String { Catalog.id(Catalog.sharedId(r.item), FileDuplicates.join(r.path, f.tail)) }
        func discarded(_ id: String) -> Bool {
            cat.lock.lock(); defer { cat.lock.unlock() }
            return ([id] + (cat.twins[id] ?? [])).contains { cat.decisions[$0].map { $0.action == "discard" && $0.done == nil } ?? false }
        }
        var moved = 0, bytes: Int64 = 0, fixed = 0, lightroom = 0, changed = 0, different = 0, failed = 0, repointed = 0, merged = 0, step = 0, forget = Set<String>()
        func save() throws { job.flushTouched(); try cat.forget(forget); forget = [] }

        /// The copy that stays, compared with this one; nil: this one stays (said why).
        func compare(_ f: File, _ among: [Root]) -> Root? {
            job.step(step, g.files.count, "Comparing \(f.tail)"); step += 1
            let path = full(r, f), stay = among.filter { asListed(full($0, f), f) && !discarded(id($0, f)) }
            guard asListed(path, f), !stay.isEmpty else {
                // Backup Manager looks again at those that are not as it lists them
                for p in [path] + others.map({ full($0, f) }) where !asListed(p, f) { job.touch(p) }
                changed += 1; job.say("Left in place: \(rel(f)) (it, or its other copy, is not there as listed, or the other is discarded)"); return nil
            }
            var unread = false
            for o in stay {
                switch Videos.identical(path, full(o, f), job) {
                case true?: return o
                case false?: break
                case nil: unread = true
                }
            }
            if job.isCancelled { return nil }
            if unread { failed += 1; job.say("Left in place: \(rel(f)) (it can't be compared, or is the same file as the other)") }
            else { different += 1; job.say("Left in place: \(rel(f)) (its content is different)") }
            return nil
        }
        /// Moves it away; `same` is the copy that stays.
        func move(_ f: File, _ same: Root) throws -> Bool {
            let path = full(r, f)
            var done = false
            do {
                let dir = to.appendingPathComponent(FileDuplicates.join(i.name.replacingOccurrences(of: "/", with: ":"), (rel(f) as NSString).deletingLastPathComponent))
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let there = Actions.freeName(dir, (f.tail as NSString).lastPathComponent)
                try fm.moveItem(at: URL(fileURLWithPath: path), to: there)
                done = true
                job.touch(path, gone: true); job.touch(there.path)
                moved += 1; bytes += f.size
                if g.files.count <= 200 { job.say("Moved \(rel(f))") }
                // what PhotoCatalog knows of it goes; its tags stay with the copy that stays
                let old = id(r, f), kept = id(same, f)
                if cat.photo(old) != nil {
                    let t = cat.tags(of: old)
                    if !t.isEmpty, cat.photo(kept) != nil { _ = try cat.setTags([kept], add: t) }
                    forget.formUnion([old] + (cat.twins[old] ?? []))
                }
            } catch { failed += 1; job.say("Could not move \(rel(f)): \(error.localizedDescription)") }
            if forget.count >= 200 { try save() } else if moved % 50 == 0 { job.flushTouched() }
            return done
        }

        // those Lightroom uses: compared first, with what is beside them (an .xmp, the JPG of a RAW + JPG pair), which must be beside the copy that stays too
        var ready: [(f: File, same: Root, catalogs: [String])] = [], gone = Set<String>()
        var folders: [String: [String: [String]]] = [:]          // folder → name without extension → the files
        func beside(_ path: String) -> [String] {
            let dir = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
            func stem(_ n: String) -> String { (n as NSString).deletingPathExtension.precomposedStringWithCanonicalMapping.lowercased() }
            if folders[dir] == nil { folders[dir] = Dictionary(grouping: ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { !$0.hasPrefix(".") }, by: stem) }
            // photo.xmp and photo.jpg, and photo.cr2.xmp
            let whole = name.precomposedStringWithCanonicalMapping.lowercased()
            return ((folders[dir]![stem(name)] ?? []) + (folders[dir]![whole] ?? [])).filter { $0.precomposedStringWithCanonicalMapping.lowercased() != whole }
        }
        if withLightroom {
            let use = lightroomUse()
            for (f, s) in zip(g.files, standing) {
                if job.isCancelled { break }
                let targets: [Root], ids: [String]
                switch s { case .repoint(let t, let c), .merge(let t, let c): (targets, ids) = (t, c); default: continue }
                guard let same = compare(f, targets) else { continue }
                let path = full(r, f), there = (full(same, f) as NSString).deletingLastPathComponent
                let lost = beside(path).first { n in
                    // a photo of its own in the catalog is looked at by itself
                    if use.files[fileKey(i, FileDuplicates.join((rel(f) as NSString).deletingLastPathComponent, n))] != nil { return false }
                    return Videos.identical((path as NSString).deletingLastPathComponent + "/" + n, there + "/" + n, job) != true
                }
                if job.isCancelled { break }
                if let lost { lightroom += 1; job.say("Left in place: \(rel(f)) (\(lost), which goes with it, is not the same beside the other copy)"); continue }
                ready.append((f, same, ids))
            }
            var pointed: [String: Set<String>] = [:], refused = Set<String>()            // tail → the catalogs changed
            let catalogs = Set(ready.flatMap(\.catalogs)).sorted()
            for l in catalogs where !job.isCancelled {
                guard let s = cat.sources[l] else { continue }
                job.step(step, g.files.count, "Changing \(s.name)")
                do {
                    let mine = ready.filter { $0.catalogs.contains(l) && asListed(full($0.same, $0.f), $0.f) }
                    _ = try Lightroom.prepare(s.path, backup: backup, job: job)
                    try Lightroom.checkClosed(s.path)        // the backup can take a while
                    let done = try Lightroom.repoint(s.path, mine.map { x in
                        // one being taken out of the catalog is no photo to be a copy of
                        (full(r, x.f), full(x.same, x.f), use.files[fileKey(items[x.same.item]!, FileDuplicates.join(x.same.path, x.f.tail))]?.contains(l) == true)
                    })
                    let copies = done.values.filter(\.copy).count; merged += copies
                    for x in mine where done[full(r, x.f)] != nil { pointed[x.f.tail, default: []].insert(l) }
                    if !done.isEmpty { try cat.moveLightroomFiles(l, Dictionary(done.values.map { ($0.old, $0.new) }, uniquingKeysWith: { a, _ in a })) }
                    job.say("\(s.name): \(done.count) photo\(done.count == 1 ? "" : "s") now use\(done.count == 1 ? "s" : "") the copy that stays" + (copies > 0 ? ", \(copies) as virtual cop\(copies == 1 ? "y" : "ies") of the photo already there" : ""))
                } catch { refused.insert(l); job.say("\(s.name) was not changed: \(error.localizedDescription)") }
            }
            // moved once every catalog that lists them points elsewhere
            for x in ready {
                if job.isCancelled { break }
                guard pointed[x.f.tail] == Set(x.catalogs) else {
                    lightroom += 1
                    if refused.isDisjoint(with: x.catalogs) { job.say("Left in place: \(rel(x.f)) (Lightroom has it in a stack with photos that stay, is taking the other copy out, or changed since PhotoCatalog read it)") }
                    continue
                }
                repointed += 1
                guard asListed(full(r, x.f), x.f), asListed(full(x.same, x.f), x.f) else { changed += 1; job.say("Left in place: \(rel(x.f)) (it, or its other copy, changed meanwhile)"); continue }
                if try move(x.f, x.same) { gone.insert(x.f.tail) }
            }
            try save()
            for l in catalogs where pointed.values.contains(where: { $0.contains(l) }) {
                guard let s = cat.sources[l] else { continue }
                do { job.say("\(s.name): " + (try Lightroom.read(s, cat: cat, task: job))); try cat.updateSource(l) { $0.imported = isoNow() } }
                catch { job.say("\(s.name) could not be read again: \(error.localizedDescription)") }
            }
        }
        for (f, s) in zip(g.files, standing) {
            if job.isCancelled { break }
            switch s {
            case .repoint, .merge: if !withLightroom { lightroom += 1 }; continue
            case .fixed: fixed += 1; continue
            case .stays(let why, let ids): lightroom += 1; job.say("Left in place: \(rel(f)) (\(ids.map { cat.catalogName($0) }.joined(separator: ", ")): \(why))"); continue
            case .with(let photos, _): guard gone.isSuperset(of: photos) else { lightroom += 1; continue }
            case .free: break
            }
            if let same = compare(f, others) { _ = try move(f, same) }
        }
        try save()
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return "Moved \(moved) file\(moved == 1 ? "" : "s") (\(size)) to \(to.path)" + (repointed > 0 ? "; Lightroom now uses the other copy of \(repointed)" + (merged > 0 ? " (\(merged) as virtual copies)" : "") : "")
            + [(lightroom, "are used by Lightroom, or go with a photo it uses"), (fixed, "are hidden or part of a library"), (changed, "are not there as listed, or have no other copy that stays"),
            (different, "have a different content"), (failed, "could not be compared or moved")].filter { $0.0 > 0 }.map { "; \($0.0) left in place: they \($0.1)" }.joined()
    }
}
