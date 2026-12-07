import Foundation

/// Groups photos that look like copies of each other. Eight signals are computed for every group:
///   phash  256-bit perceptual hashes within 4 bits (the same picture)   fuzzy  64-bit hashes within 10 bits
///   dims   same width × height (either way)     date   same capture date
///   type   same file type                        size   same file size
///   name   same file name stem, same minute      blank  all pictures nearly uniform
/// OR joins photos that share any chosen signal; AND only those that share all of them.
/// Score: 10 + the other signals when the pHash matches, else the number of other signals.
enum Duplicates {
    static let signals = ["phash", "fuzzy", "dims", "date", "type", "size", "name", "blank"]
    static let fuzzyDistance = 10
    /// The same file hashed by 1.x (Pillow, libheif) and by this app (ImageIO) can differ by a couple of bits.
    static let sameDistance = 4
    static let blankBits = 10

    struct Item { let id: String; let p: Photo
        var dims: String? { guard let w = p.w, let h = p.h, w > 0, h > 0 else { return nil }; return "\(min(w, h))x\(max(w, h))" }
        var stems: Set<String> { Set([p.name, p.orig].compactMap { $0.map { ($0 as NSString).deletingPathExtension.lowercased() } }.filter { !$0.isEmpty }) }
        var blank: Bool { p.hash.map { PHash.bits($0) < Duplicates.blankBits } ?? false }
        var small: UInt64? { p.hash8.flatMap { UInt64($0, radix: 16) } }
    }

    static func key(_ sig: String, _ x: Item) -> String? {
        switch sig {
        case "phash": return nil         // pairwise: near()
        case "dims": return x.dims
        case "date": return x.p.taken
        case "type": return x.p.type?.uppercased()
        case "size": return x.p.size.map(String.init)
        case "name":
            guard let d = x.p.taken, let fn = x.p.name ?? x.p.orig else { return nil }
            let s = (fn as NSString).deletingPathExtension.lowercased()
            return s.isEmpty ? nil : s + "|" + String(d.prefix(16))
        case "blank": return x.blank ? "1" : nil
        default: return nil
        }
    }

    struct UF { var parent: [Int]
        init(_ n: Int) { parent = Array(0..<n) }
        mutating func find(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        mutating func union(_ a: Int, _ b: Int) { let a = find(a), b = find(b); if a != b { parent[a] = b } }
    }

    static func groupOr(_ items: [Item], _ sigs: [String]) -> [[Int]] {
        var uf = UF(items.count)
        for sig in sigs where sig != "fuzzy" && sig != "phash" {
            var idx: [String: Int] = [:]
            func add(_ k: String, _ i: Int) { if let j = idx[k] { uf.union(j, i) } else { idx[k] = i } }
            for (i, x) in items.enumerated() {
                if sig == "name" {
                    guard let d = x.p.taken else { continue }
                    for s in x.stems { add(s + "|" + String(d.prefix(16)), i) }
                } else if let k = key(sig, x) { add(k, i) }
            }
        }
        if sigs.contains("phash") { near(items, &uf) }
        if sigs.contains("fuzzy") { fuzzy(items, &uf) }
        var comp: [Int: [Int]] = [:]
        for i in items.indices { comp[uf.find(i), default: []].append(i) }
        return comp.values.filter { $0.count >= 2 }
    }

    /// The same picture: 256-bit hashes within `sameDistance` bits. Equal hashes are joined first; distinct hashes
    /// that share one of 5 slices (two hashes within 4 bits always do) are then checked.
    static func near(_ items: [Item], _ uf: inout UF) {
        var first: [String: Int] = [:]
        for (i, x) in items.enumerated() {
            guard let h = x.p.hash else { continue }
            if let j = first[h] { uf.union(j, i) } else { first[h] = i }
        }
        let uniq = Array(first)
        guard uniq.count >= 2, let len = uniq.first?.key.count, len > 0 else { return }
        let slices = sameDistance + 1
        let cuts = (0...slices).map { $0 * len / slices }
        let chars = uniq.map { Array($0.key.utf8) }
        var checked = Set<Int64>()
        for s in 0..<slices {
            var buckets: [ArraySlice<UInt8>: [Int]] = [:]
            for (u, c) in chars.enumerated() where c.count == len { buckets[c[cuts[s]..<cuts[s + 1]], default: []].append(u) }
            for b in buckets.values where b.count >= 2 && b.count <= 5000 {
                for a in 0..<b.count { for c in (a + 1)..<b.count {
                    let (u, v) = (b[a], b[c])
                    guard checked.insert(Int64(min(u, v)) << 32 | Int64(max(u, v))).inserted else { continue }
                    if PHash.distance(uniq[u].key, uniq[v].key) <= sameDistance { uf.union(uniq[u].value, uniq[v].value) }
                } }
            }
        }
    }

