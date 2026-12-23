import Foundation

// PhotoCatalog's own tags, given in Explore. They are kept here (tags.jsonl), never written in the photos or in their catalogs,
// so any photo can have them: on a drive not connected, in Photos, missing from Lightroom.

/// The tags of a photo. Without tags it is kept as an empty line, so that a Sync does not bring them back.
struct Tagged: Codable {
    var id: String
    var tags: [String]
    var at: String              // the newest wins after a Sync

    /// `a` and what `b` adds to it, any case being the same tag.
    static func join(_ a: [String], _ b: [String]) -> [String] {
        var out = a, have = Set(a.map { $0.lowercased() })
        for t in b where have.insert(t.lowercased()).inserted { out.append(t) }
        return out.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

extension Catalog {
    /// The ids that are this very photo: the file in other folder sources, and the Lightroom entries that list it.
    private func same(_ pid: String) -> [String] {
        let files = [pid] + (twins[pid] ?? []) + (lightroom.entry[pid] ?? [])
        return files + files.flatMap { lightroom.folder[$0] ?? [] } + (sharedEntries[pid] ?? [])
    }

    func tags(of pid: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return tags.isEmpty ? [] : same(pid).reduce(into: []) { if let t = tags[$1]?.tags, !t.isEmpty { $0 = Tagged.join($0, t) } }
    }

    /// Gives these photos tags, or takes them away. Returns how many photos changed.
    func setTags(_ ids: [String], add: [String] = [], remove: [String] = []) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        // written as it is already, when only the case differs
        let known = Dictionary(tags.values.flatMap(\.tags).map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        let add = add.map { known[$0.lowercased()] ?? $0 }, gone = Set(remove.map { $0.lowercased() })
        var all = tags, n = 0
        let now = isoNow()
        for id in ids {
            var changed = false
            if !add.isEmpty {
                let was = tags(of: id)
                if Tagged.join(was, add).count > was.count { all[id] = Tagged(id: id, tags: Tagged.join(all[id]?.tags ?? [], add), at: now); changed = true }
            }
            if !gone.isEmpty {
                for i in Set(same(id)) {
                    guard let t = all[i]?.tags, t.contains(where: { gone.contains($0.lowercased()) }) else { continue }
                    all[i] = Tagged(id: i, tags: t.filter { !gone.contains($0.lowercased()) }, at: now); changed = true
                }
            }
            if changed { n += 1 }
        }
        if n > 0 { tags = all; try saveTags() }
        return n
    }

    /// A keyword PhotoCatalog gave to entries of a Lightroom catalog: known here without reading the catalog again.
    func addKeyword(_ sid: String, _ keys: [String], _ name: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard var m = photos[sid] else { return }
        for k in keys { if let p = m[k], !(p.keywords ?? []).contains(where: { $0.lowercased() == name.lowercased() }) { m[k]!.keywords = (p.keywords ?? []) + [name] } }
        setPhotos(sid, m); try savePhotos(sid)
    }
}
