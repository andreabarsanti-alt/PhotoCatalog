import Foundation
import CryptoKit

/// Duplicates of videos, the simple way: videos of exactly the same size are one set, whatever their names. The size comes
/// from the lists, so no video is opened and no drive is needed. Before a discard is moved its content is compared with a
/// copy that stays (`check`): only the very same file is ever moved.
enum Videos {
    /// One file. `ids`: its records in the catalog (a file in two folder sources has two); none when only listed, inside a
    /// Final Cut library.
    struct Copy { var ids: [String]; var place: String; var size: Int64; var mtime: Int64?; var path: String; var name: String; var kind: String
        var machine: String?; var bm: (id: String, rel: String)? = nil
        /// The file can be reached now.
        var here: Bool { (Place.volume(path) != nil || machine == Machine.name) && FileManager.default.fileExists(atPath: path) }
        /// PhotoCatalog can do something with it.
        var manageable: Bool { !ids.isEmpty }
        var finalcut: Bool { kind == "finalcut" } }

    /// Every set: size → its files (two or more, one at least outside Final Cut). `scope`: the catalogs and drives to look in (none: all).
    static func sets(_ cat: Catalog, _ scope: [String]? = nil) -> [Int64: [Copy]] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var by: [Int64: [Copy]] = [:]
        let twins = cat.twins
        let inScope = cat.inScope(scope), on = cat.sourcesOn(scope)
        for (sid, m) in cat.photos {
            guard let s = cat.sources[sid], s.kind == .folder || s.kind == .library else { continue }
            for (k, p) in m where p.video == true {
                guard let size = p.size, size > 0, let f = Place.file(s, p) else { continue }       // no file: only in iCloud
                let id = Catalog.id(sid, k)
                guard inScope(id) else { continue }
                let same = ([id] + (twins[id] ?? [])).filter(inScope)
                guard same.min() == id else { continue }
                by[size, default: []].append(Copy(ids: same.sorted(), place: sid, size: size, mtime: s.kind == .folder ? p.mtime : nil, path: f,
                                                  name: p.orig ?? (f as NSString).lastPathComponent, kind: s.kind.rawValue, machine: s.machine, bm: s.bm.map { ($0, k) }))
            }
        }
        for (s, l) in cat.finalCutFound() where on?.contains(s.id) != false {
            for v in l.videos where v.size > 0 {
                by[v.size, default: []].append(Copy(ids: [], place: "lib:" + s.id + "/" + l.path, size: v.size, mtime: v.mtime, path: s.path + "/" + v.path, name: (v.path as NSString).lastPathComponent,
                                                    kind: "finalcut", machine: s.machine, bm: s.bm.map { ($0, v.path) }))
            }
        }
        return by.compactMapValues { x in
            // the same path twice (a library inside two sources) is one file
            var seen = Set<String>()
            let u = x.sorted { ($0.ids.isEmpty ? 1 : 0, $0.path) < ($1.ids.isEmpty ? 1 : 0, $1.path) }.filter { seen.insert(libraryKey($0.machine, $0.path)).inserted }
            return u.count > 1 && u.contains { !$0.finalcut } ? u : nil
        }
    }

    static func libraryKey(_ machine: String?, _ path: String) -> String {
        (Place.volume(path) != nil ? "" : (machine ?? "?") + ":") + path.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func decision(_ cat: Catalog, _ c: Copy) -> Decision? { c.ids.lazy.compactMap { cat.decisions[$0] }.first }
    /// Still there after the decisions, outside Final Cut.
    static func stays(_ cat: Catalog, _ c: Copy) -> Bool { !c.finalcut && decision(cat, c)?.action != "discard" }

    /// Decides one file by hand. The last copy outside Final Cut can't be discarded (`scope` All photos: copies in no catalog count).
    static func decide(_ cat: Catalog, _ id: String, _ action: String?, _ scope: [String]? = nil) throws {
        cat.lock.lock(); defer { cat.lock.unlock() }
        guard let size = cat.photo(id)?.1.size, let set = sets(cat, Catalog.all(scope) ? [Catalog.everything] : nil)[size], let c = set.first(where: { $0.ids.contains(id) }) else { throw AppError("This video is in no set any more.") }
        if action == "discard", !set.contains(where: { $0.path != c.path && stays(cat, $0) }) {
            throw AppError(set.contains(where: \.finalcut) ? "This is the last copy outside Final Cut: it stays." : "This is the last copy: it stays.")
        }
        for i in c.ids { Duplicates.decide(cat, i, action) }
        try cat.saveDecisions()
    }

    /// In every set, keeps the copy in the first of `order` (places) and discards the others not decided by hand. Decisions of
    /// earlier rules are made again.
    static func keepFirst(_ cat: Catalog, _ order: [String], _ scope: [String]? = nil) throws -> (kept: Int, discarded: Int, bytes: Int64) {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var kept = 0, out = 0, bytes: Int64 = 0
        for set in sets(cat, scope).values {
            func byHand(_ c: Copy) -> String? { decision(cat, c).flatMap { $0.by == "rule" && $0.done == nil ? nil : $0.action } }
            let open = set.filter { !$0.finalcut && byHand($0) != "discard" }
            guard open.count > 1 else { continue }
            let first = open.min { a, b in
                let ka = (byHand(a) == "keep" ? 0 : 1, rank[a.place] ?? .max, a.path.count, a.path), kb = (byHand(b) == "keep" ? 0 : 1, rank[b.place] ?? .max, b.path.count, b.path)
                return ka < kb
            }!
            for c in open where c.manageable && byHand(c) == nil {
                let keep = c.path == first.path && c.machine == first.machine
                for i in c.ids { Duplicates.decide(cat, i, keep ? "keep" : "discard", by: "rule") }
                if keep { kept += 1 } else { out += 1; bytes += c.size }
            }
        }
        try cat.saveDecisions()
        return (kept, out, bytes)
    }

    static func clearRules(_ cat: Catalog, _ scope: [String]? = nil) throws -> Int {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var n = 0
        for set in sets(cat, scope).values { for c in set { for i in c.ids where cat.decisions[i]?.by == "rule" && cat.decisions[i]?.done == nil { cat.decisions[i] = nil; n += 1 } } }
        try cat.saveDecisions()
        return n
    }

    // MARK: before a discard is moved

    enum Verdict { case same(String), different, later(String) }

    /// Checks that discarded videos are copies of one that stays.
    final class Checker {
        let cat: Catalog, bm: BackupManager?, job: Job
        private let sets: [Int64: [Copy]]
        private var sums: [String: [String: BackupManager.Sum]] = [:]
        init(_ cat: Catalog, _ bm: BackupManager?, _ job: Job) { self.cat = cat; self.bm = bm; self.job = job; sets = Videos.sets(cat, [Catalog.everything]) }

        /// The fingerprint Backup Manager has of a file, when it is of the file as listed now.
        private func sum(_ c: Copy) -> String? {
            guard let bm, let b = c.bm else { return nil }
            if sums[b.id] == nil { sums[b.id] = bm.checksums(b.id) }
            guard let s = sums[b.id]?[b.rel.precomposedStringWithCanonicalMapping], s.size == c.size, s.mtime == c.mtime else { return nil }
            return s.sha256
        }

        func check(_ id: String) -> Verdict {
            guard let size = cat.photo(id)?.1.size, let set = sets[size], let c = set.first(where: { $0.ids.contains(id) }) else { return .later("no other copy is listed any more") }
            let others = set.filter { $0.path != c.path && Videos.stays(cat, $0) }
            guard !others.isEmpty else { return .later("no copy of it stays") }
            guard let now = Library.size(c.path) else { return .later("it can't be read now") }
            guard now == c.size else { return .later("it changed since it was listed") }
            var mine: String?, away: [String] = []
            for o in others {
                if job.isCancelled { return .later("stopped") }
                if o.here {
                    switch Videos.identical(c.path, o.path, job) {
                    case true?: return .same(o.path)
                    case false?: continue
                    case nil: away.append(o.path); continue
                    }
                }
                guard let theirs = sum(o) else { away.append(o.path); continue }
                if mine == nil { mine = Videos.sha256(c.path, job) }
                guard let mine else { return .later("it can't be read now") }
                if mine == theirs { return .same(o.path) }
            }
            return away.isEmpty ? .different : .later("the copy that stays can't be read now: \(away[0])")
        }
    }

    private static func open(_ p: String) -> Int32 { let fd = Darwin.open(p, O_RDONLY); if fd >= 0 { _ = fcntl(fd, F_NOCACHE, 1) }; return fd }
    private static func fill(_ fd: Int32, _ b: UnsafeMutableRawPointer, _ n: Int) -> Int {
        var got = 0
        while got < n { let r = Darwin.read(fd, b + got, n - got); if r < 0 { return -1 }; if r == 0 { break }; got += r }
        return got
    }

    /// Whether two files have the same content; nil: one can't be read (or the task was stopped).
    static func identical(_ a: String, _ b: String, _ job: Job? = nil) -> Bool? {
        let fa = open(a), fb = open(b)
        defer { if fa >= 0 { close(fa) }; if fb >= 0 { close(fb) } }
        guard fa >= 0, fb >= 0 else { return nil }
        // the same file by two paths (a hard link, another name of a disk) is not a copy
        var sa = stat(), sb = stat()
        guard fstat(fa, &sa) == 0, fstat(fb, &sb) == 0, !(sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino) else { return nil }
        guard sa.st_size == sb.st_size else { return false }
        let n = 4 << 20
        let ba = UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 4096), bb = UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 4096)
        defer { ba.deallocate(); bb.deallocate() }
        while true {
            if job?.isCancelled == true { return nil }
            let ra = fill(fa, ba, n), rb = fill(fb, bb, n)
            if ra < 0 || rb < 0 { return nil }
            if ra != rb || memcmp(ba, bb, ra) != 0 { return false }
            if ra < n { return true }
        }
    }

    static func sha256(_ path: String, _ job: Job? = nil) -> String? {
        let fd = open(path); guard fd >= 0 else { return nil }
        let n = 4 << 20, b = UnsafeMutableRawPointer.allocate(byteCount: n, alignment: 4096)
        defer { close(fd); b.deallocate() }
        var h = SHA256()
        while true {
            if job?.isCancelled == true { return nil }
            let r = fill(fd, b, n); if r < 0 { return nil }
            h.update(bufferPointer: UnsafeRawBufferPointer(start: b, count: r))
            if r < n { return h.finalize().map { String(format: "%02x", $0) }.joined() }
        }
    }
}