    /// Near matches: pairs that share one of the 8 bytes of their 64-bit hash are candidates, each checked
    /// exactly (as the Python version did; pairs that differ in every byte are not found).
    static func fuzzy(_ items: [Item], _ uf: inout UF) {
        let hs = items.enumerated().compactMap { i, x in x.small.map { (i, $0) } }
        guard hs.count >= 2 else { return }
        var seen = Set<Int64>()
        for band in 0..<8 {
            var buckets: [UInt64: [(Int, UInt64)]] = [:]
            for (i, h) in hs { buckets[(h >> (UInt64(band) * 8)) & 0xFF, default: []].append((i, h)) }
            for b in buckets.values where b.count >= 2 {
                for a in 0..<b.count { for c in (a + 1)..<b.count {
                    let (i, x) = b[a], (j, y) = b[c]
                    let pair = Int64(min(i, j)) << 32 | Int64(max(i, j))
                    if seen.insert(pair).inserted, (x ^ y).nonzeroBitCount <= fuzzyDistance { uf.union(i, j) }
                } }
            }
        }
    }

    static func groupAnd(_ items: [Item], _ sigs: [String]) -> [[Int]] {
        let pairSigs = sigs.filter { $0 == "phash" || $0 == "fuzzy" }
        let bucketSigs = sigs.filter { $0 != "fuzzy" && $0 != "phash" }
        // pairwise signals one after the other, each inside the groups of the previous ones
        func refine(_ groups: [[Int]]) -> [[Int]] {
            var gs = groups
            for sig in pairSigs {
                gs = gs.flatMap { b in groupOr(b.map { items[$0] }, [sig]).map { $0.map { b[$0] } } }
            }
            return gs
        }
        if bucketSigs.isEmpty { return refine([Array(items.indices)]) }
        var idx: [String: [Int]] = [:]
        outer: for (i, x) in items.enumerated() {
            var parts: [String] = []
            for s in bucketSigs { guard let k = key(s, x) else { continue outer }; parts.append(k) }
            idx[parts.joined(separator: "\u{1F}"), default: []].append(i)
        }
        return refine(idx.values.filter { $0.count >= 2 })
    }

    static func score(_ g: [Item]) -> (Int, [String: Bool]) {
        func same<T: Hashable>(_ v: [T?]) -> Bool { v.allSatisfy { $0 != nil } && Set(v.compactMap { $0 }).count == 1 }
        let hashes = g.compactMap(\.p.hash)
        var phash = hashes.count == g.count && hashes.count >= 2
        if phash { outer: for i in 0..<hashes.count { for j in (i + 1)..<hashes.count where PHash.distance(hashes[i], hashes[j]) > sameDistance { phash = false; break outer } } }
        let dims = same(g.map(\.dims)), date = same(g.map(\.p.taken))
        let type = same(g.map { $0.p.type?.uppercased() }), size = same(g.map(\.p.size))
        let name = !g.map(\.stems).reduce(g[0].stems) { $0.intersection($1) }.isEmpty
        let small = g.compactMap(\.small)
        var fz = false
        if small.count >= 2 { outer: for i in 0..<small.count { for j in (i + 1)..<small.count where (small[i] ^ small[j]).nonzeroBitCount <= fuzzyDistance { fz = true; break outer } } }
        let blank = g.allSatisfy(\.blank)
        let others = [dims, date, type, size, name, fz].filter { $0 }.count
        return (phash ? 10 + others : others, ["phash": phash, "fuzzy": fz, "dims": dims, "date": date, "type": type, "size": size, "name": name, "blank": blank])
    }

    /// Photos in groups already settled (exactly one kept).
    static func resolved(_ cat: Catalog) -> Set<String> {
        var out = Set<String>()
        for g in cat.groups where g.photos.filter({ cat.decisions[$0]?.action == "keep" }).count == 1 { out.formUnion(g.photos) }
        return out
    }

