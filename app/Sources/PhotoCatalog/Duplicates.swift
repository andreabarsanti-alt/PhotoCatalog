import Foundation

/// Groups photos that look like copies of each other. Nine signals are computed for every group:
///   phash  256-bit perceptual hashes within 4 bits (the same picture)   fuzzy  64-bit hashes within 10 bits
///   dims   same width × height (either way)     date   same capture date
///   type   same file type                        size   same file size
///   name   same file name stem, same minute      blank  all pictures nearly uniform
///   samename  same file name stem, whatever the date (cheap candidates, to confirm with the pHash)
/// OR joins photos that share any chosen signal; AND only those that share all of them.
/// Score: 10 + the other signals when the pHash matches, else the number of other signals.
enum Duplicates {
    static let signals = ["phash", "fuzzy", "dims", "date", "type", "size", "name", "samename", "blank"]
    /// Signals that need the fingerprints, and those that need the details; the others need only the list.
    static let printSignals: Set<String> = ["phash", "fuzzy", "blank"], detailSignals: Set<String> = ["dims", "date", "name"]
    static let fuzzyDistance = 10
    /// The same file hashed by 1.x (Pillow, libheif) and by this app (ImageIO) can differ by a couple of bits.
    static let sameDistance = 4
    static let blankBits = 10

    struct Item { let id: String; let p: Photo
        var dims: String? { guard let w = p.w, let h = p.h, w > 0, h > 0 else { return nil }; return "\(min(w, h))x\(max(w, h))" }
        var stems: Set<String> { Set([p.name, p.orig].compactMap { $0.map { ($0 as NSString).deletingPathExtension.lowercased() } }.filter { !$0.isEmpty }) }
        /// The name it was taken with: a library names its files by UUID.
        var stem: String? { (p.orig ?? p.name).map { ($0 as NSString).deletingPathExtension.lowercased() }.flatMap { $0.isEmpty ? nil : $0 } }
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
            guard let d = x.p.taken, let s = x.stem else { return nil }
            return s + "|" + String(d.prefix(16))
        case "samename": return x.stem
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
                } else if sig == "samename" { for s in x.stems { add(s, i) }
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
        let samename = !g.map(\.stems).reduce(g[0].stems) { $0.intersection($1) }.isEmpty
        let name = samename && same(g.map { $0.p.taken.map { String($0.prefix(16)) } })
        let small = g.compactMap(\.small)
        var fz = false
        if small.count >= 2 { outer: for i in 0..<small.count { for j in (i + 1)..<small.count where (small[i] ^ small[j]).nonzeroBitCount <= fuzzyDistance { fz = true; break outer } } }
        let blank = g.allSatisfy(\.blank)
        let others = [dims, date, type, size, samename, fz].filter { $0 }.count
        return (phash ? 10 + others : others, ["phash": phash, "fuzzy": fz, "dims": dims, "date": date, "type": type, "size": size, "name": name, "samename": samename, "blank": blank])
    }

    /// Photos in groups already settled (exactly one file kept; records of the same file in several sources count once).
    static func resolved(_ cat: Catalog) -> Set<String> {
        var out = Set<String>()
        let twins = cat.twins
        for g in cat.groups where files(g.photos.filter({ cat.decisions[$0]?.action == "keep" }), twins) == 1 { out.formUnion(g.photos) }
        return out
    }

    /// How many different files these photos are (the records of one file in several sources count once).
    static func files(_ ids: [String], _ twins: [String: [String]]) -> Int {
        Set(ids.map { id in ([id] + (twins[id] ?? [])).min()! }).count
    }

    /// The photos a search compares. Videos have their own, simpler way (Videos.swift).
    private static func items(_ cat: Catalog, _ excluded: Set<String>, _ catalogs: [String]?) -> [Item] {
        let inScope = cat.inScope(catalogs)
        return cat.all().filter { $0.2.video != true && !excluded.contains($0.0) && inScope($0.0) }.map { Item(id: $0.0, p: $0.2) }
    }

    /// The photos that share all of the quick signals with another one: only they need fingerprints when all signals must match (AND).
    static func candidates(_ cat: Catalog, signals: [String], keepResolved: Bool, catalogs: [String]?) -> Set<String> {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let items = items(cat, keepResolved ? resolved(cat) : [], catalogs)
        return Set(groupAnd(items, signals).joined().map { items[$0].id })
    }