extension BackupManager {
    struct Sum { var size: Int64; var mtime: Int64; var sha256: String }
    /// The fingerprints Backup Manager made of a drive's files, by path.
    func checksums(_ id: String) -> [String: Sum] {
        guard let t = try? String(contentsOf: root.appendingPathComponent("checksums/\(id).tsv"), encoding: .utf8) else { return [:] }
        var out: [String: Sum] = [:]
        for l in t.split(separator: "\n").dropFirst() {
            let c = l.split(separator: "\t", omittingEmptySubsequences: false)
            guard c.count >= 4, let s = Int64(c[1]), let m = Int64(c[2]) else { continue }
            out[Self.unescape(String(c[0]))] = Sum(size: s, mtime: m, sha256: String(c[3]))
        }
        return out
    }
}

// MARK: - Requests: videos, and the catalogs and libraries found in Backup Manager's lists

extension API {
    struct CopyView: Encodable { var id: String?; var name: String; var path: String; var place: String; var placeName: String; var kind: String; var here: Bool; var decision: String?; var done: String? }
    struct SetView: Encodable { var size: Int64; var copies: [CopyView] }
    struct PlaceView: Encodable { var place: String; var name: String; var kind: String; var videos: Int; var `where`: String }
    struct VideosView: Encodable { var videos: Int; var sets: [SetView]; var total: Int; var matching: Int; var extra: Int64; var discards: Int; var discardBytes: Int64; var places: [PlaceView]
        var drives: [Drive] }         // the drives and Macs with videos of the catalogs chosen, ticked or not
    struct Drive: Encodable { var place: String; var videos: Int }

