import Foundation

// Duplicates (File): the photos and videos that Backup Manager's lists have more than once on one physical drive. Read
// from its data each time and never stored, so it can't differ from it. The rule is Backup Manager's (`SuperTree.copyKey`, its
// Duplicates tab): same name, in a folder of the same name, same size and date; a drive's volumes together, a Mac's folders too.
// The extra copies are moved away (never deleted) after their content was compared, and Backup Manager is told. Those that Lightroom
// uses can be moved too: its catalogs are first changed to point to the copy that stays.

enum FileDuplicates {
    struct Root: Hashable { var item: String; var path: String }                // a volume or Mac folder, and a folder on it ("" its top)
    /// One file: `tail` is its path in each of the group's folders.
    struct File { var tail: String; var size: Int64; var mtime: Int64
        var each: [(tail: String, mtime: Int64)]? = nil         // in the other list: its name and date in each folder
        func tail(_ n: Int) -> String { each?[n].tail ?? tail }
        func mtime(_ n: Int) -> Int64 { each?[n].mtime ?? mtime } }
    /// `labels`, in the other list: how the files of each folder are named.
    struct Group { var id: String; var roots: [Root]; var files: [File]; var labels: [String]? = nil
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
        case repoint([String])              // Lightroom uses it, and these catalogs can point to the copy that stays
        case merge([String])                // the same, but a catalog lists that copy too: this one becomes a virtual copy there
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

    /// A name without what tells a copy ("photo copy 2", "photo-1", "photo (2)" → "photo"), and what was taken off. In lower case.
    static func base(_ stem: String) -> (String, String) {
        let s = Array(stem.precomposedStringWithCanonicalMapping.lowercased())
        func digits(_ end: Int) -> Int { var i = end; while i > 0, s[i - 1].isASCII, s[i - 1].isNumber { i -= 1 }; return i }
        func cut(_ i: Int) -> (String, String)? { i > 0 ? (String(s[..<i]), String(s[i...])) : nil }
        func isGap(_ c: Character) -> Bool { c == " " || c == "_" || c == "-" }
        // "copy", "copia", also with a number
        var e = s.count
        let d = digits(e)
        if d < e, d > 0, s[d - 1] == " " { e = d - 1 }
        for end in Set([e, s.count]) { for w in ["copy", "copia"] where end > w.count && String(s[(end - w.count)..<end]) == w {
            var i = end - w.count
            if i > 0, isGap(s[i - 1]) { i -= 1; if let c = cut(i) { return c } }
        } }
        // -1, _02, (3)
        let round = s.last == ")", end = round ? s.count - 1 : s.count, n = digits(end)
        guard end - n >= 1, end - n <= 2, n > 0 else { return (String(s), "") }
        var i = n
        if round { guard s[i - 1] == "(" else { return (String(s), "") }; i -= 1; if i > 0, isGap(s[i - 1]) { i -= 1 } } else { guard isGap(s[i - 1]) else { return (String(s), "") }; i -= 1 }
        return cut(i) ?? (String(s), "")
    }

