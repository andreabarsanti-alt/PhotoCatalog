import Foundation

// The catalog is the data folder (a checkout of the data repository's photocatalog branch), all text:
//   sources.jsonl            where photos come from (folder, Lightroom catalog, Photos library at a path, this
//                            account's system Photos library), and on which Mac, one per line
//   photos/<source id>.jsonl one photo per line, sorted by key
//   decisions.jsonl          one keep/discard decision per line, sorted by photo id
//   groups.jsonl             duplicate groups found by the last search, one per line
//   accepted.jsonl           photos accepted as not duplicates of each other (all kept), one set per line
// A photo's id is "<source id>/<key>": the key is its path relative to the folder (folders), its absolute path
// (Lightroom), its Photos identifier (system Photos library) or its UUID (Photos library at a path). Everything is held in memory while the app runs.
// Every file has one record per line and .gitattributes merges them with `merge=union`: changes made on two Macs
// at the same time keep both sides' lines, and reading keeps one record per id (for decisions the newest).

enum SourceKind: String, Codable { case folder, lightroom, library, photos }

enum KindName {
    static func of(_ k: SourceKind) -> String {
        switch k { case .folder: "folder"; case .lightroom: "Lightroom catalog"; case .library: "Photos library"; case .photos: "Photos" }
    }
}

struct Source: Codable {
    var id: String
    var kind: SourceKind
    var path: String            // folder root, .lrcat file, .photoslibrary bundle, or "" for the system Photos library
    var name: String
    var machine: String?        // the Mac it is on; nil for a folder on an external drive (/Volumes/…)
    var user: String            // account that added it (the Photos library is an account's)
    var added: String
    var imported: String?       // last import finished
    var photos: Int = 0
}

struct Photo: Codable {
    var key: String
    var name: String?           // file name on disk
    var orig: String?           // original file name (Photos)
    var file: String?           // the original inside a Photos library ("originals/9/<UUID>.heic"); none if only in iCloud
    var type: String?           // JPEG, HEIC, CR2, MOV …
    var video: Bool?
    var size: Int64?
    var mtime: Int64?           // file modification (seconds), to notice changed files
    var w: Int?
    var h: Int?
    var taken: String?          // capture date, local time "YYYY-MM-DDTHH:MM:SS"
    var added: String?
    var modified: String?
    var make: String?
    var model: String?
    var lens: String?
    var focal: Double?
    var fnum: Double?
    var iso: Int?
    var exposure: Double?
    var lat: Double?
    var lon: Double?
    var caption: String?
    var keywords: [String]?
    var edited: Bool?
    var favorite: Bool?
    var live: Bool?
    var burst: Bool?
    var rating: Int?            // Lightroom
    var pick: Int?
    var color: String?
    var wb: String?
    var gray: Bool?
    var hash: String?           // perceptual hash, 256 bits (hex)
    var hash8: String?          // perceptual hash, 64 bits (hex), for near matches
    var sent: String?           // folder photo added to this account's Photos library by PhotoCatalog: when (it counts as catalogued)
    var v: Int?                 // Media.detailsVersion of the file's details (folders, Lightroom); none: 1.x or older
}

struct Decision: Codable {
    var id: String
    var action: String          // keep | discard
    var at: String
    var done: String?           // what was done with a discard (moved, added to an album …)
    var by: String? = nil       // "rule" when a rule made it (running a flow again replaces those); nil: by hand
}

/// A saved flow: the list filters and the rules, in order; or a sequence of saved flows (`presets`). Deleting leaves a line marked deleted, so that a Sync
/// with a Mac that still has the preset does not bring it back.
struct Preset: Codable {
    var name: String
    var at: String? = nil
    var steps: [Duplicates.Step] = []
    var signals: [String]? = nil    // the groups it is for: those that share these signals
    var video: Bool? = nil
    var here: Bool? = nil
    var drives: Bool? = nil         // only groups with copies on more than one disk
    var catalogs: Bool? = nil       // only groups in more than one Lightroom catalog or Photos library
    var replace: Bool? = nil        // replace the decisions earlier rules made
    var finish: Bool? = nil         // end with "keep the last one"
    var presets: [String]? = nil    // a sequence: these presets run in this order (its own steps are empty)
    var deleted: Bool? = nil
}

/// Photos the user keeps together for good: a group made only of them is not a duplicate group (hidden in Review,
/// left alone by rules). Undoing leaves a line marked deleted, so that a Sync does not bring it back.
struct Accepted: Codable {
    var photos: [String]            // sorted
    var at: String
    var deleted: Bool? = nil
    var key: String { photos.joined(separator: "\n") }
}

struct Group: Codable {
    var id: Int
    var score: Int
    var signals: [String: Bool]
    var photos: [String]
}