    func videosView(_ body: [String: Any]) -> VideosView {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let only = (body["place"] as? String).flatMap { $0.isEmpty ? nil : $0 }, all = body["settled"] as? Bool ?? false
        let limit = min(body["limit"] as? Int ?? 100, 2000), find = (body["find"] as? String ?? "").lowercased()
        let scope = body["catalogs"] as? [String], inScope = cat.inScope(scope), sets = Videos.sets(cat, scope)
        var places: [String: PlaceView] = [:], names: [String: String] = [:]
        var extra: Int64 = 0, discards = 0, discardBytes: Int64 = 0, open: [(Int64, Int64, [Videos.Copy])] = []
        for (size, set) in sets {
            for c in set {
                if places[c.place] == nil {
                    let lib = c.place.hasPrefix("lib:"), sid = lib ? Catalog.split(String(c.place.dropFirst(4))).0 : c.place, s = cat.sourceOrLibrary(sid)
                    let name = lib ? ((c.place as NSString).lastPathComponent as NSString).deletingPathExtension : s?.name ?? sid
                    names[c.place] = name
                    places[c.place] = PlaceView(place: c.place, name: name, kind: c.kind, videos: 0, where: s.map { Place.label($0, nil) } ?? "")
                }
                places[c.place]!.videos += 1
                if let d = Videos.decision(cat, c), d.action == "discard", d.done == nil { discards += 1; discardBytes += size }
            }
            let staying = set.filter { Videos.stays(cat, $0) }
            // settled too: every copy that stays was decided (kept: not the same after all)
            let left = staying.contains { $0.manageable && Videos.decision(cat, $0) == nil } || staying.contains { !$0.manageable } ? staying.count : min(1, staying.count)
            let save = Int64(max(0, left - 1)) * size
            extra += save
            if !all, left <= 1 { continue }
            if let only, !set.contains(where: { $0.place == only }) { continue }
            if !find.isEmpty, !set.contains(where: { $0.path.lowercased().contains(find) || $0.name.lowercased().contains(find) }) { continue }
            open.append((save, size, set))
        }
        open.sort { ($0.1, $0.0) > ($1.1, $1.0) }        // the biggest videos first
        let shown = open.prefix(limit).map { _, size, set in
            SetView(size: size, copies: set.map { c in
                let d = Videos.decision(cat, c)
                return CopyView(id: c.ids.first, name: c.name, path: c.path, place: c.place, placeName: names[c.place] ?? "", kind: c.kind, here: c.here, decision: d?.action, done: d?.done)
            })
        }
        let inCatalogs = cat.inScope(scope?.filter { !$0.hasPrefix(Catalog.placeMark) })
        var videos = 0, drives: [String: Int] = [:]
        for (id, s, p) in cat.all() where p.video == true && inCatalogs(id) { drives[Place.label(s, nil), default: 0] += 1; if inScope(id) { videos += 1 } }
        // the order chosen before, then drives, Macs, libraries
        let saved = UserDefaults.standard.stringArray(forKey: "videoPlaces") ?? [], rank = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let order = places.values.filter { $0.kind != "finalcut" }.sorted {
            (rank[$0.place] ?? .max, ["library": 0, "folder": 1][$0.kind] ?? 2, $0.where, $0.name) < (rank[$1.place] ?? .max, ["library": 0, "folder": 1][$1.kind] ?? 2, $1.where, $1.name) }
        return VideosView(videos: videos, sets: Array(shown), total: sets.count, matching: open.count, extra: extra, discards: discards, discardBytes: discardBytes,
                          places: order + places.values.filter { $0.kind == "finalcut" }.sorted { $0.name < $1.name },
                          drives: drives.keys.sorted().map { Drive(place: $0, videos: drives[$0]!) })
    }

