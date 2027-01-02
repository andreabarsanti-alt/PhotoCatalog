import Foundation

// The Explore tab: finding photos in all the catalogs. `Explore` is an index of every photo in a catalog, each once, made
// from the catalogs' contents and kept until they change. What can be searched is `Explore.filters`: the page draws them from
// that list, so a new one is one entry there (and, for a new `kind`, how the page draws it: `XFILTER` in app.js).

final class Explore: @unchecked Sendable {
    struct Row {
        var n: Int                  // its place in `rows`
        var item: Content.Item
        var source: Int             // in `sources`
        var photo: Photo            // with what Lightroom knows of it
        var catalogs: [String]
        var date: String?           // when it was taken; if not known, the file's oldest date (`fileDate`)
        var fileDate: Bool
        var names: [UInt8]          // to search in: file name and original name, folded
        var folder: Int             // in `folders`
        var library: String? = nil  // the Final Cut library it is in
    }
    private(set) var rows: [Row] = []
    private(set) var folders: [[UInt8]] = [[]]
    private(set) var sources: [Source] = []
    private var at: [String: Int] = [:]      // photo or Lightroom entry id → row
    /// PhotoCatalog's tags, by row: they change without the index being made again.
    private var tagged: (stamp: Int, rows: [Int: [String]]) = (-1, [:])
    let stamp: String
    let loose: Bool             // the photos in no catalog are in it too (`catalogs` is empty)

    // MARK: filters

    /// What a test looks a row up in.
    struct Look { var folders: [[UInt8]]; var sources: [Source]; var tags: [Int: [String]] }
    typealias Test = (Row, Look) -> Bool
    struct Filter {
        var id: String, label: String, hint: String
        var kind: String                            // how the page asks for it: "text" (a string), "date" ({from, to}), "details" ([{field, op, value}])
        var suggest: String? = nil                  // the field whose values are suggested while typing
        var make: (Any) throws -> Test?             // the test for what was typed; nil: nothing to test
    }

    static let filters: [Filter] = [
        Filter(id: "name", label: "Name", hint: "File name or folder", kind: "text") { v in
            let words = fold(v as? String ?? "").split(separator: 32).map { Array($0) }
            if words.isEmpty { return nil }
            // every word, each in the name or in the folder; one with a "/" in the whole path
            return { r, x in words.allSatisfy { w in
                has(r.names, w) || has(x.folders[r.folder], w) || (w.contains(47) && has(x.folders[r.folder] + [47] + r.names, w))
            } }
        },
        Filter(id: "date", label: "Date", hint: "2019, 2019-07 or 2019-07-21", kind: "date") { v in
            let d = v as? [String: Any] ?? [:]
            func typed(_ k: String) throws -> String? {
                guard let s = (d[k] as? String)?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
                guard let t = Fields.date(s) else { throw AppError("Type the date as YYYY, YYYY-MM or YYYY-MM-DD") }
                return t
            }
            let from = try typed("from"), to = try typed("to")
            if from == nil && to == nil { return nil }
            // at the precision typed: up to 2019 is all of 2019
            return { r, _ in
                guard let t = r.date else { return false }
                return (from.map { t.prefix($0.count) >= $0 } ?? true) && (to.map { t.prefix($0.count) <= $0 } ?? true)
            }
        },
        Filter(id: "tags", label: "Tag or keyword", hint: "One, or several with commas", kind: "text", suggest: "tags") { v in
            let words = list(v as? String ?? "").map(fold)
            if words.isEmpty { return nil }
            return { r, x in
                let have = ((x.tags[r.n] ?? []) + (r.photo.keywords ?? [])).map(fold)
                return words.allSatisfy { w in have.contains { has($0, w) } }
            }
        },
        Filter(id: "details", label: "Details", hint: "", kind: "details") { v in
            let tests = try (v as? [[String: Any]] ?? []).compactMap { try condition($0["field"] as? String ?? "", $0["op"] as? String ?? "", $0["value"] as? String ?? "") }
            return tests.isEmpty ? nil : { r, x in tests.allSatisfy { $0(r, x) } }
        },
    ]