final class Catalog: @unchecked Sendable {
    let root: URL
    let lock = NSRecursiveLock()
    private(set) var sources: [String: Source] = [:]
    private(set) var photos: [String: [String: Photo]] = [:]     // source id → key → photo
    var decisions: [String: Decision] = [:]
    var groups: [Group] = []
    private(set) var presets: [String: Preset] = [:]
    private(set) var accepted: [String: Accepted] = [:]
    private var twinCache: [String: [String]]?

    /// Photo id → the ids of the other photos that are the same file (in other sources). Kept until photos change.
    var twins: [String: [String]] {
        lock.lock(); defer { lock.unlock() }
        if let t = twinCache { return t }
        var byFile: [String: [String]] = [:]
        for (sid, m) in photos { guard let s = sources[sid] else { continue }
            for (k, p) in m { if let f = Place.fileKey(s, p) { byFile[f, default: []].append(Self.id(sid, k)) } } }
        var t: [String: [String]] = [:]
        for ids in byFile.values where ids.count > 1 { for id in ids { t[id] = ids.filter { $0 != id } } }
        twinCache = t
        return t
    }

    init(root: URL) {
        self.root = root
        let attrs = root.appendingPathComponent(".gitattributes")
        if !FileManager.default.fileExists(atPath: attrs.path) {
            try? "# One record per line: keep both sides' lines; the app keeps one record per id.\n*.jsonl merge=union\n".write(to: attrs, atomically: true, encoding: .utf8)
        }
        reload()
    }

    var sourcesFile: URL { root.appendingPathComponent("sources.jsonl") }
    var decisionsFile: URL { root.appendingPathComponent("decisions.jsonl") }
    var groupsFile: URL { root.appendingPathComponent("groups.jsonl") }
    var presetsFile: URL { root.appendingPathComponent("presets.jsonl") }
    var acceptedFile: URL { root.appendingPathComponent("accepted.jsonl") }
    func photosFile(_ id: String) -> URL { root.appendingPathComponent("photos/\(id).jsonl") }

