import Foundation

// Duplicates (File): the photos and videos that Backup Manager's lists have more than once on one physical drive. Read
// from its data each time and never stored, so it can't differ from it. The rule is Backup Manager's (`SuperTree.copyKey`, its
// Duplicates tab): same name, in a folder of the same name, same size and date; a drive's volumes together, a Mac's folders too.
// The extra copies are moved away (never deleted) after their content was compared, and Backup Manager is told.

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
    private func lists(_ listed: [String: String], _ key: String) -> String? {
        let stem = (key as NSString).deletingPathExtension      // photo.xmp, and photo.cr2.xmp
        return listed[key] ?? listed[stem + Self.beside] ?? listed[(stem as NSString).deletingPathExtension + Self.beside]
    }

    /// The files that Lightroom catalogs list (hidden and zipped ones too) → the catalog's name. Moved, they would be missing there.
    private func inLightroom() -> [String: String] {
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
            struct Folder: Encodable { var shown: String; var movable: Int; var bytes: Int64; var away: String?; var fixed: Int; var lightroom: [String: Int]; var catalogs: [String: Int] }
            struct FileView: Encodable { var name: String; var size: Int64; var mtime: Int64 }
            struct GroupView: Encodable { var id: String; var folders: [Folder]; var files: Int; var bytes: Int64; var list: [FileView] }
            struct View: Encodable { var id: String; var label: String; var scanned: String?; var files: Int; var extra: Int; var bytes: Int64; var total: Int; var groups: [GroupView] }
            let limit = min(max(1, body["limit"] as? Int ?? 50), 2000), listed = inLightroom()
            let away = Dictionary(d.items.map { ($0, BackupManager.away(items[$0]!)) }, uniquingKeysWith: { a, _ in a })
            cat.lock.lock(); defer { cat.lock.unlock() }
            let groups = d.groups.prefix(limit).map { g in
                GroupView(id: g.id, folders: g.roots.map { r in
                    var f = Folder(shown: shown(r), movable: 0, bytes: 0, away: away[r.item] ?? nil, fixed: 0, lightroom: [:], catalogs: [:])
                    let i = items[r.item]!, sid = Catalog.sharedId(r.item)
                    for x in g.files {
                        let p = FileDuplicates.join(r.path, x.tail)
                        if FileDuplicates.fixed(p) { f.fixed += 1; continue }
                        if let l = lists(listed, fileKey(i, p)) { f.lightroom[l, default: 0] += 1; continue }
                        f.movable += 1; f.bytes += x.size
                        for c in cat.catalogs(sid, p) { f.catalogs[cat.catalogName(c), default: 0] += 1 }
                    }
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
            guard let dest = choose("Choose where to move the \(g.files.count) duplicates in \(shown(r)). They go in a folder “\(FileDuplicates.folder)” there", "Move Here", true, [], true) else { return #"{"cancelled":true}"# }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            let to = dest.lastPathComponent == FileDuplicates.folder ? dest : dest.appendingPathComponent(FileDuplicates.folder)
            try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            try leaveOutDestination(to)
            return try start("Moving duplicates from \(shown(r))", commit: { "Duplicates (File), \(d.label): \($0)" }) { [self] job in
                try moveDuplicates(g, from: n, items: items, to: to, bm: bm, job: job)
            }
        default: throw AppError("Unknown request file-duplicates/\(what)")
        }
    }

    /// Moves a group's files out of one of its folders. Each is first compared, byte by byte, with a copy that stays: one that is
    /// there as listed, is another file (not a hard link) and is not discarded. Any doubt: it stays where it is.
    private func moveDuplicates(_ g: FileDuplicates.Group, from: Int, items: [String: BackupManager.Item], to: URL, bm: BackupManager, job: Job) throws -> String {
        let fm = FileManager.default, listed = inLightroom(), r = g.roots[from], i = items[r.item]!
        let others = g.roots.indices.filter { $0 != from && BackupManager.away(items[g.roots[$0].item]!) == nil }.map { g.roots[$0] }
        func asListed(_ path: String, _ f: FileDuplicates.File) -> Bool {
            var s = stat()
            return lstat(path, &s) == 0 && s.st_mode & S_IFMT == S_IFREG && Int64(s.st_size) == f.size && Int64(s.st_mtimespec.tv_sec) == f.mtime
        }
        func id(_ r: FileDuplicates.Root, _ f: FileDuplicates.File) -> String { Catalog.id(Catalog.sharedId(r.item), FileDuplicates.join(r.path, f.tail)) }
        func discarded(_ id: String) -> Bool {
            cat.lock.lock(); defer { cat.lock.unlock() }
            return ([id] + (cat.twins[id] ?? [])).contains { cat.decisions[$0].map { $0.action == "discard" && $0.done == nil } ?? false }
        }
        var moved = 0, bytes: Int64 = 0, fixed = 0, lightroom = 0, changed = 0, different = 0, failed = 0, forget = Set<String>()
        func save() throws { job.flushTouched(); try cat.forget(forget); forget = [] }
        for (n, f) in g.files.enumerated() {
            if job.isCancelled { break }
            job.step(n, g.files.count, "Comparing \(f.tail)")
            let rel = FileDuplicates.join(r.path, f.tail), path = i.path + "/" + rel
            if FileDuplicates.fixed(rel) { fixed += 1; continue }
            if let l = lists(listed, fileKey(i, rel)) { lightroom += 1; job.say("Left in place: \(rel) (\(l) lists it, or the photo it goes with)"); continue }
            let stay = others.filter { o in asListed(items[o.item]!.path + "/" + FileDuplicates.join(o.path, f.tail), f) && !discarded(id(o, f)) }
            guard asListed(path, f), !stay.isEmpty else {
                // Backup Manager looks again at those that are not as it lists them
                for p in [path] + others.map({ items[$0.item]!.path + "/" + FileDuplicates.join($0.path, f.tail) }) where !asListed(p, f) { job.touch(p) }
                changed += 1; job.say("Left in place: \(rel) (it, or its other copy, is not there as listed, or the other is discarded)"); continue
            }
            var same: FileDuplicates.Root?, unread = false
            for o in stay where same == nil {
                switch Videos.identical(path, items[o.item]!.path + "/" + FileDuplicates.join(o.path, f.tail), job) {
                case true?: same = o
                case false?: break
                case nil: unread = true
                }
            }
            if job.isCancelled { break }
            guard let same else {
                if unread { failed += 1; job.say("Left in place: \(rel) (it can't be compared, or is the same file as the other)") }
                else { different += 1; job.say("Left in place: \(rel) (its content is different)") }
                continue
            }
            do {
                let dir = to.appendingPathComponent(FileDuplicates.join(i.name.replacingOccurrences(of: "/", with: ":"), (rel as NSString).deletingLastPathComponent))
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let there = Actions.freeName(dir, (rel as NSString).lastPathComponent)
                try fm.moveItem(at: URL(fileURLWithPath: path), to: there)
                job.touch(path, gone: true); job.touch(there.path)
                moved += 1; bytes += f.size
                if g.files.count <= 200 { job.say("Moved \(rel)") }
                // what PhotoCatalog knows of it goes; its tags stay with the copy that stays
                let old = id(r, f), kept = id(same, f)
                if cat.photo(old) != nil {
                    let t = cat.tags(of: old)
                    if !t.isEmpty, cat.photo(kept) != nil { _ = try cat.setTags([kept], add: t) }
                    forget.formUnion([old] + (cat.twins[old] ?? []))
                }
            } catch { failed += 1; job.say("Could not move \(rel): \(error.localizedDescription)") }
            if forget.count >= 200 { try save() } else if moved % 50 == 0 { job.flushTouched() }
        }
        try save()
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return "Moved \(moved) file\(moved == 1 ? "" : "s") (\(size)) to \(to.path)" + [(lightroom, "are in a Lightroom catalog, or go with a photo in one"), (fixed, "are hidden or part of a library"), (changed, "are not there as listed, or have no other copy that stays"),
            (different, "have a different content"), (failed, "could not be compared or moved")].filter { $0.0 > 0 }.map { "; \($0.0) left in place: they \($0.1)" }.joined()
    }
}
