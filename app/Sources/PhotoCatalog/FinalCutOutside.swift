import Foundation

// The originals of a Final Cut library that are also in a folder outside it (or in a Photos library), and moving the copies outside away. The one
// in Final Cut always stays: without it the projects would miss it. Same size makes a candidate (`Videos.sets`); before a copy is moved its
// content is compared with the original in the library, and both are looked at as they are then.

extension FinalCut {
    struct Pair { var original: String; var copy: Videos.Copy }                 // original: relative to the library
    /// The copies of an event's originals in one folder.
    struct Outside: Encodable { var event: String; var dir: String; var place: String; var away: String?; var other: Bool      // other: not on the library's drive
        var files: Int; var bytes: Int64; var movable = 0; var photos = false                    // photos: in a Photos library
        var lightroom: [String: Int] = [:], catalogs: [String: Int] = [:]; var linked = 0, fixed = 0, tagged = 0
        var list: [File] = []
        struct File: Encodable { var name: String; var original: String; var bytes: Int64 } }

    /// The files outside that Final Cut libraries use through links ("leave in place"): moved, they would be missing there.
    static func linked(_ libraries: [String]) -> Set<String> {
        var out = Set<String>()
        for lib in libraries {
            for e in (try? FileManager.default.contentsOfDirectory(atPath: lib)) ?? [] where !e.hasPrefix(".") {
                let dir = lib + "/" + e + "/Original Media"
                guard let all = FileManager.default.enumerator(atPath: dir) else { continue }
                for case let f as String in all {
                    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: dir + "/" + f)) != nil, let r = realpath(dir + "/" + f, nil) else { continue }
                    out.insert(key(String(cString: r))); free(r)
                }
            }
        }
        return out
    }
    static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }
    static func real(_ path: String) -> String { guard let r = realpath(path, nil) else { return path }; defer { free(r) }; return String(cString: r) }
}

extension API {
    /// (event, folder outside) → the pairs, for one library.
    private func outside(_ lib: String) throws -> [String: [String: [FinalCut.Pair]]] {
        let drives = try drivesOutside()
        let pre = FinalCut.key(lib) + "/"
        var out: [String: [String: [FinalCut.Pair]]] = [:]
        for set in Videos.sets(cat, [Catalog.everything]).values {
            let mine = set.filter { $0.finalcut && FinalCut.key($0.path).hasPrefix(pre) }, others = set.filter { c in !c.finalcut && usable(c, drives) }
            var seen = Set<String>()
            for o in mine {
                let rel = String(o.path.precomposedStringWithCanonicalMapping.dropFirst(lib.precomposedStringWithCanonicalMapping.count + 1)), parts = rel.split(separator: "/")
                guard parts.count > 2, parts[1] == "Original Media" else { continue }
                let event = String(parts[0])
                // the same video twice in an event: the copy outside is listed once
                for c in others where seen.insert(event + "\n" + c.path).inserted { out[event, default: [:]][Marks.parent(c.path), default: []].append(.init(original: rel, copy: c)) }
            }
        }
        return out
    }