    /// Reads everything from the files (at start and after a Sync brought changes).
    func reload() {
        lock.lock(); defer { lock.unlock() }
        twinCache = nil
        sources = Dictionary(readLines(sourcesFile, Source.self).map { ($0.id, $0) }, uniquingKeysWith: { a, b in (a.imported ?? "") > (b.imported ?? "") ? a : b })
        photos = [:]
        for id in sources.keys {
            var m: [String: Photo] = [:]
            for p in readLines(photosFile(id), Photo.self) { m[p.key] = p }
            photos[id] = m
        }
        decisions = Dictionary(readLines(decisionsFile, Decision.self).map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.at >= b.at ? a : b })
        presets = Dictionary(readLines(presetsFile, Preset.self).map { ($0.name, $0) }, uniquingKeysWith: { a, b in (a.at ?? "") >= (b.at ?? "") ? a : b })
        accepted = Dictionary(readLines(acceptedFile, Accepted.self).map { ($0.key, $0) }, uniquingKeysWith: { a, b in a.at >= b.at ? a : b })
        groups = Array(Dictionary(readLines(groupsFile, Group.self).map { ($0.id, $0) }, uniquingKeysWith: { _, b in b }).values).sorted { $0.id < $1.id }
    }

    /// Rewrites every file from memory (after a merge left two lines for one record). True if anything changed.
    func normalize() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        let files = [sourcesFile, decisionsFile, groupsFile, presetsFile, acceptedFile] + sources.keys.map(photosFile)
        let before = files.map { try? Data(contentsOf: $0) }
        try saveSources(); try saveDecisions(); try saveGroups()
        if !presets.isEmpty { try writeLines(presets.values.sorted { $0.name < $1.name }, to: presetsFile) }
        if !accepted.isEmpty { try saveAccepted() }
        for id in sources.keys { try savePhotos(id) }
        return files.map { try? Data(contentsOf: $0) } != before
    }

    private func readLines<T: Decodable>(_ url: URL, _ t: T.Type) -> [T] {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let d = JSON.decoder
        return s.split(separator: "\n").compactMap { try? d.decode(T.self, from: Data($0.utf8)) }
    }

    private func writeLines<T: Encodable>(_ items: [T], to url: URL) throws {
        let e = JSON.encoder(pretty: false)
        var out = ""
        for i in items { out += String(decoding: try e.encode(i), as: UTF8.self) + "\n" }
        try writeAtomically(out, to: url)
    }

    // MARK: saving

    /// During a long import the photos are written at most this often (seconds): a big source's file is tens of
    /// megabytes, and an interrupted import loses at most this much work.
    static let saveEvery: TimeInterval = 60

    func saveSources() throws {
        lock.lock(); defer { lock.unlock() }
        try writeLines(sources.values.sorted { $0.id < $1.id }, to: sourcesFile)
    }

    func savePhotos(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        let list = (photos[id] ?? [:]).values.sorted { $0.key < $1.key }
        try writeLines(list, to: photosFile(id))
        sources[id]?.photos = list.count
        try saveSources()
    }

    func saveDecisions() throws {
        lock.lock(); defer { lock.unlock() }
        try writeLines(decisions.values.sorted { $0.id < $1.id }, to: decisionsFile)
    }

    func saveGroups() throws {
        lock.lock(); defer { lock.unlock() }
        try writeLines(groups.sorted { $0.id < $1.id }, to: groupsFile)
    }

    func savePreset(_ p: Preset) throws {
        lock.lock(); defer { lock.unlock() }
        presets[p.name] = p
        try writeLines(presets.values.sorted { $0.name < $1.name }, to: presetsFile)
    }

    func saveAccepted() throws {
        lock.lock(); defer { lock.unlock() }
        try writeLines(accepted.values.sorted { $0.key < $1.key }, to: acceptedFile)
    }

    /// Whether these photos were all accepted together as not duplicates.
    func isAccepted(_ ids: [String]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let first = ids.first else { return false }
        return accepted.values.contains { a in a.deleted != true && a.photos.contains(first) && Set(a.photos).isSuperset(of: ids) }
    }

    /// Keeps these photos together for good (`accept` true), or takes back every acceptance that covers them.
    func setAccepted(_ ids: [String], _ accept: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        if accept {
            let a = Accepted(photos: ids.sorted(), at: isoNow())
            accepted[a.key] = a
        } else {
            for (k, a) in accepted where a.deleted != true && Set(a.photos).isSuperset(of: ids) { accepted[k]?.deleted = true; accepted[k]?.at = isoNow() }
        }
        try saveAccepted()
    }

    // MARK: changes

    func addSource(_ s: Source) throws {
        lock.lock(); defer { lock.unlock() }
        sources[s.id] = s
        photos[s.id] = photos[s.id] ?? [:]
        twinCache = nil
        try savePhotos(s.id)
    }

    func updateSource(_ id: String, _ f: (inout Source) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard var s = sources[id] else { return }
        f(&s); sources[id] = s
        try saveSources()
    }

    /// The source's folder or library is now at `path` (moved or copied elsewhere): its photos, decisions and groups
    /// stay as they are (a photo's key is relative to the source), only where they are changes.
    func relocateSource(_ id: String, to path: String, machine: String?, name: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard sources[id] != nil else { return }
        sources[id]!.path = path; sources[id]!.machine = machine; sources[id]!.name = name
        twinCache = nil
        try saveSources()
    }

    /// Removes a source and everything about its photos (the photos themselves are never touched).
    func removeSource(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        sources[id] = nil; photos[id] = nil; twinCache = nil
        try? FileManager.default.removeItem(at: photosFile(id))
        let prefix = id + "/"
        decisions = decisions.filter { !$0.key.hasPrefix(prefix) }
        groups = groups.compactMap { g in
            var g = g; g.photos = g.photos.filter { !$0.hasPrefix(prefix) }
            return g.photos.count >= 2 ? g : nil
        }
        try saveSources(); try saveDecisions(); try saveGroups()
    }

    func setPhotos(_ id: String, _ m: [String: Photo]) {
        lock.lock(); defer { lock.unlock() }
        photos[id] = m
        twinCache = nil
    }

    /// Forgets photos (e.g. files moved away); their decisions and group places go too.
    func forget(_ ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var touched = Set<String>()
        twinCache = nil
        for pid in ids {
            let (s, k) = Self.split(pid)
            if photos[s]?.removeValue(forKey: k) != nil { touched.insert(s) }
            decisions[pid] = nil
        }
        groups = groups.compactMap { g in
            var g = g; g.photos = g.photos.filter { !ids.contains($0) }
            return g.photos.count >= 2 ? g : nil
        }
        for s in touched { try savePhotos(s) }
        try saveDecisions(); try saveGroups()
    }

    static func id(_ source: String, _ key: String) -> String { source + "/" + key }
    static func split(_ pid: String) -> (String, String) {
        guard let i = pid.firstIndex(of: "/") else { return (pid, "") }
        return (String(pid[..<i]), String(pid[pid.index(after: i)...]))
    }

    func photo(_ pid: String) -> (Source, Photo)? {
        lock.lock(); defer { lock.unlock() }
        let (s, k) = Self.split(pid)
        guard let src = sources[s], let p = photos[s]?[k] else { return nil }
        return (src, p)
    }

    /// Marks folder photos as added to Photos, in memory; `save` writes their sources' files.
    func markSent(_ ids: [String], _ when: String, save: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        for pid in ids { let (s, k) = Self.split(pid); if photos[s]?[k] != nil { photos[s]![k]!.sent = when } }
        if save { for s in Set(ids.map { Self.split($0).0 }) { try savePhotos(s) } }
    }

    /// Every photo, as (id, source, photo).
    func all() -> [(String, Source, Photo)] {
        lock.lock(); defer { lock.unlock() }
        var out: [(String, Source, Photo)] = []
        for (sid, m) in photos { guard let s = sources[sid] else { continue }
            for (k, p) in m { out.append((Self.id(sid, k), s, p)) } }
        return out
    }
}

