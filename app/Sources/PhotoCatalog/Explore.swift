import Foundation

// The Explore tab: finding photos in all the catalogs. `Explore` is an index of every photo in a catalog, each once, made
// from the catalogs' contents and kept until they change. What can be searched is `Explore.filters`: the page draws them from
// that list, so a new one is one entry there (and, for a new `kind`, how the page draws it: `XFILTER` in app.js).

final class Explore: @unchecked Sendable {
    struct Row {
        var item: Content.Item
        var photo: Photo            // with what Lightroom knows of it
        var catalogs: [String]
        var date: String?           // when it was taken; if not known, the file's oldest date (`fileDate`)
        var fileDate: Bool
        var names: [UInt8]          // to search in: file name and original name, folded
        var folder: Int             // in `folders`
    }
    private(set) var rows: [Row] = []
    private(set) var folders: [[UInt8]] = [[]]
    let stamp: String

    // MARK: filters

    typealias Test = (Row, Explore) -> Bool
    struct Filter {
        var id: String, label: String, hint: String
        var kind: String                            // how the page asks for it: "text" (a string), "date" ({from, to})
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
    ]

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

    /// The rows that pass every filter (`values`: filter id → what was typed) and are in one of these catalogs (none: any).
    func find(_ values: [String: Any], catalogs: [String], sort: String) throws -> [Int] {
        var tests = try Self.filters.compactMap { f in try values[f.id].flatMap(f.make) }
        if !catalogs.isEmpty { let s = Set(catalogs); tests.append { r, _ in r.catalogs.contains(where: s.contains) } }
        let o = order(sort)
        if tests.isEmpty { return o }
        return Catalog.inParts(o.count) { part in o[part].filter { i in tests.allSatisfy { $0(self.rows[i], self) } } }.flatMap { $0 }
    }

    // MARK: index

    init(_ cat: Catalog, stamp: String) {
        self.stamp = stamp
        let twins = cat.twins, shared = cat.sharedEntries, listed = cat.lightroom.folder
        var at: [String: Int] = [:], folderAt: [String: Int] = ["": 0]
        for cid in cat.catalogIds {
            guard let c = cat.content(cid) else { continue }
            let byMonth = cat.sources[cid].map { $0.kind == .library || $0.kind == .photos } ?? false
            for item in c.items {
                // the same file in two sources, or listed by two Lightroom catalogs, is one photo
                let same = twins[item.id] ?? shared[item.id] ?? []
                let key = same.isEmpty ? item.id : min(item.id, same.min()!)
                if let i = at[key] { if !rows[i].catalogs.contains(cid) { rows[i].catalogs.append(cid) }; continue }
                let (sid, k) = Catalog.split(item.id)
                guard var p = cat.photos[sid]?[k] else { continue }
                if listed[item.id] != nil { p = Catalog.withLightroom(p, cat.lightroomEntries(item.id)) }
                // a library's folders are months, not places
                let dir = byMonth ? "" : item.dir
                let folder = folderAt[dir] ?? { folders.append(Self.fold(dir)); folderAt[dir] = folders.count - 1; return folders.count - 1 }()
                var names = Self.fold(item.name)
                if let o = p.orig, o != item.name { names += [10] + Self.fold(o) }
                at[key] = rows.count
                rows.append(Row(item: item, photo: p, catalogs: [cid], date: p.taken ?? [p.added, p.modified].compactMap { $0 }.min(), fileDate: p.taken == nil, names: names, folder: folder))
            }
        }
    }
}

extension Catalog {
    /// The index of every photo in a catalog. Kept as long as the catalogs' contents are.
    func explore() -> Explore {
        lock.lock(); defer { lock.unlock() }
        for id in catalogIds { _ = content(id) }        // brings contentStamp up to date
        if let x = exploreCache, x.stamp == contentStamp, !catalogIds.isEmpty { return x }
        let x = Explore(self, stamp: contentStamp)
        exploreCache = x
        return x
    }
}

extension API {
    /// GET explore: what can be searched. POST explore: `filters` (id → value), `catalogs`, `sort`, `offset`, `limit`.
    func exploreRequest(_ method: String, _ body: [String: Any]) throws -> String {
        if method == "GET" {
            return try json(["filters": Explore.filters.map { ["id": $0.id, "label": $0.label, "hint": $0.hint, "kind": $0.kind] },
                             "sorts": Explore.sorts.map { ["id": $0.id, "label": $0.label] }])
        }
        let offset = max(0, body["offset"] as? Int ?? 0), limit = min(max(1, body["limit"] as? Int ?? 120), 1000)
        let x = cat.explore()
        let found = try x.find(body["filters"] as? [String: Any] ?? [:], catalogs: body["catalogs"] as? [String] ?? [], sort: body["sort"] as? String ?? "newest")
        struct Ref: Encodable { var id: String; var name: String }
        struct Hit: Encodable { var photo: ItemView; var catalogs: [Ref]; var date: String?; var fileDate: Bool }
        struct Page: Encodable { var total: Int; var photos: [Hit] }
        cat.lock.lock(); defer { cat.lock.unlock() }
        return try JSON.string(Page(total: found.count, photos: found.dropFirst(offset).prefix(limit).map { i in
            let r = x.rows[i]
            return Hit(photo: itemView(r.item, others: []), catalogs: r.catalogs.map { Ref(id: $0, name: cat.catalogName($0)) }, date: r.date, fileDate: r.fileDate)
        }))
    }
}
