import Foundation

// "Photos in no catalog", opened like a catalog: nothing is stored, it is made from what Coverage finds in none, each time it
// is opened. Its folders are "<source>/<folder>": two Macs may have folders of the same path.

final class LooseCatalog {
    let version: Int, report: Coverage.Report, content: Content

    init(_ cat: Catalog, _ report: Coverage.Report) {
        self.report = report; version = cat.version; content = Content()
        for l in report.loose {
            for id in l.folders.flatMap(\.ids) {
                let (sid, k) = Catalog.split(id), up = Marks.parent(k)
                guard let s = cat.sources[sid], let p = cat.photos[sid]?[k] else { continue }
                content.items.append(.init(id: id, entry: nil, dir: up.isEmpty ? sid : sid + "/" + up, name: Catalog.last(k), status: .ok, others: [], leaving: false))
                if p.video == true { content.videos += 1 }
                content.bytes += p.size ?? 0
                if Importer.prepared(s, p) { content.prepared += 1 }
            }
        }
        content.finish(library: true)
    }

    /// The folders in no catalog in `dir` of a source ("" all of it): the fewest that hold its photos, never one with a photo of a catalog.
    func folders(_ cat: Catalog, _ sid: String, _ dir: String) -> [Coverage.Folder] {
        let all = report.loose.first { $0.source == sid }?.folders ?? []
        if dir.isEmpty { return all }
        let inside = all.filter { let d = Marks.ownParent($0.dir) ?? $0.dir; return d == dir || d.hasPrefix(dir + "/") }
        if !inside.isEmpty { return inside }
        // part of a folder that is all in no catalog
        guard var f = all.first(where: { Marks.ownParent($0.dir) == nil && ($0.dir.isEmpty || dir.hasPrefix($0.dir + "/")) }) else { return [] }
        f.dir = dir; f.ids = f.ids.filter { Catalog.split($0).1.hasPrefix(dir + "/") }
        f.namesakes = f.namesakes.filter { $0.dir == dir || $0.dir.hasPrefix(dir + "/") }
        let ps = f.ids.compactMap { cat.photo($0)?.1 }
        f.photos = ps.count; f.bytes = ps.reduce(0) { $0 + ($1.size ?? 0) }; f.videos = ps.filter { $0.video == true }.count
        f.unhashed = ps.filter { $0.video != true && $0.hash == nil }.count
        return ps.isEmpty ? [] : [f]
    }
}

extension API {
    static let looseId = "loose"

    /// Kept while its page is browsed; `fresh`: made again (decisions and groups count too, and `version` doesn't know of them).
    func looseCatalog(fresh: Bool = false) -> LooseCatalog {
        cat.lock.lock(); defer { cat.lock.unlock() }
        if !fresh, let l = looseKept, l.version == cat.version { return l }
        let l = LooseCatalog(cat, coverage())
        looseKept = l
        return l
    }

    func looseRow(_ c: Content) -> CatalogRow {
        CatalogRow(id: Self.looseId, kind: Self.looseId, name: "Photos in no catalog", path: "", place: "", here: true, machine: nil, photos: c.items.count, videos: c.videos, bytes: c.bytes,
                   prepared: c.prepared, read: nil, missing: 0, unlisted: 0, multi: 0, leaving: 0, broken: 0, folders: 0, hidden: false, zip: false)
    }

    /// The name of one of its folders, with the source's instead of its id.
    func looseName(_ dir: String) -> String {
        let (sid, d) = Self.looseSplit(dir), name = cat.sources[sid]?.name ?? sid
        return d.isEmpty ? name : name + "/" + d
    }
    static func looseSplit(_ dir: String) -> (String, String) {
        dir.firstIndex(of: "/").map { (String(dir[..<$0]), String(dir[dir.index(after: $0)...])) } ?? (dir, "")
    }

    /// The folder open in it, and what can be done with it. One that has nothing left gives the nearest above it that has.
    func looseFolder(_ asked: String) throws -> String {
        struct View: Encodable { var dir: String; var source: String; var folder: String; var name: String; var path: String; var place: String; var here: Bool
            var photos: Int; var bytes: Int64; var folders: Int; var namesakes: [Lightroom.Namesake] }
        cat.lock.lock(); defer { cat.lock.unlock() }
        let l = looseCatalog()
        var dir = asked
        while !dir.isEmpty, l.content.total[dir] == nil { dir = Marks.parent(dir) }
        let (sid, d) = Self.looseSplit(dir)
        guard !dir.isEmpty, let s = cat.sources[sid] else { return try json(["dir": ""]) }
        let fs = l.folders(cat, sid, d)
        return try JSON.string(View(dir: dir, source: sid, folder: d, name: looseName(dir), path: d.isEmpty ? s.path : s.path + "/" + d, place: Place.label(s, nil), here: Place.sourceHere(s),
                                    photos: fs.reduce(0) { $0 + $1.photos }, bytes: fs.reduce(0) { $0 + $1.bytes }, folders: fs.count, namesakes: Array(fs.flatMap(\.namesakes).prefix(20))))
    }
}