// MARK: - Where a photo is

enum Place {
    /// The file of a photo (nil for the system Photos library, or a library photo kept only in iCloud).
    static func file(_ s: Source, _ p: Photo) -> String? {
        switch s.kind {
        case .folder: return (s.path as NSString).appendingPathComponent(p.key)
        case .lightroom: return p.key
        case .library: return p.file.map { (s.path as NSString).appendingPathComponent($0) }
        case .photos: return nil
        }
    }

    /// The external drive a path is on ("/Volumes/NAME/…" → NAME).
    static func volume(_ path: String) -> String? {
        let c = path.split(separator: "/", omittingEmptySubsequences: true)
        return c.count >= 2 && c[0] == "Volumes" ? String(c[1]) : nil
    }

    /// The Mac a new source at this path belongs to: none for an external drive.
    static func machine(for path: String) -> String? { volume(path) == nil ? Machine.name : nil }

    /// Where it is, for people: "this Mac", "MacBook (another Mac)", "drive PHOTOS".
    static func label(_ s: Source, _ p: Photo?) -> String {
        if let f = p.flatMap({ file(s, $0) }) ?? (s.kind == .folder || s.kind == .library ? s.path : nil), let v = volume(f) { return "drive \(v)" }
        guard let m = s.machine else { return "a drive" }
        if m != Machine.name { return m }
        if s.kind == .photos, s.user != Machine.user { return "this Mac (\(s.user))" }
        return "this Mac"
    }

    /// The file a photo is, to see when two sources hold the same file: a folder and a Lightroom catalog that
    /// imported it in place, two Lightroom catalogs, or folders inside one another. nil for Photos libraries (they
    /// keep their own copies). Paths are compared as macOS does (any case, any Unicode form); a path not on a drive
    /// belongs to its Mac.
    static func fileKey(_ s: Source, _ p: Photo) -> String? {
        guard s.kind == .folder || s.kind == .lightroom, let f = file(s, p) else { return nil }
        let std = (f as NSString).standardizingPath
        let path = std.precomposedStringWithCanonicalMapping.lowercased()
        return volume(std) != nil ? path : "\(s.machine ?? "?"):\(path)"
    }

    /// The disk a photo is stored on, to tell copies on different disks apart: "drive NAME" for an external
    /// drive, else the Mac it is on (its own disk). Does not need the disk to be connected.
    static func disk(_ s: Source, _ p: Photo) -> String {
        if let f = file(s, p) ?? (s.kind == .folder || s.kind == .library ? s.path : nil), let v = volume(f) { return "drive \(v)" }
        return "mac \(s.machine ?? "?")"
    }

    /// Whether this Mac can reach it now (its Mac, or its drive connected), and the file exists.
    static func here(_ s: Source, _ p: Photo) -> Bool {
        if s.kind == .photos { return s.machine == Machine.name && s.user == Machine.user }
        if s.kind == .library { return sourceHere(s) }        // its photos are in the library even when only in iCloud
        guard let f = file(s, p) else { return false }
        if volume(f) == nil && s.machine != Machine.name { return false }
        return FileManager.default.fileExists(atPath: f)
    }

    /// Whether the photo is supposed to be on this Mac (not another Mac, not a drive).
    static func onThisMac(_ s: Source, _ p: Photo) -> Bool {
        if s.kind == .photos { return s.machine == Machine.name && s.user == Machine.user }
        if s.kind == .library { return volume(s.path) == nil && s.machine == Machine.name }
        guard let f = file(s, p) else { return false }
        return volume(f) == nil && s.machine == Machine.name
    }

    /// Whether the source itself can be read from here now (to import it).
    static func sourceHere(_ s: Source) -> Bool {
        if s.kind == .photos { return s.machine == Machine.name && s.user == Machine.user }
        if volume(s.path) == nil && s.machine != Machine.name { return false }
        return FileManager.default.fileExists(atPath: s.path)
    }
}