    /// Replaces the groups. `keepResolved`: settled groups stay as they are and their photos are left out.
    static func find(_ cat: Catalog, signals sigs: [String], and: Bool, keepResolved: Bool, job: Job) throws -> (groups: Int, photos: Int) {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let excluded = keepResolved ? resolved(cat) : []
        let items = cat.all().filter { !excluded.contains($0.0) }.map { Item(id: $0.0, p: $0.2) }
        job.say("\(items.count) photos compared" + (excluded.isEmpty ? "" : "; \(excluded.count) in settled groups kept as they are"))
        let raw = and ? groupAnd(items, sigs) : groupOr(items, sigs)
        var scored: [(Int, [String: Bool], [String])] = []
        for ix in raw {
            let g = ix.map { items[$0] }
            let (s, sg) = score(g)
            scored.append((s, sg, g.map { $0.id }.sorted()))
        }
        scored.sort { a, b in a.0 != b.0 ? a.0 > b.0 : a.2[0] < b.2[0] }
        let kept = keepResolved ? cat.groups.filter { $0.photos.contains { excluded.contains($0) } } : []
        var next = (kept.map(\.id).max() ?? 0) + 1
        var groups = kept
        for (s, sg, ids) in scored { groups.append(Group(id: next, score: s, signals: sg, photos: ids)); next += 1 }
        cat.groups = groups
        try cat.saveGroups()
        return (scored.count, scored.reduce(0) { $0 + $1.2.count })
    }

    // MARK: choosing what to keep

    static func decide(_ cat: Catalog, _ id: String, _ action: String?) {
        if let action { cat.decisions[id] = Decision(id: id, action: action, at: isoNow(), done: nil) } else { cat.decisions[id] = nil }
    }

    /// Applies a rule to the undecided photos of each group (of `only`, if given). Returns how many photos changed.
    /// `op` is how a field rule tests the value (see `Fields.test`); "matches" (a regular expression) by default.
    static func auto(_ cat: Catalog, action: String, pattern: String?, field: String?, op: String = "matches", negate: Bool, only: Set<Int>?) throws -> Int {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var changed = 0
        let rx = op == "matches" ? try pattern.map { try NSRegularExpression(pattern: $0, options: .caseInsensitive) } : nil
        if action == "prefer_field", op != "matches" { try Fields.check(field ?? "", op, pattern) }
        func matches(_ s: String) -> Bool { rx?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        for g in cat.groups where only == nil || only!.contains(g.id) {
            if action == "keep_unique" {
                let survivors = g.photos.filter { cat.decisions[$0]?.action != "discard" }
                if survivors.count == 1, cat.decisions[survivors[0]]?.action != "keep" { decide(cat, survivors[0], "keep"); changed += 1 }
                continue
            }
            let undecided = g.photos.compactMap { id in cat.decisions[id] == nil ? cat.photo(id).map { (id, $0.0, $0.1) } : nil }
            guard undecided.count > 1 else { continue }
            var discard: [String] = []
            switch action {
            case "prefer_filename", "prefer_path", "prefer_type", "prefer_field":
                // "earliest", "latest", "smallest", "largest": compared with the other photos of the group
                let f = field ?? "", relative = Fields.relative.contains(op)
                var best: String?, bestN: Double?
                if relative {
                    if Fields.kind(f) == "date" {
                        let vs = undecided.compactMap { Fields.date(f, $0.2) }
                        best = op == "earliest" ? vs.min() : vs.max()
                    } else {
                        let vs = undecided.compactMap { Fields.number(f, $0.2) }
                        bestN = op == "smallest" ? vs.min() : vs.max()
                    }
                }
                let (m, n) = undecided.reduce(into: ([String](), [String]())) { acc, x in
                    if relative {   // photos without the value are left undecided: they cannot be compared
                        if best != nil, let d = Fields.date(f, x.2) { if d == best { acc.0.append(x.0) } else { acc.1.append(x.0) } }
                        if bestN != nil, let v = Fields.number(f, x.2) { if v == bestN { acc.0.append(x.0) } else { acc.1.append(x.0) } }
                        return
                    }
                    if action == "prefer_field", op != "matches" {
                        if Fields.test(field ?? "", op, pattern, x.1, x.2) { acc.0.append(x.0) } else { acc.1.append(x.0) }
                        return
                    }
                    let v: String
                    switch action {
                    case "prefer_path": v = Place.file(x.1, x.2) ?? x.2.key
                    case "prefer_type": v = x.2.type ?? ""
                    case "prefer_field": v = Fields.value(field ?? "", x.1, x.2) ?? ""
                    default: v = x.2.orig ?? x.2.name ?? ""
                    }
                    if matches(v) { acc.0.append(x.0) } else { acc.1.append(x.0) }
                }
                if !m.isEmpty && !n.isEmpty { discard = negate ? m : n }
            case "prefer_resolution", "prefer_bigger":
                func s(_ p: Photo) -> Int64 { action == "prefer_bigger" ? (p.size ?? 0) : Int64(max(p.w ?? 0, p.h ?? 0)) }
                let best = undecided.map { s($0.2) }.max() ?? 0
                if best > 0 { discard = undecided.filter { s($0.2) < best }.map(\.0) }
            case "prefer_shorter_filename", "prefer_longer_filename":
                let shorter = action.contains("shorter")
                func len(_ p: Photo) -> Int { let l = [p.orig, p.name].compactMap { $0.map { ($0 as NSString).deletingPathExtension.count } }; return (shorter ? l.min() : l.max()) ?? 0 }
                let target = shorter ? undecided.map { len($0.2) }.min()! : undecided.map { len($0.2) }.max()!
                if target > 0 { discard = undecided.filter { len($0.2) != target }.map(\.0) }
            case "prefer_has_original_filename":
                let has = undecided.filter { $0.2.orig != nil }, not = undecided.filter { $0.2.orig == nil }
                if !has.isEmpty && !not.isEmpty { discard = not.map(\.0) }
            case "prefer_oldest_taken", "prefer_newest_taken", "prefer_oldest_added", "prefer_newest_added":
                let withDate = undecided.compactMap { x -> (String, String)? in (action.hasSuffix("taken") ? x.2.taken : x.2.added).map { (x.0, $0) } }
                guard withDate.count > 1 else { continue }
                let target = action.contains("oldest") ? withDate.map(\.1).min()! : withDate.map(\.1).max()!
                discard = withDate.filter { $0.1 != target }.map(\.0)
            case "prefer_this_mac":
                let here = undecided.filter { Place.here($0.1, $0.2) }
                if !here.isEmpty && here.count < undecided.count { discard = undecided.filter { !Place.here($0.1, $0.2) }.map(\.0) }
            default: throw AppError("Unknown rule \(action)")
            }
            for id in discard { decide(cat, id, "discard"); changed += 1 }
        }
        try cat.saveDecisions()
        return changed
    }
}

/// The details shown for a photo, in order, with their labels (also the fields a rule can test).
enum Fields {
    static let list: [(String, String)] = [
        ("source", "Source"), ("where", "Where"), ("path", "Path"), ("name", "File name"), ("orig", "Original name"),
        ("type", "Type"), ("size", "Size"), ("dims", "Dimensions"), ("taken", "Date taken"), ("added", "Date added"),
        ("modified", "Date modified"), ("make", "Make"), ("model", "Model"), ("lens", "Lens"), ("focal", "Focal length"),
        ("fnum", "Aperture"), ("iso", "ISO"), ("exposure", "Shutter"), ("gps", "Location"), ("caption", "Caption"),
        ("keywords", "Keywords"), ("edited", "Edited"), ("favorite", "Favorite"), ("live", "Live photo"), ("burst", "Burst"),
        ("rating", "LR rating"), ("pick", "LR pick"), ("color", "LR color"), ("wb", "White balance"), ("gray", "Grayscale"),
        ("hash", "pHash"),
    ]