    /// The details a condition can be on: those of `Fields`, but what has a filter of its own or means nothing to people.
    static let details = Fields.list.filter { !["source", "name", "orig", "taken", "keywords", "tags", "catalogs", "hash"].contains($0.0) }
    /// Those with few different values, suggested while typing.
    static let suggested: Set<String> = ["where", "type", "make", "model", "lens", "color", "wb", "lightroom"]
    static func ops(_ kind: String) -> [(String, String)] {
        let any = [("set", "is known"), ("unset", "is not known")]
        switch kind {
        case "number": return [("min", "at least"), ("max", "at most"), ("equal", "is")] + any
        case "date": return [("after", "after"), ("before", "before"), ("on", "in or on")] + any
        case "flag": return [("yes", "yes"), ("no", "no")]
        default: return [("has", "contains"), ("not", "does not contain")] + any
        }
    }

    /// One condition on a detail; nil while its value is not typed yet.
    private static func condition(_ f: String, _ op: String, _ value: String) throws -> Test? {
        let kind = Fields.kind(f), value = value.trimmingCharacters(in: .whitespaces)
        guard details.contains(where: { $0.0 == f }), ops(kind).contains(where: { $0.0 == op }) else { throw AppError("Unknown condition on \(f).") }
        func on(_ t: @escaping (Source, Photo) -> Bool) -> Test { { r, x in t(x.sources[r.source], r.photo) } }
        switch op {
        case "set": return on { Fields.test(f, "set", nil, $0, $1) }
        case "unset": return on { !Fields.test(f, "set", nil, $0, $1) }
        case "yes", "no": return on { Fields.test(f, op, nil, $0, $1) }
        default: break
        }
        if value.isEmpty { return nil }
        if kind == "text" {
            let w = fold(value), want = op == "has"
            return on { s, p in has(fold(Fields.value(f, s, p) ?? ""), w) == want }
        }
        let rule = op == "min" ? "less" : op == "max" ? "more" : op
        try Fields.check(f, rule, value)
        if rule == op { return on { Fields.test(f, op, value, $0, $1) } }
        return on { Fields.number(f, $1) != nil && !Fields.test(f, rule, value, $0, $1) }
    }

    /// The values a detail has in the photos, the most used first ("tags": tags and keywords).
    func values(_ f: String, tags: [Int: [String]]) -> [String] {
        guard f == "tags" || Self.suggested.contains(f) else { return [] }
        let parts = Catalog.inParts(rows.count) { part -> [String: Int] in
            var n: [String: Int] = [:]
            for r in self.rows[part] {
                if f == "tags" { for t in Set((tags[r.n] ?? []) + (r.photo.keywords ?? [])) { n[t, default: 0] += 1 } }
                else if f == "lightroom" { for t in r.photo.lightroom ?? [] { n[t, default: 0] += 1 } }
                else if let v = Fields.value(f, self.sources[r.source], r.photo), !v.isEmpty { n[v, default: 0] += 1 }
            }
            return n
        }
        let all = parts.reduce(into: [String: Int]()) { $0.merge($1, uniquingKeysWith: +) }
        return all.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(500).map(\.key)
    }

    /// "a, b" → its parts.
    static func list(_ s: String) -> [String] { s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

    /// Any case, any accent.
    static func fold(_ s: String) -> [UInt8] { Array((s.utf8.allSatisfy { $0 < 128 } ? s.lowercased() : s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)).utf8) }
    private static func has(_ text: [UInt8], _ word: [UInt8]) -> Bool { memmem(text, text.count, word, word.count) != nil }

    // MARK: order

    static let sorts: [(id: String, label: String)] = [("newest", "Newest first"), ("oldest", "Oldest first"), ("name", "By name")]
    private var orders: [String: [Int]] = [:]
    private let lock = NSLock()

    /// All the rows in an order, made once. Photos without a date come last.
    private func order(_ sort: String) -> [Int] {
        lock.lock(); defer { lock.unlock() }
        if let o = orders[sort] { return o }
        func byName(_ a: Int, _ b: Int) -> Bool {
            let x = rows[a], y = rows[b]
            if x.names != y.names { return x.names.lexicographicallyPrecedes(y.names) }
            return x.item.id < y.item.id
        }
        func byDate(_ first: @escaping (String, String) -> Bool) -> (Int, Int) -> Bool {
            { a, b in
                switch (self.rows[a].date, self.rows[b].date) {
                case let (x?, y?): return x == y ? byName(a, b) : first(x, y)
                case (_?, nil): return true
                case (nil, _?): return false
                default: return byName(a, b)
                }
            }
        }
        let o = Array(rows.indices).sorted(by: sort == "name" ? byName : sort == "oldest" ? byDate(<) : byDate(>))
        orders[sort] = o
        return o
    }