    func videosRequest(_ what: String, _ body: [String: Any]) throws -> String {
        switch what {
        case "": return try JSON.string(videosView(body))
        case "decide":
            guard let id = body["id"] as? String else { throw AppError("Unknown video.") }
            let a = body["action"] as? String
            try Videos.decide(cat, id, a == "keep" || a == "discard" ? a : nil, body["catalogs"] as? [String])
            commitSoon("Decisions")
        case "keep-first":
            let order = body["order"] as? [String] ?? []
            UserDefaults.standard.set(order, forKey: "videoPlaces")
            let r = try Videos.keepFirst(cat, order, body["catalogs"] as? [String])
            git.commit("Videos: \(r.kept) kept, \(r.discarded) discarded")
            return try json(["kept": r.kept, "discarded": r.discarded, "bytes": r.bytes])
        case "clear":
            let n = try Videos.clearRules(cat, body["catalogs"] as? [String])
            git.commit("Videos: \(n) decisions of rules cleared")
            return try json(["cleared": n])
        default: throw AppError("Unknown request videos/\(what)")
        }
        return try json(stats())
    }

    struct FoundView: Encodable { var kind: String; var name: String; var path: String; var place: String; var here: Bool; var files: Int; var videos: Int; var size: Int64
        var source: String?; var backup: Bool; var zip: Bool; var machine: String?; var added: String? = nil }        // added: the id of a Final Cut library added by hand