    static let dates: Set<String> = ["taken", "added", "modified"]
    static let numbers: Set<String> = ["size", "dims", "focal", "fnum", "iso", "exposure", "rating", "pick"]
    static let flags: Set<String> = ["edited", "favorite", "live", "burst", "gray"]

    /// How a rule can test the field: "date", "number", "flag" or "text" (a regular expression).
    static func kind(_ f: String) -> String {
        dates.contains(f) ? "date" : numbers.contains(f) ? "number" : flags.contains(f) ? "flag" : "text"
    }

    /// The field as a number: size in MB, dimensions as the longer side in pixels, shutter in seconds.
    static func number(_ f: String, _ p: Photo) -> Double? {
        switch f {
        case "size": return p.size.map { Double($0) / 1_000_000 }
        case "dims": return p.w.flatMap { w in p.h.map { Double(max(w, $0)) } }
        case "focal": return p.focal
        case "fnum": return p.fnum
        case "iso": return p.iso.map(Double.init)
        case "exposure": return p.exposure
        case "rating": return p.rating.map(Double.init)
        case "pick": return p.pick.map(Double.init)
        default: return nil
        }
    }

    static let relative: Set<String> = ["earliest", "latest", "smallest", "largest"]

    static func date(_ f: String, _ p: Photo) -> String? {
        f == "taken" ? p.taken : f == "added" ? p.added : f == "modified" ? p.modified : nil
    }