    /// The photos of a group that show the same picture, together (two or more each).
    static func pictures(_ g: [Item]) -> [[Int]] { groupOr(g, ["phash"]).map { $0.sorted() }.sorted { $0[0] < $1[0] } }

    /// Compares the pictures of groups found by other signals, once their fingerprints are made. A group whose pictures are
    /// not all the same is split: each picture gets its own group, the other photos stay together. It is left whole when
    /// that would hide a photo nobody looked at: one not compared (no fingerprint) left alone, or one already discarded.
    static func confirm(_ cat: Catalog, groups ids: Set<Int>) throws -> String {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var out: [Group] = [], next = (cat.groups.map(\.id).max() ?? 0) + 1
        var same = 0, split = 0, different = 0, unchecked = 0, whole = 0
        for g in cat.groups {
            let items = g.photos.compactMap { id in cat.photo(id).map { Item(id: id, p: $0.1) } }
            guard ids.contains(g.id), items.count >= 2 else { out.append(g); continue }
            func group(_ id: Int, _ x: [Item]) -> Group {
                let (s, sg) = score(x)
                return Group(id: id, score: s, signals: sg, photos: x.map(\.id), match: pictures(x).reduce(0) { $0 + $1.count })
            }
            let sets = pictures(items), matched = Set(sets.joined())
            let rest = items.indices.filter { !matched.contains($0) }.map { items[$0] }
            if items.contains(where: { $0.p.hash == nil }) { unchecked += 1 }
            else if sets.isEmpty { different += 1 }
            else if sets.count == 1 && rest.isEmpty { same += 1 }
            if sets.isEmpty || (sets.count == 1 && rest.isEmpty) { out.append(group(g.id, items)); continue }
            if rest.count == 1 && rest[0].p.hash == nil || g.photos.contains(where: { cat.decisions[$0]?.action == "discard" }) {
                whole += 1; out.append(group(g.id, items)); continue
            }
            split += 1
            for (n, x) in (sets.map { $0.map { items[$0] } } + (rest.count >= 2 ? [rest] : [])).enumerated() {
                out.append(group(n == 0 ? g.id : next, x)); if n > 0 { next += 1 }
            }
        }
        cat.groups = out
        try cat.saveGroups()
        return ["\(same) groups are the same picture", "\(different) are different pictures", split > 0 ? "\(split) split by picture" : "",
                whole > 0 ? "\(whole) partly the same, left whole (a photo is discarded or can't be compared)" : "",
                unchecked > 0 ? "\(unchecked) with photos that can't be compared now" : ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// Replaces the groups. `keepResolved`: settled groups stay as they are and their photos are left out.
    static func find(_ cat: Catalog, signals sigs: [String], and: Bool, keepResolved: Bool, catalogs: [String]? = nil, job: Job) throws -> (groups: Int, photos: Int) {
        cat.lock.lock(); defer { cat.lock.unlock() }
        try cat.pruneGroups(all: Catalog.all(catalogs))
        let excluded = keepResolved ? resolved(cat) : []
        let items = items(cat, excluded, catalogs)
        job.say("\(items.count) photos compared" + (excluded.isEmpty ? "" : "; \(excluded.count) in settled groups kept as they are"))
        let raw = and ? groupAnd(items, sigs) : groupOr(items, sigs)
        var scored: [(Int, [String: Bool], [String], Int)] = []
        for ix in raw {
            let g = ix.map { items[$0] }
            let (s, sg) = score(g)
            scored.append((s, sg, g.map { $0.id }.sorted(), pictures(g).reduce(0) { $0 + $1.count }))
        }
        scored.sort { a, b in a.0 != b.0 ? a.0 > b.0 : a.2[0] < b.2[0] }
        let kept = keepResolved ? cat.groups.filter { $0.photos.contains { excluded.contains($0) } } : []
        var next = (kept.map(\.id).max() ?? 0) + 1
        var groups = kept
        for (s, sg, ids, n) in scored { groups.append(Group(id: next, score: s, signals: sg, photos: ids, match: n)); next += 1 }
        cat.groups = groups
        try cat.saveGroups()
        try cat.saveSearch(Search(at: isoNow(), signals: sigs, and: and, catalogs: catalogs?.isEmpty == false ? catalogs : nil))
        return (scored.count, scored.reduce(0) { $0 + $1.2.count })
    }

    // MARK: choosing what to keep

    /// A decision made by hand (`by` nil) or by a rule (`by` "rule": a flow run again replaces those).
    static func decide(_ cat: Catalog, _ id: String, _ action: String?, by: String? = nil) {
        if let action { cat.decisions[id] = Decision(id: id, action: action, at: isoNow(), done: nil, by: by, loose: cat.isLoose(id) ? true : nil) } else { cat.decisions[id] = nil }
    }

    /// One step of a flow. Every step looks only at the photos still undecided in each group, so the order matters.
    ///   keep_unique                 where one photo is left (the others discarded), keep it
    ///   prefer_resolution, prefer_bigger, prefer_this_mac, prefer_has_original_filename,
    ///   prefer_shorter_filename, prefer_longer_filename
    ///   prefer_field                keep the photos whose `field` meets `op` (`value`); `negate` discards them instead
    ///   prefer_in_lightroom         keep the photos a Lightroom catalog lists
    ///   keep_one                    keep one and discard the others, whatever they are (they are the same): this Mac
    ///                               first, then with an original name, the biggest, by source and id
    /// Photos whose value is unknown are left undecided: a step never discards a photo for lack of information.
    struct Step: Codable {
        var action: String
        var field: String?
        var op: String?
        var value: String?
        var negate: Bool?
    }

    static let stepActions: Set<String> = ["keep_unique", "prefer_resolution", "prefer_bigger", "prefer_this_mac", "prefer_has_original_filename",
                                           "prefer_shorter_filename", "prefer_longer_filename", "prefer_field", "prefer_formula", "keep_one", "prefer_in_lightroom",
                                           // older names, kept for saved presets: field rules with a regular expression
                                           "prefer_filename", "prefer_path", "prefer_type",
                                           "prefer_oldest_taken", "prefer_newest_taken", "prefer_oldest_added", "prefer_newest_added"]

    /// The older single-purpose rules as field steps.
    static func normalized(_ st: Step) -> Step {
        var x = st
        switch st.action {
        case "prefer_filename": x = Step(action: "prefer_field", field: "orig_or_name", op: "matches", value: st.value, negate: st.negate)
        case "prefer_path": x = Step(action: "prefer_field", field: "path", op: "matches", value: st.value, negate: st.negate)
        case "prefer_type": x = Step(action: "prefer_field", field: "type", op: "matches", value: st.value, negate: st.negate)
        case "prefer_oldest_taken", "prefer_newest_taken", "prefer_oldest_added", "prefer_newest_added":
            x = Step(action: "prefer_field", field: st.action.hasSuffix("taken") ? "taken" : "added", op: st.action.contains("oldest") ? "earliest" : "latest", value: nil, negate: false)
        default: break
        }
        if x.action == "prefer_field", x.op == nil { x.op = "matches" }
        return x
    }

    /// Throws if the step cannot run (unknown action, bad value).
    static func check(_ st: Step) throws {
        let st = normalized(st)
        guard stepActions.contains(st.action) else { throw AppError("Unknown rule \(st.action)") }
        if st.action == "prefer_formula" {
            guard let v = st.value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { throw AppError("Write the formula.") }
            try Formula(v).probe()
            return
        }
        guard st.action == "prefer_field" else { return }
        let f = st.field ?? "", op = st.op ?? "matches"
        guard Fields.list.contains(where: { $0.0 == f }) || f == "orig_or_name" else { throw AppError("Unknown field \(f)") }
        if op == "matches" {
            guard let v = st.value, !v.isEmpty else { throw AppError("Type what the \(Fields.label(f)) should match.") }
            do { _ = try NSRegularExpression(pattern: v, options: .caseInsensitive) } catch { throw AppError("“\(v)” is not a valid regular expression.") }
        } else { try Fields.check(f, op, st.value) }
    }

    /// Applies one step to the groups (`only`, if given). Returns how many photos it decided. The caller locks and saves.
    static func apply(_ cat: Catalog, _ step: Step, only: Set<Int>?) throws -> Int {
        let st = normalized(step)
        try check(st)
        let action = st.action, f = st.field ?? "", op = st.op ?? "matches", negate = st.negate ?? false
        let rx = action == "prefer_field" && op == "matches" ? try st.value.map { try NSRegularExpression(pattern: $0, options: .caseInsensitive) } : nil
        func matches(_ s: String) -> Bool { rx?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        let formula = action == "prefer_formula" ? try Formula(st.value ?? "") : nil
        var changed = 0
        let twins = cat.twins
        for g in cat.groups where only == nil || only!.contains(g.id) {
            if cat.isAccepted(g.photos) { continue }    // accepted as not duplicates: all kept, for good
            if action == "keep_unique" {
                // one file left (records of the same file in several sources count once): keep it, in all of them
                let survivors = g.photos.filter { cat.decisions[$0]?.action != "discard" }
                if files(survivors, twins) == 1 { for id in survivors where cat.decisions[id] == nil { decide(cat, id, "keep", by: "rule"); changed += 1 } }
                continue
            }
            let undecided = g.photos.compactMap { id in cat.decisions[id] == nil ? cat.photo(id).map { (id: id, s: $0.0, p: $0.1) } : nil }
            guard undecided.count > 1 else { continue }
            var discard: [String] = []
            /// Keeps the photos with the best known value; photos with no value are left alone.
            func best<T: Comparable>(_ value: (Source, Photo) -> T?, highest: Bool) {
                let known = undecided.compactMap { x in value(x.s, x.p).map { (x.id, $0) } }
                guard known.count > 1, let target = highest ? known.map(\.1).max() : known.map(\.1).min() else { return }
                discard = known.filter { $0.1 != target }.map(\.0)
            }
            switch action {
            case "prefer_resolution": best({ _, p in p.w.flatMap { w in p.h.map { max(w, $0) } }.flatMap { $0 > 0 ? $0 : nil } }, highest: true)
            case "prefer_bigger": best({ _, p in p.size.flatMap { $0 > 0 ? $0 : nil } }, highest: true)
            case "prefer_shorter_filename", "prefer_longer_filename":
                let shorter = action.contains("shorter")
                best({ _, p in
                    let l = [p.orig, p.name].compactMap { $0.map { ($0 as NSString).deletingPathExtension.count } }.filter { $0 > 0 }
                    return shorter ? l.min() : l.max()
                }, highest: !shorter)
            case "prefer_has_original_filename":
                let has = undecided.filter { $0.p.orig != nil }
                if !has.isEmpty && has.count < undecided.count { discard = undecided.filter { $0.p.orig == nil }.map(\.id) }
            case "prefer_in_lightroom":
                let has = undecided.filter { $0.p.lightroom != nil }
                if !has.isEmpty && has.count < undecided.count { discard = undecided.filter { $0.p.lightroom == nil }.map(\.id) }
            case "prefer_this_mac":
                let here = undecided.filter { Place.here($0.s, $0.p) }
                if !here.isEmpty && here.count < undecided.count { discard = undecided.filter { !Place.here($0.s, $0.p) }.map(\.id) }
            case "keep_one":    // they are the same: keep one, the same one every time
                let pick = undecided.min { a, b in
                    let ka = (Place.here(a.s, a.p) ? 0 : 1, a.p.orig == nil ? 1 : 0, -(a.p.size ?? 0), a.s.name, a.id)
                    let kb = (Place.here(b.s, b.p) ? 0 : 1, b.p.orig == nil ? 1 : 0, -(b.p.size ?? 0), b.s.name, b.id)
                    return ka < kb
                }!
                discard = undecided.filter { $0.id != pick.id }.map(\.id)
            case "prefer_formula":
                let r = formula!.evaluate(undecided.map { Formula.object($0.s, $0.p) })
                let m = zip(undecided, r).filter { $0.1 == true }.map(\.0.id), n = zip(undecided, r).filter { $0.1 == false }.map(\.0.id)
                if !m.isEmpty && !n.isEmpty { discard = negate ? m : n }
            case "prefer_field" where Fields.relative.contains(op):
                if Fields.kind(f) == "date" { best({ _, p in Fields.date(f, p) }, highest: op == "latest") }
                else { best({ _, p in Fields.number(f, p) }, highest: op == "largest") }
                if negate {   // discard the best ones instead
                    let known = Set(undecided.filter { x in Fields.kind(f) == "date" ? Fields.date(f, x.p) != nil : Fields.number(f, x.p) != nil }.map(\.id))
                    let losers = Set(discard)
                    discard = discard.isEmpty ? [] : known.subtracting(losers).sorted()
                }
            case "prefer_field":
                var m: [String] = [], n: [String] = []
                for x in undecided {
                    let hit: Bool
                    if op == "matches" { hit = matches(Fields.value(f, x.s, x.p) ?? "") }
                    else { hit = Fields.test(f, op, st.value, x.s, x.p) }
                    if hit { m.append(x.id) } else { n.append(x.id) }
                }
                if !m.isEmpty && !n.isEmpty { discard = negate ? m : n }
            default: throw AppError("Unknown rule \(action)")
            }
            // A folder photo whose file another source keeps (a Lightroom catalog that imported it in place) is not
            // discarded: cleaning it up would move the file away from that source. Discarding a catalog's record of
            // it is fine (that takes it out of the catalog, the file stays).
            let going = Set(discard)
            discard = discard.filter { id in
                cat.sources[Catalog.split(id).0]?.kind != .folder
                    || !(twins[id] ?? []).contains { !going.contains($0) && cat.decisions[$0]?.action != "discard" }
            }
            for id in discard { decide(cat, id, "discard", by: "rule"); changed += 1 }
        }
        return changed
    }

    /// One rule on its own (the older `auto` request).
    static func auto(_ cat: Catalog, _ step: Step, only: Set<Int>?) throws -> Int {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let n = try apply(cat, step, only: only)
        try cat.saveDecisions()
        return n
    }

    /// Runs the steps in order. `replace`: first forget the decisions earlier rules made in these groups (not those
    /// made by hand, nor discards already handled), so running a changed flow again gives what the new flow says.
    /// `finish`: end with "keep the last one". Returns (cleared, decided per step, kept by the finish).
    struct Run { var steps: [Step]; var only: Set<Int>?; var finish: Bool }
    struct RunResult { var steps: [Int]; var finish: Int }

    /// Runs flows one after the other (a sequence of presets; one flow is a sequence of one). Each works on its own
    /// groups and decides only what the flows before it left undecided. `replace` clears what rules decided before
    /// in all their groups first, once.
    static func runFlows(_ cat: Catalog, _ runs: [Run], replace: Bool) throws -> (cleared: Int, runs: [RunResult]) {
        for r in runs { for st in r.steps { try check(st) } }
        cat.lock.lock(); defer { cat.lock.unlock() }
        var cleared = 0
        if replace {
            let all = runs.contains { $0.only == nil }
            let only = Set(runs.compactMap(\.only).flatMap { $0 })
            let ids = Set(cat.groups.filter { all || only.contains($0.id) }.flatMap(\.photos))
            for id in ids where cat.decisions[id]?.by == "rule" && cat.decisions[id]?.done == nil { cat.decisions[id] = nil; cleared += 1 }
        }
        var out: [RunResult] = []
        for r in runs {
            var counts: [Int] = []
            for st in r.steps { counts.append(try apply(cat, st, only: r.only)) }
            out.append(RunResult(steps: counts, finish: r.finish ? try apply(cat, Step(action: "keep_unique"), only: r.only) : 0))
        }
        try cat.saveDecisions()
        return (cleared, out)
    }
}

/// The details shown for a photo, in order, with their labels (also the fields a rule can test).
enum Fields {
    static let list: [(String, String)] = [
        ("source", "Source"), ("where", "Where"), ("path", "Path"), ("name", "File name"), ("orig", "Original name"),
        ("type", "Type"), ("size", "Size"), ("dims", "Dimensions"), ("taken", "Date taken"), ("added", "Date added"),
        ("modified", "Date modified"), ("make", "Make"), ("model", "Model"), ("lens", "Lens"), ("focal", "Focal length"),
        ("fnum", "Aperture"), ("iso", "ISO"), ("exposure", "Shutter"), ("gps", "Location"), ("caption", "Caption"),
        ("keywords", "Keywords"), ("tags", "Tags"), ("edited", "Edited"), ("favorite", "Favorite"), ("live", "Live photo"), ("burst", "Burst"),
        ("rating", "LR rating"), ("pick", "LR pick"), ("color", "LR color"), ("wb", "White balance"), ("gray", "Grayscale"),
        ("lightroom", "In Lightroom"), ("catalogs", "In catalogs"), ("hash", "pHash"),
    ]

    static func label(_ f: String) -> String { f == "orig_or_name" ? "file name" : (list.first { $0.0 == f }?.1 ?? f).lowercased() }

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
        case "orig_or_name": return p.orig ?? p.name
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
        case "tags": return p.tags?.joined(separator: ", ")
        case "edited": return b(p.edited)
        case "favorite": return b(p.favorite)
        case "live": return b(p.live)
        case "burst": return b(p.burst)
        case "rating": return p.rating.map(String.init)
        case "pick": return p.pick.map(String.init)
        case "color": return p.color
        case "wb": return p.wb
        case "gray": return b(p.gray)
        case "lightroom": return p.lightroom?.joined(separator: ", ")
        case "catalogs": return p.catalogs?.joined(separator: ", ")
        case "hash": return p.hash.map { String($0.prefix(16)) + "…" }
        default: return nil
        }
    }
}