    /// The rows that pass every filter (`values`: filter id → what was typed) and are in one of these catalogs (none: any; `everything`: or in none).
    func find(_ values: [String: Any], catalogs: [String], sort: String, tags: [Int: [String]]) throws -> [Int] {
        var tests = try Self.filters.compactMap { f in try values[f.id].flatMap(f.make) }
        if Catalog.all(catalogs) {} else if catalogs.isEmpty { if loose { tests.append { r, _ in !r.catalogs.isEmpty } } } else { let s = Set(catalogs); tests.append { r, _ in r.catalogs.contains(where: s.contains) } }
        let o = order(sort), look = Look(folders: folders, sources: sources, tags: tags)
        if tests.isEmpty { return o }
        return Catalog.inParts(o.count) { part in o[part].filter { i in tests.allSatisfy { $0(self.rows[i], look) } } }.flatMap { $0 }
    }

    // MARK: index

    func row(_ id: String) -> Row? { at[id].map { rows[$0] } }

    func tags(_ cat: Catalog) -> [Int: [String]] {
        lock.lock(); defer { lock.unlock() }
        if tagged.stamp != cat.tagStamp {
            var m: [Int: [String]] = [:]
            for t in cat.tags.values where !t.tags.isEmpty { if let i = at[t.id] { m[i] = Tagged.join(m[i] ?? [], t.tags) } }
            tagged = (cat.tagStamp, m)
        }
        return tagged.rows
    }

    init(_ cat: Catalog, stamp: String, loose: Bool) {
        self.stamp = stamp; self.loose = loose
        let twins = cat.twins, shared = cat.sharedEntries, listed = cat.lightroom.folder
        var folderAt: [String: Int] = ["": 0], sourceAt: [String: Int] = [:]
        // `cid` nil: in no catalog
        func add(_ items: [Content.Item], _ cid: String?, byMonth: Bool) {
            for item in items {
                // the same file in two sources, or listed by two Lightroom catalogs, is one photo
                let same = twins[item.id] ?? shared[item.id] ?? []
                let key = same.isEmpty ? item.id : min(item.id, same.min()!)
                if let i = at[key] { at[item.id] = i; if let e = item.entry { at[e] = i }; if let cid, !rows[i].catalogs.contains(cid) { rows[i].catalogs.append(cid) }; continue }
                let (sid, k) = Catalog.split(item.id)
                guard var p = cat.photos[sid]?[k], let s = cat.sources[sid] else { continue }
                let source = sourceAt[sid] ?? { sources.append(s); sourceAt[sid] = sources.count - 1; return sources.count - 1 }()
                if listed[item.id] != nil { p = Catalog.withLightroom(p, cat.lightroomEntries(item.id)) }
                // a library's folders are months, not places
                let dir = byMonth ? "" : item.dir
                let folder = folderAt[dir] ?? { folders.append(Self.fold(dir)); folderAt[dir] = folders.count - 1; return folders.count - 1 }()
                var names = Self.fold(item.name)
                if let o = p.orig, o != item.name { names += [10] + Self.fold(o) }
                at[key] = rows.count; at[item.id] = rows.count
                if let e = item.entry { at[e] = rows.count }
                rows.append(Row(n: rows.count, item: item, source: source, photo: p, catalogs: cid.map { [$0] } ?? [], date: p.taken ?? [p.added, p.modified].compactMap { $0 }.min(), fileDate: p.taken == nil, names: names, folder: folder))
            }
        }
        for cid in cat.catalogIds {
            guard let c = cat.content(cid) else { continue }
            add(c.items, cid, byMonth: cat.sources[cid].map { $0.kind == .library || $0.kind == .photos } ?? false)
        }
        // the videos kept in Final Cut libraries: in no catalog, but one may be the only copy
        var seen = Set<String>()
        for (sid, lib, v) in cat.finalCutVideos() {
            guard let s = cat.sourceOrLibrary(sid), seen.insert(Videos.libraryKey(s.machine, s.path + "/" + v.path)).inserted, at[Catalog.id(sid, v.path)] == nil else { continue }
            let id = Catalog.id(sid, v.path), p = Catalog.finalCutPhoto(v)
            let source = sourceAt[sid] ?? { sources.append(s); sourceAt[sid] = sources.count - 1; return sources.count - 1 }()
            // the library and the event are what people know it by
            let dir = s.path + "/" + Marks.parent(v.path)
            let folder = folderAt[dir] ?? { folders.append(Self.fold(dir)); folderAt[dir] = folders.count - 1; return folders.count - 1 }()
            at[id] = rows.count
            rows.append(Row(n: rows.count, item: .init(id: id, entry: nil, dir: dir, name: Catalog.last(v.path), status: .ok, others: [], leaving: false), source: source, photo: p,
                            catalogs: [Catalog.finalcut], date: p.modified, fileDate: true, names: Self.fold(Catalog.last(v.path)), folder: folder, library: s.path + "/" + lib))
        }
        guard loose else { return }
        for (sid, m) in cat.photos {
            guard let s = cat.sources[sid], s.kind == .folder else { continue }
            add(m.keys.filter { cat.isLoose(Catalog.id(sid, $0)) }.map {
                .init(id: Catalog.id(sid, $0), entry: nil, dir: Marks.parent(s.path + "/" + $0), name: Catalog.last($0), status: .ok, others: [], leaving: false)
            }, nil, byMonth: false)
        }
    }
}