    static func flag(_ f: String, _ p: Photo) -> Bool? {
        switch f {
        case "edited": return p.edited
        case "favorite": return p.favorite
        case "live": return p.live
        case "burst": return p.burst
        case "gray": return p.gray
        default: return nil
        }
    }

    /// A number as typed: "12", "2.8", "1/250".
    static func parse(_ s: String?) -> Double? {
        guard let s = s?.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."), !s.isEmpty else { return nil }
        let parts = s.split(separator: "/")
        if parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]), b != 0 { return a / b }
        return Double(s)
    }

    /// A date as typed: YYYY, YYYY-MM, YYYY-MM-DD, optionally with a time; "/" and "." also separate.
    static func date(_ s: String?) -> String? {
        guard var s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        s = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: " ", with: "T")
        return s.range(of: #"^\d{4}(-\d{2}(-\d{2}(T\d{2}(:\d{2}(:\d{2})?)?)?)?)?$"#, options: .regularExpression) != nil ? s : nil
    }

    /// Throws if the condition cannot be applied to the field.
    static func check(_ f: String, _ op: String, _ value: String?) throws {
        switch (kind(f), op) {
        case ("date", "earliest"), ("date", "latest"), ("number", "smallest"), ("number", "largest"):
            break
        case ("date", "before"), ("date", "after"), ("date", "on"):
            if date(value) == nil { throw AppError("Type the date as YYYY, YYYY-MM or YYYY-MM-DD") }
        case ("number", "less"), ("number", "more"), ("number", "equal"):
            if parse(value) == nil { throw AppError("Type a number (a shutter speed may be 1/250)") }
        case ("flag", "yes"), ("flag", "no"), (_, "set"):
            break
        default: throw AppError("A rule on \(f) cannot test \"\(op)\"")
        }
    }

    /// Whether the photo meets the condition; a photo without the value never does.
    /// Dates compare at the precision typed: "after 2022-08" means from September 2022.
    static func test(_ f: String, _ op: String, _ typed: String?, _ s: Source, _ p: Photo) -> Bool {
        if op == "set" { return value(f, s, p).map { !$0.isEmpty } ?? false }
        switch kind(f) {
        case "date":
            guard let d = date(typed), let v = date(f, p) else { return false }
            let cut = String(v.prefix(d.count))
            return op == "before" ? cut < d : op == "after" ? cut > d : cut == d
        case "number":
            guard let n = parse(typed), let v = number(f, p) else { return false }
            let eps = max(abs(n), 1) * 1e-6
            return op == "less" ? v < n - eps : op == "more" ? v > n + eps : abs(v - n) <= eps
        case "flag":
            guard let v = flag(f, p) else { return false }
            return op == "yes" ? v : !v
        default: return false
        }
    }

    static func value(_ f: String, _ s: Source, _ p: Photo) -> String? {
        func n(_ d: Double?) -> String? { d.map { num($0, 4) } }
        func b(_ v: Bool?) -> String? { v.map { $0 ? "yes" : "no" } }
        switch f {
        case "source": return s.name
        case "where": return Place.label(s, p)
        case "path": return Place.file(s, p) ?? "Photos: \(p.key)"
        case "name": return p.name
        case "orig": return p.orig
        case "type": return p.type
        case "size": return p.size.map(String.init)
        case "dims": return p.w.flatMap { w in p.h.map { "\(w) × \($0)" } }
        case "taken": return p.taken
        case "added": return p.added
        case "modified": return p.modified
        case "make": return p.make
        case "model": return p.model
        case "lens": return p.lens
        case "focal": return n(p.focal)
        case "fnum": return n(p.fnum)
        case "iso": return p.iso.map(String.init)
        case "exposure": return p.exposure.map { $0 > 0 && $0 < 1 ? "1/\(Int((1 / $0).rounded()))" : num($0, 2) }
        case "gps": return p.lat.flatMap { la in p.lon.map { "\(num(la, 5)), \(num($0, 5))" } }
        case "caption": return p.caption
        case "keywords": return p.keywords?.joined(separator: ", ")
        case "edited": return b(p.edited)
        case "favorite": return b(p.favorite)
        case "live": return b(p.live)
        case "burst": return b(p.burst)
        case "rating": return p.rating.map(String.init)
        case "pick": return p.pick.map(String.init)
        case "color": return p.color
        case "wb": return p.wb
        case "gray": return b(p.gray)
        case "hash": return p.hash.map { String($0.prefix(16)) + "…" }
        default: return nil
        }
    }
}