    /// The likely copies that `groups` leaves out: photos and videos of the same type and size on one drive whose name is the same but for what
    /// tells a copy (`base`), or whose date is the same; in any folder. Only a guess until they are compared, which moving them does first.
    static func others(_ bm: BackupManager, _ items: [BackupManager.Item], gone: Set<String>) throws -> [Group] {
        struct Place { var root: Root; var name: String; var mtime: Int64; var base: String; var suffix: String }
        let least: Int64 = 20_000       // icons and thumbnails
        var count: [Int64: Int] = [:]
        for i in items { try bm.lines(i.id) { _, size, _ in if size >= least { count[size, default: 0] += 1 } } }
        struct Key: Hashable { var size: Int64; var type: String }
        var found: [Key: [Place]] = [:], seen = Set<String>()
        for i in items {
            try bm.lines(i.id) { raw, size, mtime in
                guard size >= least, count[size]! > 1 else { return }
                let path = BackupManager.unescape(String(decoding: raw, as: UTF8.self))
                guard isMedia(path), !fixed(path), !path.split(separator: "/").contains(Substring(folder)) else { return }
                let full = i.path + "/" + path
                if !gone.isEmpty, gone.contains(full.precomposedStringWithCanonicalMapping.lowercased()) { return }
                if i.machine != nil, !seen.insert(full).inserted { return }
                let name = Catalog.last(path), (b, x) = base((name as NSString).deletingPathExtension)
                found[Key(size: size, type: (name as NSString).pathExtension.lowercased()), default: []].append(Place(root: Root(item: i.id, path: Marks.parent(path)), name: name, mtime: mtime, base: b, suffix: x))
            }
        }
        var out: [String: Group] = [:]
        for (key, all) in found where all.count > 1 {
            // joined by name or by date
            var up = Array(all.indices)
            func top(_ i: Int) -> Int { var i = i; while up[i] != i { up[i] = up[up[i]]; i = up[i] }; return i }
            var names: [String: Int] = [:], dates: [Int64: Int] = [:]
            for (i, p) in all.enumerated() {
                for n in Set([p.base, (p.name as NSString).deletingPathExtension.precomposedStringWithCanonicalMapping.lowercased()]) { if let j = names[n] { up[top(i)] = top(j) } else { names[n] = i } }
                if let j = dates[p.mtime] { up[top(i)] = top(j) } else { dates[p.mtime] = i }
            }
            for set in Dictionary(grouping: all.indices, by: top).values where set.count > 1 {
                let ps = set.map { all[$0] }.sorted { ($0.root.path, $0.root.item, $0.suffix, $0.name) < ($1.root.path, $1.root.item, $1.suffix, $1.name) }
                // those `groups` has
                if Set(ps.map { "\($0.name)\t\($0.mtime)\t\(Catalog.last($0.root.path))" }).count == 1, !ps[0].root.path.isEmpty { continue }
                // one box for all the files named and placed alike; those with unrelated names have one each
                let sides = ps.map { "\($0.root.item):\($0.root.path)\t\($0.suffix)" }, alike = Set(ps.map(\.base)).count == 1 && Set(sides).count == ps.count
                let id = "other\n" + (alike ? sides : ps.map { "\($0.root.item):\($0.root.path)/\($0.name)" }).joined(separator: "\n")
                let f = File(tail: ps[0].name, size: key.size, mtime: ps[0].mtime, each: ps.map { ($0.name, $0.mtime) })
                let plain = Set(ps.map(\.suffix)).count == 1
                out[id, default: Group(id: id, roots: ps.map(\.root), files: [], labels: ps.map { p in !alike ? p.name : plain ? "" : p.suffix.isEmpty ? "names without a number or “copy”" : "names ending in “\(p.suffix.trimmingCharacters(in: .whitespaces))”" })].files.append(f)
            }
        }
        return out.values.map { g in var g = g; g.files.sort { ($1.size, $0.tail) < ($0.size, $1.tail) }; return g }.sorted { ($1.bytes, $0.id) < ($0.bytes, $1.id) }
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

    /// What can be done with each file of a group in folder `n`, when the copies in folder `keep` stay. In the order of its files. `away`: the
    /// volumes and folders not reachable now.
    private func standings(_ g: FileDuplicates.Group, _ n: Int, keep: Int, _ items: [String: BackupManager.Item], _ use: FileDuplicates.LightroomUse, away: (String) -> Bool) -> [FileDuplicates.Standing] {
        let r = g.roots[n], i = items[r.item]!, k = g.roots[keep], ki = items[k.item]!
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
            let p = FileDuplicates.join(r.path, f.tail(n)), key = fileKey(i, p), stays = FileDuplicates.join(k.path, f.tail(keep))
            guard !FileDuplicates.fixed(p) else { out.append(.fixed); continue }
            guard let ids = use.files[key] else { out.append(.free); continue }
            if let w = ids.lazy.compactMap(locked).first { out.append(.stays(w, ids)); continue }
            if FileDuplicates.fixed(stays) { out.append(.stays("the other copy is hidden or inside a library", ids)); continue }
            if away(k.item) { out.append(.stays("the other copy can't be reached now", ids)); continue }
            can[key] = f.tail(n)
            // listed there too: this photo becomes a virtual copy of that one
            out.append(Set(use.files[fileKey(ki, stays)] ?? []).isDisjoint(with: ids) ? .repoint(ids) : .merge(ids))
        }
        for (x, f) in g.files.enumerated() {
            guard case .free = out[x] else { continue }
            let stem = (fileKey(i, FileDuplicates.join(r.path, f.tail(n))) as NSString).deletingPathExtension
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

    /// The other list of a drive (`FileDuplicates.others`), made when it is asked for and kept until a list changes.
    private func otherDuplicates(_ d: FileDuplicates.Drive, _ bm: BackupManager, _ items: [String: BackupManager.Item]) throws -> [FileDuplicates.Group] {
        cat.lock.lock(); let gone = Set(cat.waiting.paths.filter(\.value).keys.map { $0.precomposedStringWithCanonicalMapping.lowercased() }); cat.lock.unlock()
        let stamp = d.items.map { "\($0) \(items[$0]!.path) \(bm.stamp($0)?.timeIntervalSince1970 ?? 0)" }.joined(separator: "|") + "\(gone.hashValue)"
        fileDupLock.lock(); defer { fileDupLock.unlock() }
        if let had = fileOtherCache[d.id], had.stamp == stamp { return had.groups }
        let g = try FileDuplicates.others(bm, d.items.map { items[$0]! }, gone: gone)
        fileOtherCache[d.id] = (stamp, g)
        return g
    }

    func fileDuplicatesRequest(_ what: String, _ body: [String: Any]) throws -> String {
        let (bm, items, drives) = try fileDuplicates()
        func shown(_ r: FileDuplicates.Root) -> String { let i = items[r.item]!; return FileDuplicates.join(i.machine != nil ? i.path : i.name, r.path) }
        if what.isEmpty {
            struct Row: Encodable { var id: String; var label: String; var scanned: String?; var files: Int; var extra: Int; var bytes: Int64; var here: Bool }
            return try JSON.string(drives.map { d in Row(id: d.id, label: d.label, scanned: d.scanned, files: d.files, extra: d.extra, bytes: d.bytes, here: d.items.contains { BackupManager.away(items[$0]!) == nil }) })
        }
        guard var d = drives.first(where: { $0.id == body["drive"] as? String }) else { throw AppError("This drive is not in Backup Manager's lists any more.") }
        let other = body["other"] as? Bool == true
        if other { d.groups = try otherDuplicates(d, bm, items) }
        switch what {
        case "drive":
            /// What happens to the copies in the other folders when those in this one stay.
            struct Keep: Encodable { var free = 0; var bytes: Int64 = 0; var fixed = 0; var away = 0; var catalogs: [String: Int] = [:]
                // used by Lightroom: those that can move once the catalogs `changes` point to this copy, `merge` of them as virtual copies; the local catalogs they leave; why the others stay
                var repoint = 0; var merge = 0; var changes: [String] = []; var leaves: [String: Int] = [:]; var stays: [String: Int] = [:] }
            struct Folder: Encodable { var shown: String; var label: String?; var away: String?; var lightroom: [String: Int] = [:]; var keep = Keep() }
            struct FileView: Encodable { var name: String; var size: Int64; var mtime: Int64; var names: [String]? }
            struct GroupView: Encodable { var id: String; var folders: [Folder]; var files: Int; var bytes: Int64; var list: [FileView] }
            struct View: Encodable { var id: String; var label: String; var other: Bool; var scanned: String?; var files: Int; var extra: Int; var bytes: Int64; var total: Int; var groups: [GroupView] }
            let limit = min(max(1, body["limit"] as? Int ?? 50), 2000), use = lightroomUse()
            let away = Dictionary(d.items.map { ($0, BackupManager.away(items[$0]!)) }, uniquingKeysWith: { a, _ in a })
            func isAway(_ i: String) -> Bool { (away[i] ?? nil) != nil }
            cat.lock.lock(); defer { cat.lock.unlock() }
            let groups = d.groups.prefix(limit).map { g in
                GroupView(id: g.id, folders: g.roots.indices.map { n in
                    let r = g.roots[n]
                    var f = Folder(shown: shown(r), label: g.labels.flatMap { $0[n].isEmpty ? nil : $0[n] }, away: away[r.item] ?? nil)
                    for x in g.files { for l in use.files[fileKey(items[r.item]!, FileDuplicates.join(r.path, x.tail(n)))] ?? [] { f.lightroom[cat.catalogName(l), default: 0] += 1 } }
                    var changes = Set<String>()
                    for m in g.roots.indices where m != n {
                        let o = g.roots[m], sid = Catalog.sharedId(o.item)
                        if isAway(o.item) { f.keep.away += g.files.count; continue }
                        for (x, s) in zip(g.files, standings(g, m, keep: n, items, use, away: isAway)) {
                            switch s {
                            case .fixed: f.keep.fixed += 1
                            case .stays(let why, _): f.keep.stays[why, default: 0] += 1
                            case .repoint(let ids), .merge(let ids), .with(_, let ids):
                                if case .merge = s { f.keep.merge += 1 }
                                f.keep.repoint += 1; f.keep.bytes += x.size; changes.formUnion(ids)
                                for c in cat.catalogs(sid, FileDuplicates.join(o.path, x.tail(m))) where cat.sources[c]?.kind != .lightroom { f.keep.leaves[cat.catalogName(c), default: 0] += 1 }
                            case .free:
                                f.keep.free += 1; f.keep.bytes += x.size
                                for c in cat.catalogs(sid, FileDuplicates.join(o.path, x.tail(m))) { f.keep.catalogs[cat.catalogName(c), default: 0] += 1 }
                            }
                        }
                    }
                    f.keep.changes = changes.map { cat.catalogName($0) }.sorted()
                    return f
                }, files: g.files.count, bytes: g.bytes, list: g.files.prefix(100).map { x in FileView(name: x.tail, size: x.size, mtime: x.mtime, names: x.each?.map(\.tail)) })
            }
            return try JSON.string(View(id: d.id, label: d.label, other: other, scanned: d.scanned, files: d.files, extra: d.extra, bytes: d.bytes, total: d.groups.count, groups: groups))
        case "reveal", "move":
            // `move`: the copies in the folder `keep` stay, the others go
            guard let g = d.groups.first(where: { $0.id == body["group"] as? String }), let n = body[what == "move" ? "keep" : "from"] as? Int, g.roots.indices.contains(n) else {
                throw AppError("Backup Manager's lists changed: these files are not duplicates there any more.")
            }
            let r = g.roots[n], i = items[r.item]!
            if let a = BackupManager.away(i) { throw AppError("\(i.name) can't be reached now: \(a).") }
            if what == "reveal" {
                let p = FileDuplicates.join(FileDuplicates.join(i.path, r.path), g.labels != nil && g.files.count == 1 ? g.files[0].tail(n) : "")
                guard !p.split(separator: "/").contains(".."), FileManager.default.fileExists(atPath: p) else { throw AppError("It is not there any more: scan the drive in Backup Manager.") }
                reveal(URL(fileURLWithPath: p))
                return #"{"ok":true}"#
            }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            let from = g.roots.indices.filter { $0 != n && BackupManager.away(items[g.roots[$0].item]!) == nil }
            guard !from.isEmpty else { throw AppError("The other copies can't be reached now.") }
            // with those Lightroom uses: its catalogs are changed, so it must be closed
            let withLightroom = body["lightroom"] as? Bool ?? false, backup = body["backup"] as? Bool ?? true
            if withLightroom {
                var ids = Set<String>()
                for m in from { for s in standings(g, m, keep: n, items, lightroomUse(), away: { BackupManager.away(items[$0]!) != nil }) {
                    switch s { case .repoint(let c), .merge(let c): ids.formUnion(c); default: break }
                } }
                for l in ids { if let s = cat.sources[l] { try Lightroom.checkClosed(s.path) } }
            }
            guard let dest = choose("Choose where to move the copies that go: those in \(shown(r)) stay. They go in a folder “\(FileDuplicates.folder)” there", "Move Here", true, [], true) else { return #"{"cancelled":true}"# }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            let to = dest.lastPathComponent == FileDuplicates.folder ? dest : dest.appendingPathComponent(FileDuplicates.folder)
            try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            try leaveOutDestination(to)
            return try start("Keeping the copies in \(shown(r))", commit: { "Duplicates (File), \(d.label): \($0)" }) { [self] job in
                try moveDuplicates(g, keep: n, from: from, items: items, to: to, lightroom: withLightroom, backup: backup, job: job)
            }
        default: throw AppError("Unknown request file-duplicates/\(what)")
        }
    }

    /// Moves a group's files out of the folders `from`; those in the folder `keep` stay. Each is first compared, byte by byte, with the one that
    /// stays: there as listed, another file (not a hard link) and not discarded. Any doubt: it stays where it is.
    /// With `lightroom`, those that Lightroom uses too: all are compared, then the catalogs are changed to point to the copies that
    /// stay, and only then the files are moved. Stopped at any point, the catalogs point to files that are there.
    private func moveDuplicates(_ g: FileDuplicates.Group, keep: Int, from: [Int], items: [String: BackupManager.Item], to: URL, lightroom withLightroom: Bool, backup: Bool, job: Job) throws -> String {
        typealias File = FileDuplicates.File
        let fm = FileManager.default, all = g.files.count * from.count
        func rel(_ n: Int, _ f: File) -> String { FileDuplicates.join(g.roots[n].path, f.tail(n)) }
        func full(_ n: Int, _ f: File) -> String { items[g.roots[n].item]!.path + "/" + rel(n, f) }
        func asListed(_ n: Int, _ f: File) -> Bool {
            var s = stat()
            return lstat(full(n, f), &s) == 0 && s.st_mode & S_IFMT == S_IFREG && Int64(s.st_size) == f.size && Int64(s.st_mtimespec.tv_sec) == f.mtime(n)
        }
        func id(_ n: Int, _ f: File) -> String { Catalog.id(Catalog.sharedId(g.roots[n].item), rel(n, f)) }
        func discarded(_ id: String) -> Bool {
            cat.lock.lock(); defer { cat.lock.unlock() }
            return ([id] + (cat.twins[id] ?? [])).contains { cat.decisions[$0].map { $0.action == "discard" && $0.done == nil } ?? false }
        }
        var moved = 0, bytes: Int64 = 0, fixed = 0, lightroom = 0, changed = 0, different = 0, failed = 0, repointed = 0, merged = 0, step = 0, forget = Set<String>()
        var beside = Beside(), backedUp = Set<String>(), reread = Set<String>()
        func save() throws { job.flushTouched(); try cat.forget(forget); forget = [] }

        for n in from where !job.isCancelled {
            let r = g.roots[n], i = items[r.item]!, use = lightroomUse()
            let standing = standings(g, n, keep: keep, items, use, away: { BackupManager.away(items[$0]!) != nil })
            func low(_ p: String) -> String { p.precomposedStringWithCanonicalMapping.lowercased() }
            let group = Set(g.files.map { low(full(n, $0)) })
            func keyOf(_ path: String) -> String { fileKey(i, String(path.dropFirst(i.path.count + 1))) }
            // whether it is the same as the one that stays (if not, said why)
            func same(_ f: File) -> Bool {
                job.step(step, all, "Comparing \(f.tail(n))"); step += 1
                guard asListed(n, f), asListed(keep, f), !discarded(id(keep, f)) else {
                    // Backup Manager looks again at those that are not as it lists them
                    for m in [n, keep] where !asListed(m, f) { job.touch(full(m, f)) }
                    changed += 1; job.say("Left in place: \(rel(n, f)) (it, or the copy that stays, is not there as listed, or that one is discarded)"); return false
                }
                switch Videos.identical(full(n, f), full(keep, f), job) {
                case true?: return true
                case false?: different += 1; job.say("Left in place: \(rel(n, f)) (its content is different)")
                case nil: if !job.isCancelled { failed += 1; job.say("Left in place: \(rel(n, f)) (it can't be compared, or is the same file as the other)") }
                }
                return false
            }
            func away(_ path: String) throws {
                let dir = to.appendingPathComponent(FileDuplicates.join(i.name.replacingOccurrences(of: "/", with: ":"), Marks.parent(String(path.dropFirst(i.path.count + 1)))))
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let there = Actions.freeName(dir, Catalog.last(path))
                try fm.moveItem(at: URL(fileURLWithPath: path), to: there)
                job.touch(path, gone: true); job.touch(there.path)
            }
            // moves it, with what goes with it (`extra`) unless that is moved by itself or goes with another photo too
            func move(_ f: File, _ extra: [String]) throws -> Bool {
                let me = fileKey(i, rel(n, f)), keys = extra.map(keyOf)
                do { try away(full(n, f)) } catch { failed += 1; job.say("Could not move \(rel(n, f)): \(error.localizedDescription)"); return false }
                moved += 1; bytes += f.size
                if all <= 200 { job.say("Moved \(rel(n, f))") }
                for (x, key) in zip(extra, keys) where !group.contains(low(x)) {
                    let stem = (key as NSString).deletingPathExtension
                    guard ((use.beside[stem] ?? []) + (use.beside[(stem as NSString).deletingPathExtension] ?? [])).allSatisfy({ $0 == me }) else { continue }
                    do { try away(x) } catch { job.say("Could not move \(x): \(error.localizedDescription)") }
                }
                // what PhotoCatalog knows of it goes; its tags stay with the copy that stays
                let old = id(n, f), kept = id(keep, f)
                if cat.photo(old) != nil {
                    let t = cat.tags(of: old)
                    if !t.isEmpty, cat.photo(kept) != nil { _ = try cat.setTags([kept], add: t) }
                    forget.formUnion([old] + (cat.twins[old] ?? []))
                }
                if forget.count >= 200 { try save() } else if moved % 50 == 0 { job.flushTouched() }
                return true
            }

            // those Lightroom uses: compared first, with what is beside them
            var gone = Set<String>()
            if withLightroom {
                var ready: [(f: File, extra: [String], catalogs: [String])] = []
                for (f, s) in zip(g.files, standing) {
                    if job.isCancelled { break }
                    let ids: [String]
                    switch s { case .repoint(let c), .merge(let c): ids = c; default: continue }
                    guard same(f) else { continue }
                    let b = beside.plan(full(n, f), full(keep, f), own: { use.files[keyOf($0)] != nil }, job)
                    if job.isCancelled { break }
                    if let c = b.clash { lightroom += 1; job.say("Left in place: \(rel(n, f)) (\(c), which goes with it, is not the same beside the copy that stays)"); continue }
                    guard Beside.bring(b.copy, job) else { failed += 1; continue }
                    ready.append((f, b.extra, ids))
                }
                var pointed: [String: Set<String>] = [:], refused = Set<String>()            // tail → the catalogs changed
                for l in Set(ready.flatMap(\.catalogs)).sorted() where !job.isCancelled {
                    guard let s = cat.sources[l] else { continue }
                    job.step(step, all, "Changing \(s.name)")
                    do {
                        let mine = ready.filter { $0.catalogs.contains(l) && asListed(keep, $0.f) }
                        _ = try Lightroom.prepare(s.path, backup: backup && !backedUp.contains(l), job: job)
                        backedUp.insert(l)
                        try Lightroom.checkClosed(s.path)        // the backup can take a while
                        let done = try Lightroom.repoint(s.path, mine.map { x in
                            // one being taken out of the catalog is no photo to be a copy of
                            (full(n, x.f), full(keep, x.f), use.files[fileKey(items[g.roots[keep].item]!, rel(keep, x.f))]?.contains(l) == true)
                        })
                        let copies = done.values.filter(\.copy).count; merged += copies
                        for x in mine where done[full(n, x.f)] != nil { pointed[x.f.tail(n), default: []].insert(l) }
                        if !done.isEmpty { reread.insert(l); try cat.moveLightroomFiles(l, Dictionary(done.values.map { ($0.old, $0.new) }, uniquingKeysWith: { a, _ in a })) }
                        job.say("\(s.name): \(done.count) photo\(done.count == 1 ? "" : "s") now use\(done.count == 1 ? "s" : "") the copy that stays" + (copies > 0 ? ", \(copies) as virtual cop\(copies == 1 ? "y" : "ies") of the photo already there" : ""))
                    } catch { refused.insert(l); job.say("\(s.name) was not changed: \(error.localizedDescription)") }
                }
                // moved once every catalog that lists them points elsewhere
                for x in ready {
                    if job.isCancelled { break }
                    guard pointed[x.f.tail(n)] == Set(x.catalogs) else {
                        lightroom += 1
                        if refused.isDisjoint(with: x.catalogs) { job.say("Left in place: \(rel(n, x.f)) (Lightroom has it in a stack with photos that stay, is taking the other copy out, or changed since PhotoCatalog read it)") }
                        continue
                    }
                    repointed += 1
                    guard asListed(n, x.f), asListed(keep, x.f) else { changed += 1; job.say("Left in place: \(rel(n, x.f)) (it, or the copy that stays, changed meanwhile)"); continue }
                    if try move(x.f, x.extra) { gone.insert(x.f.tail(n)) }
                }
                try save()
            }
            for (f, s) in zip(g.files, standing) {
                if job.isCancelled { break }
                switch s {
                case .repoint, .merge: if !withLightroom { lightroom += 1 }; continue
                case .fixed: fixed += 1; continue
                case .stays(let why, let ids): lightroom += 1; job.say("Left in place: \(rel(n, f)) (\(ids.map { cat.catalogName($0) }.joined(separator: ", ")): \(why))"); continue
                case .with(let photos, _): guard gone.isSuperset(of: photos) else { lightroom += 1; continue }
                case .free: break
                }
                guard same(f) else { continue }
                // with another name or folder, its .xmp is not in the list by itself
                var extra: [String] = []
                if g.labels != nil {
                    let b = beside.plan(full(n, f), full(keep, f), only: FileDuplicates.isSidecar, own: { _ in false }, job)
                    if let c = b.clash { different += 1; job.say("Left in place: \(rel(n, f)) (\(c), which goes with it, is not the same beside the copy that stays)"); continue }
                    guard Beside.bring(b.copy, job) else { failed += 1; continue }
                    extra = b.extra
                }
                _ = try move(f, extra)
            }
            try save()
        }
        for l in reread.sorted() {
            guard let s = cat.sources[l] else { continue }
            do { job.say("\(s.name): " + (try Lightroom.read(s, cat: cat, task: job))); try cat.updateSource(l) { $0.imported = isoNow() } }
            catch { job.say("\(s.name) could not be read again: \(error.localizedDescription)") }
        }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return "Moved \(moved) file\(moved == 1 ? "" : "s") (\(size)) to \(to.path)" + (repointed > 0 ? "; Lightroom now uses the other copy of \(repointed)" + (merged > 0 ? " (\(merged) as virtual copies)" : "") : "")
            + [(lightroom, "are used by Lightroom, or go with a photo it uses"), (fixed, "are hidden or part of a library"), (changed, "are not there as listed, or have no other copy that stays"),
            (different, "have a different content"), (failed, "could not be compared or moved")].filter { $0.0 > 0 }.map { "; \($0.0) left in place: they \($0.1)" }.joined()
    }
}