extension Catalog {
    /// What stands for the Final Cut libraries where catalogs are chosen in Explore.
    static let finalcut = "finalcut"

    /// The original videos in the Final Cut libraries, listed or added by hand (source, library, file), as `foundView` shows them: not proxies, renders or
    /// other files made by Final Cut. They are in no catalog and not in `photos`: nothing but Explore works on them.
    func finalCutVideos() -> [(String, String, BackupManager.File)] {
        lock.lock(); defer { lock.unlock() }
        var out: [(String, String, BackupManager.File)] = []
        for (s, l) in finalCutFound() {
            for v in l.videos where Self.isFinalCutOriginal(v.path, in: l.path) { out.append((s.id, l.path, v)) }
        }
        return out
    }
    /// <library>/<event>/Original Media/…
    private static func isFinalCutOriginal(_ path: String, in lib: String) -> Bool {
        let parts = path.dropFirst(lib.count + 1).split(separator: "/")
        return parts.count > 2 && parts[1] == "Original Media"
    }

    /// Such a video as a photo of its source, with what the list says of it.
    static func finalCutPhoto(_ v: BackupManager.File) -> Photo {
        var p = Photo(key: v.path)
        p.name = last(v.path); p.type = Media.type(ofExtension: (v.path as NSString).pathExtension); p.video = true
        p.size = v.size; p.mtime = v.mtime; p.modified = Media.local(Date(timeIntervalSince1970: Double(v.mtime)))
        return p
    }

    /// `photo`, and also a video in a Final Cut library: to show it, find it in Finder or copy it.
    func photoOrVideo(_ pid: String) -> (Source, Photo)? {
        if let x = photo(pid) { return x }
        lock.lock(); defer { lock.unlock() }
        let (sid, k) = Self.split(pid)
        guard k.contains(".fcpbundle/"), let s = sourceOrLibrary(sid), let l = (shared[sid]?.found ?? finalCuts[sid].map { [$0.found] })?.first(where: { $0.kind == .finalcut && k.hasPrefix($0.path + "/") }),
              Self.isFinalCutOriginal(k, in: l.path), let v = l.videos.first(where: { $0.path == k }) else { return nil }
        return (s, Self.finalCutPhoto(v))
    }

    /// The index of every photo in a catalog; `loose`: and of those in none (from then on they stay in it). Kept as long as
    /// the catalogs' contents are.
    func explore(loose: Bool = false) -> Explore {
        lock.lock(); defer { lock.unlock() }
        for id in catalogIds { _ = content(id) }        // brings contentStamp up to date
        let loose = loose || exploreCache?.loose == true
        if let x = exploreCache, x.stamp == contentStamp, x.loose == loose, !catalogIds.isEmpty { return x }
        let x = Explore(self, stamp: contentStamp, loose: loose)
        exploreCache = x
        return x
    }
}