    /// The Lightroom catalogs, Photos libraries and Final Cut libraries in Backup Manager's lists (not in folders left out), and the Final Cut libraries added by hand.
    func foundView() -> [FoundView] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let read = Dictionary(cat.sources.values.filter { $0.kind == .lightroom || $0.kind == .library }.map { (Videos.libraryKey($0.machine, $0.path), $0.id) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>(), out: [FoundView] = []
        for (sid, f) in cat.shared {
            guard let s = cat.sources[sid], cat.inUse(s) else { continue }
            let ex = Exclusions(s)
            for l in f.found where !ex.hasFiles(in: (l.path as NSString).deletingLastPathComponent) {
                let path = s.path + "/" + l.path, key = Videos.libraryKey(s.machine, path)
                guard seen.insert(key).inserted else { continue }
                out.append(view(s, l, path, key))
            }
        }
        for (s, l) in cat.finalCutFound() {
            let path = s.path + "/" + l.path, key = Videos.libraryKey(s.machine, path)
            guard seen.insert(key).inserted else { continue }
            var v = view(s, l, path, key); v.added = s.id
            out.append(v)
        }
        func view(_ s: Source, _ l: BackupManager.Found, _ path: String, _ key: String) -> FoundView {
            FoundView(kind: l.kind.rawValue, name: Lightroom.name(l.path), path: path, place: Place.label(s, nil),
                                     here: (s.machine == nil || s.machine == Machine.name) && FileManager.default.fileExists(atPath: path), files: l.files, videos: l.videos.count, size: l.size,
                                     source: read[key], backup: BackupManager.inBackups(l.path), zip: l.kind == .lightroom && Lightroom.isZip(l.path), machine: s.machine)
        }
        return out.sorted { ($0.backup ? 1 : 0, $0.place, $0.name) < ($1.backup ? 1 : 0, $1.place, $1.name) }
    }

    /// Reads catalogs and libraries found: they become sources (the same one on every Mac).
    func readFound(_ paths: [String]) throws -> String {
        let want = Set(paths), list = foundView().filter { want.contains($0.path) && $0.kind != "finalcut" }
        guard !list.isEmpty else { throw AppError("Nothing to read.") }
        return try start(list.count == 1 ? "Reading \(list[0].name)" : "Reading \(list.count) catalogs and libraries", commit: { "Read \($0)" }) { [self] job in
            var done: [String] = [], failed = 0
            for (n, l) in list.enumerated() where !job.isCancelled {
                job.step(n, list.count, l.name)
                guard l.here else { failed += 1; job.say("\(l.name): \(l.place) can't be read now"); continue }
                do {
                    let kind: SourceKind = l.kind == "lightroom" ? .lightroom : .library
                    let key = Videos.libraryKey(l.machine, l.path)
                    let id = l.source ?? "S" + String(format: "%08x%04x", SQLite.fnv(key), SQLite.fnv("2" + key) & 0xffff)
                    let new = cat.sources[id] == nil
                    var s = cat.sources[id] ?? Source(id: id, kind: kind, path: l.path, name: l.name + (l.machine == nil ? " (\(Place.volume(l.path) ?? ""))" : ""), machine: l.machine, user: Machine.user, added: isoNow())
                    if new, s.isZip { s.hidden = true; s.changed = isoNow() }
                    if new { try cat.addSource(s) }
                    do {
                        let r = kind == .lightroom ? try Lightroom.read(s, cat: cat, task: job) : try Library.importLibrary(s, cat: cat, task: job).text
                        job.say("\(l.name): \(r)")
                    } catch { if new { try cat.removeSource(id) }; throw error }
                    try cat.updateSource(id) { $0.imported = isoNow() }
                    done.append(l.name + (new && s.isZip ? " (zipped: under Hidden)" : ""))
                } catch { failed += 1; job.say("\(l.name): \(error.localizedDescription)") }
            }
            if cat.adoptLightroomDecisions() > 0 { try cat.saveDecisions() }
            return (done.isEmpty ? "nothing" : done.joined(separator: ", ")) + (failed > 0 ? " (\(failed) could not be read: see Details)" : "")
        }
    }
}