    /// Backup Manager's volumes and Mac folders that are not obsolete, and the paths of those that are backups: an old volume can have a backup's name.
    private struct Drives { var items: [String: BackupManager.Item]; var backups: Set<String> }
    private func drivesOutside() throws -> Drives {
        guard let bm else { return Drives(items: [:], backups: []) }
        let all = try bm.drives().flatMap(\.items)
        return Drives(items: Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }), backups: Set(try bm.items().filter { $0.copyOf != nil }.map { FinalCut.key($0.path) }))
    }
    private func usable(_ c: Videos.Copy, _ d: Drives) -> Bool {
        guard let s = cat.sources[c.place], let id = s.bm else { return true }        // added by hand, or a Photos library
        return d.items[id] != nil && !d.backups.contains(FinalCut.key(s.path))
    }

    /// Why a copy outside can't be moved; nil: it can. (Being away is told apart.)
    private enum Stays { case lightroom(String), linked, fixed, tagged, photos }
    private func stays(_ c: Videos.Copy, _ listed: [String: String], _ linked: Set<String>) -> Stays? {
        guard c.kind == "folder", let id = c.ids.first else { return .photos }
        if FinalCut.key(c.path).contains(".fcpbundle/") || FileDuplicates.fixed(Catalog.split(id).1) { return .fixed }
        let std = FinalCut.key((c.path as NSString).standardizingPath)
        if let l = lists(listed, Place.volume(c.path) != nil ? std : "\(c.machine ?? "?"):\(std)") { return .lightroom(l) }
        if linked.contains(FinalCut.key(c.path)) || linked.contains(FinalCut.key(FinalCut.real(c.path))) { return .linked }
        return cat.tags(of: id).isEmpty ? nil : .tagged
    }

    private func linkedNow() -> Set<String> { FinalCut.linked(foundView().filter { $0.kind == "finalcut" && $0.here }.map(\.path)) }

    func finalCutOutside(_ lib: String) throws -> String {
        let listed = inLightroom(), linked = linkedNow(), mine = Place.volume(lib), drives = try drivesOutside()
        let out = try outside(lib).flatMap { event, dirs in dirs.map { dir, pairs -> FinalCut.Outside in
            let c = pairs[0].copy, v = Place.volume(c.path), s = cat.sources[c.place]
            let item = s?.bm.flatMap { drives.items[$0] }                                      // another drive of the same name is not it
            let here = item.map { BackupManager.away($0) == nil } ?? v.map { FileManager.default.fileExists(atPath: "/Volumes/" + $0) } ?? (c.machine == Machine.name)
            var o = FinalCut.Outside(event: event, dir: dir, place: s.map { Place.label($0, nil) } ?? "?", away: here ? nil : v != nil ? "drive not connected" : "on \(c.machine ?? "another Mac")",
                                     other: v != mine, files: pairs.count, bytes: pairs.reduce(0) { $0 + $1.copy.size })
            for p in pairs {
                switch stays(p.copy, listed, linked) {
                case .lightroom(let n): o.lightroom[n, default: 0] += 1
                case .linked: o.linked += 1
                case .fixed: o.fixed += 1
                case .tagged: o.tagged += 1
                case .photos: o.photos = true
                case nil:
                    o.movable += 1
                    for x in Set(p.copy.ids.flatMap { cat.catalogs(of: $0) }) { o.catalogs[cat.catalogName(x), default: 0] += 1 }
                }
            }
            o.list = pairs.sorted { ($1.copy.size, $0.original) < ($0.copy.size, $1.original) }.prefix(200).map { .init(name: Catalog.last($0.copy.path), original: Catalog.last($0.original), bytes: $0.copy.size) }
            return o
        } }
        return try JSON.string(out.sorted { ($1.bytes, $0.dir) < ($0.bytes, $1.dir) })
    }

    func moveFinalCutOutside(_ lib: String, _ name: String, _ body: [String: Any]) throws -> String {
        guard let event = body["event"] as? String, let dir = body["dir"] as? String, let pairs = try outside(lib)[event]?[dir] else { throw AppError("Backup Manager's lists changed: these copies are not there any more.") }
        guard !busy else { throw AppError("Wait until the running task ends.") }
        if let id = cat.sources[pairs[0].copy.place]?.bm, let item = try drivesOutside().items[id], let a = BackupManager.away(item) { throw AppError("\(item.name) can't be reached now: \(a).") }
        guard let dest = choose("Choose where to move the copies in \(dir). They go in a folder “\(FileDuplicates.folder)” there", "Move Here", true, [], true) else { return #"{"cancelled":true}"# }
        guard !busy else { throw AppError("Wait until the running task ends.") }
        guard !dest.path.lowercased().contains(".fcpbundle") else { throw AppError("Choose a folder outside the library.") }
        let to = dest.lastPathComponent == FileDuplicates.folder ? dest : dest.appendingPathComponent(FileDuplicates.folder)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        try leaveOutDestination(to)
        return try start("Moving copies of \(event) from \(dir)", commit: { "Copies outside Final Cut, \(name), \(event): \($0)" }) { [self] job in
            let listed = inLightroom(), linked = linkedNow(), fm = FileManager.default
            var moved = 0, bytes: Int64 = 0, left = 0, forget = Set<String>()
            func regular(_ p: String, _ size: Int64) -> Bool { var s = stat(); return lstat(p, &s) == 0 && s.st_mode & S_IFMT == S_IFREG && Int64(s.st_size) == size }
            func stay(_ p: FinalCut.Pair, _ why: String) { left += 1; job.say("Left in place: \(Catalog.last(p.copy.path)): \(why)") }
            for (n, p) in pairs.enumerated() {
                if job.isCancelled { break }
                let c = p.copy, original = lib + "/" + p.original
                job.step(n, pairs.count, "Comparing \(Catalog.last(c.path)) with the one in Final Cut")
                switch stays(c, listed, linked) {
                case .lightroom(let l): stay(p, "Lightroom uses it (\(l))"); continue
                case .linked: stay(p, "a Final Cut library uses it from there"); continue
                case .fixed, .photos: stay(p, "it is hidden or part of a library"); continue
                case .tagged: stay(p, "it has tags"); continue
                case nil: break
                }
                guard regular(original, c.size), regular(c.path, c.size) else {
                    if !regular(c.path, c.size) { job.touch(c.path) }
                    stay(p, "it, or the one in Final Cut, is not there as listed"); continue
                }
                guard let same = Videos.identical(c.path, original, job) else { if job.isCancelled { break }; stay(p, "it can't be compared, or is the same file as the one in Final Cut"); continue }
                guard same else { stay(p, "its content is different"); continue }
                // both as they were, after a comparison that can take minutes
                guard regular(original, c.size), regular(c.path, c.size) else { stay(p, "it changed meanwhile"); continue }
                do {
                    let (sid, k) = Catalog.split(c.ids[0]), base = (cat.sources[sid]?.name ?? "Files").replacingOccurrences(of: "/", with: ":")
                    let folder = to.appendingPathComponent(FileDuplicates.join(base, Marks.parent(k)))
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    let there = Actions.freeName(folder, Catalog.last(c.path))
                    try fm.moveItem(at: URL(fileURLWithPath: c.path), to: there)
                    job.touch(c.path, gone: true); job.touch(there.path)
                    moved += 1; bytes += c.size; forget.formUnion(c.ids)
                    job.say("Moved \(Catalog.last(c.path))")
                } catch { stay(p, "it could not be moved: \(error.localizedDescription)") }
                if moved % 20 == 0 { job.flushTouched(); try cat.forget(forget); forget = [] }
            }
            job.flushTouched(); try cat.forget(forget)
            return "Moved \(moved) cop\(moved == 1 ? "y" : "ies") (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))) to \(to.path); \(moved == 1 ? "it stays" : "they stay") in Final Cut" + (left > 0 ? "; \(left) left in place (see Details)" : "")
        }
    }
}