extension API {
    /// GET explore: what can be searched. POST explore: `filters` (id → value), `catalogs` ("loose": only those in none), `sort`, `offset`, `limit`, `summary`;
    /// explore/values: what to suggest for a `field`; the others do something with the photos chosen (ExploreActions.swift).
    func exploreRequest(_ method: String, _ what: String, _ body: [String: Any]) throws -> String {
        if method == "GET" {
            return try json(["finalcut": cat.finalCutVideos().count, "filters": Explore.filters.map { ["id": $0.id, "label": $0.label, "hint": $0.hint, "kind": $0.kind, "suggest": $0.suggest as Any] },
                             "sorts": Explore.sorts.map { ["id": $0.id, "label": $0.label] },
                             "details": Explore.details.map { ["id": $0.0, "label": $0.1, "kind": Fields.kind($0.0), "suggest": Explore.suggested.contains($0.0)] },
                             "ops": Dictionary(uniqueKeysWithValues: ["number", "date", "flag", "text"].map { k in (k, Explore.ops(k).map { ["id": $0.0, "label": $0.1] }) })])
        }
        if what == "values" { let x = cat.explore(loose: Self.withLoose(body)); return try json(x.values(body["field"] as? String ?? "", tags: exploreTags(x))) }
        if !what.isEmpty { return try exploreAction(what, body) }
        let offset = max(0, body["offset"] as? Int ?? 0), limit = min(max(1, body["limit"] as? Int ?? 120), 1000)
        let x = cat.explore(loose: Self.withLoose(body)), tags = exploreTags(x), found = try exploreFind(x, body, tags)
        struct Ref: Encodable { var id: String; var name: String; var library: String? }
        struct Hit: Encodable { var photo: ItemView; var place: String; var catalogs: [Ref]; var date: String?; var fileDate: Bool; var tags: [String]; var keywords: [String] }
        struct Page: Encodable { var total: Int; var photos: [Hit]; var summary: Summary? }
        cat.lock.lock(); defer { cat.lock.unlock() }
        return try JSON.string(Page(total: found.count, photos: found.dropFirst(offset).prefix(limit).map { i in
            let r = x.rows[i]
            return Hit(photo: itemView(r.item, others: []), place: Place.label(x.sources[r.source], r.photo), catalogs: r.catalogs.map { Ref(id: $0, name: r.library.map(Lightroom.name) ?? cat.catalogName($0), library: r.library) }, date: r.date, fileDate: r.fileDate,
                       tags: tags[i] ?? [], keywords: r.photo.keywords ?? [])
        }, summary: body["summary"] as? Bool == true ? summary(x, found) : nil))
    }

    /// What was found, in short (for the Assistant): the most common types, years and folders.
    struct Summary: Encodable { struct Count: Encodable { var name: String; var photos: Int }; var bytes: Int64; var types: [Count]; var years: [Count]; var folders: [Count] }
    private func summary(_ x: Explore, _ found: [Int]) -> Summary {
        func top(_ f: (Explore.Row) -> String?) -> [Summary.Count] {
            found.reduce(into: [String: Int]()) { if let k = f(x.rows[$1]) { $0[k, default: 0] += 1 } }.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(25).map { .init(name: $0.key, photos: $0.value) }
        }
        return Summary(bytes: found.reduce(0) { $0 + (x.rows[$1].photo.size ?? 0) }, types: top { Fields.value("type", x.sources[$0.source], $0.photo) ?? "unknown" },
                       years: top { $0.date.map { String($0.prefix(4)) } ?? "unknown" }, folders: top { $0.item.dir })
    }

    /// Whether what is asked needs the photos in no catalog in the index.
    static func withLoose(_ body: [String: Any]) -> Bool { let c = body["catalogs"] as? [String]; return Catalog.all(c) || c?.contains(looseId) == true }

    func exploreTags(_ x: Explore) -> [Int: [String]] { cat.lock.lock(); defer { cat.lock.unlock() }; return x.tags(cat) }

    func exploreFind(_ x: Explore, _ body: [String: Any], _ tags: [Int: [String]]) throws -> [Int] {
        let catalogs = body["catalogs"] as? [String] ?? [], only = catalogs.contains(Self.looseId)
        let found = try x.find(body["filters"] as? [String: Any] ?? [:], catalogs: only ? [Catalog.everything] : catalogs, sort: body["sort"] as? String ?? "newest", tags: tags)
        guard only else { return found }
        // the same photos as the page of Photos in no catalog
        let ids = Set(looseCatalog(fresh: true).content.items.compactMap { x.row($0.id)?.n })
        return found.filter(ids.contains)
    }
}
