import Foundation

// The catalog is the data folder (a checkout of the data repository's photocatalog branch), all text:
//   sources.jsonl            where photos come from (folder, Lightroom catalog, Photos library at a path, this
//                            account's system Photos library), and on which Mac, one per line
//   photos/<source id>.jsonl one photo per line, sorted by key; for a Lightroom catalog, the files it lists (an index:
//                            they are not photos of their own, the folder sources hold them, matched by path)
//   catalogs.jsonl           the local catalogs (folders put together here), one per line (Catalogs.swift)
//   finalcut.jsonl           the Final Cut libraries added by hand, one per line (FinalCutAdded.swift)
//   searches.jsonl           the last Find duplicates: when, by what, on which catalogs
//   decisions.jsonl          one keep/discard decision per line, sorted by photo id
//   tags.jsonl               the tags given in Explore, one photo per line, sorted by photo id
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
    var path: String            // folder root, .lrcat file (or a .zip with one), .photoslibrary bundle, or "" for the system Photos library
    var name: String
    var machine: String?        // the Mac it is on; nil for a folder on an external drive (/Volumes/…)
    var user: String            // account that added it (the Photos library is an account's)
    var added: String
    var imported: String?       // last import finished
    var photos: Int = 0
    var roots: [String]? = nil  // Lightroom: the catalog's root folders (absolute paths)
    // a folder Backup Manager keeps (a drive or a Mac folder): Shared.swift
    var bm: String? = nil           // its id there; its files are listed there, not here
    var excluded: [String]? = nil   // folders left out (relative; "": all of it)
    var useCopy: Bool? = nil        // a backup copy the user wants here too (copies are left out)
    var changed: String? = nil      // when the user last changed these choices (the newest wins after a Sync)
    var copies: [LightroomCopy]? = nil  // folder: its subfolders that are copies of a folder a Lightroom catalog lists
    var library: String? = nil      // Lightroom: made here from this Photos library (its source), whose originals it lists
    var out: String? = nil          // library: retired, all its photos were copied or moved to this folder (LibraryOut.swift)
    var hidden: Bool? = nil         // a catalog left out of everything but its own page (`changed` is set with it)

    /// A zipped Lightroom catalog: only read, never written; hidden when it is added.
    var isZip: Bool { kind == .lightroom && Lightroom.isZip(path) }
}

/// A folder's subfolder (`dir`, relative; "" for the folder itself) holding a copy of the files a Lightroom catalog
/// lists at another place (`path`, absolute): its photos count as catalogued by a copy.
struct LightroomCopy: Codable, Equatable { var dir: String; var catalog: String; var path: String }

/// A photo's record. Hundreds of thousands are only listed (name, size, date): the rest is in `Details`, shared between
/// copies until one changes. In the files both are one flat record.
struct Photo: Codable {
    var key: String
    var name: String?  // file name on disk
    var type: String?  // JPEG, HEIC, CR2, MOV …
    var video: Bool?
    var size: Int64?
    var mtime: Int64?  // file modification (seconds), to notice changed files
    var hash: String?  // perceptual hash, 256 bits (hex)
    var hash8: String?  // perceptual hash, 64 bits (hex), for near matches
    var sent: String?  // folder photo added to this account's Photos library by PhotoCatalog: when (it counts as catalogued)
    var v: Int?  // Media.detailsVersion of the file's details (folders, Lightroom); none: 1.x or older
    var tried: Bool?  // folder photo whose fingerprints could not be made (not tried again until the file changes)
    private var d: Details?

    init(key: String) { self.key = key }

    private struct Values: Codable {
        var orig: String?  // original file name (Photos)
        var file: String?  // the original inside a Photos library ("originals/9/<UUID>.heic"); none if only in iCloud
        var w: Int?
        var h: Int?
        var taken: String?  // capture date, local time "YYYY-MM-DDTHH:MM:SS"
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
        var rating: Int?  // Lightroom
        var pick: Int?
        var color: String?
        var wb: String?
        var gray: Bool?
        var marked: String?  // Lightroom index: a discard PhotoCatalog moved away and marked in the catalog (how)
        var leaving: String?  // Lightroom entry or library photo: when it was put with those to take out of its catalog
        var went: String?  // library photo: its place outside the library (written before it is there)
        var moved: String?  // library photo: when it was there, and the Lightroom catalog pointed to it
        var lightroom: [String]?  // the Lightroom catalogs that list this folder photo (Catalog.photo)
        var catalogs: [String]?  // the names of the catalogs it is in (Catalog.photo)
        var tags: [String]?  // PhotoCatalog's own (Catalog.photo; kept in tags.jsonl)
    }
    private final class Details { var x: Values; init(_ x: Values) { self.x = x } }
    private subscript<T>(_ k: WritableKeyPath<Values, T?>) -> T? {
        get { d?.x[keyPath: k] ?? nil }
        set {
            if d == nil { if newValue == nil { return }; d = Details(Values()) } else if !isKnownUniquelyReferenced(&d) { d = Details(d!.x) }
            d!.x[keyPath: k] = newValue
        }
    }
    var orig: String? { get { self[\.orig] } set { self[\.orig] = newValue } }
    var file: String? { get { self[\.file] } set { self[\.file] = newValue } }
    var w: Int? { get { self[\.w] } set { self[\.w] = newValue } }
    var h: Int? { get { self[\.h] } set { self[\.h] = newValue } }
    var taken: String? { get { self[\.taken] } set { self[\.taken] = newValue } }
    var added: String? { get { self[\.added] } set { self[\.added] = newValue } }
    /// The file's date when nothing else is stored.
    var modified: String? { get { self[\.modified] ?? mtime.map { Media.local(Date(timeIntervalSince1970: TimeInterval($0))) } } set { self[\.modified] = newValue } }
    var make: String? { get { self[\.make] } set { self[\.make] = newValue } }
    var model: String? { get { self[\.model] } set { self[\.model] = newValue } }
    var lens: String? { get { self[\.lens] } set { self[\.lens] = newValue } }
    var focal: Double? { get { self[\.focal] } set { self[\.focal] = newValue } }
    var fnum: Double? { get { self[\.fnum] } set { self[\.fnum] = newValue } }
    var iso: Int? { get { self[\.iso] } set { self[\.iso] = newValue } }
    var exposure: Double? { get { self[\.exposure] } set { self[\.exposure] = newValue } }
    var lat: Double? { get { self[\.lat] } set { self[\.lat] = newValue } }
    var lon: Double? { get { self[\.lon] } set { self[\.lon] = newValue } }
    var caption: String? { get { self[\.caption] } set { self[\.caption] = newValue } }
    var keywords: [String]? { get { self[\.keywords] } set { self[\.keywords] = newValue } }
    var edited: Bool? { get { self[\.edited] } set { self[\.edited] = newValue } }
    var favorite: Bool? { get { self[\.favorite] } set { self[\.favorite] = newValue } }
    var live: Bool? { get { self[\.live] } set { self[\.live] = newValue } }
    var burst: Bool? { get { self[\.burst] } set { self[\.burst] = newValue } }
    var rating: Int? { get { self[\.rating] } set { self[\.rating] = newValue } }
    var pick: Int? { get { self[\.pick] } set { self[\.pick] = newValue } }
    var color: String? { get { self[\.color] } set { self[\.color] = newValue } }
    var wb: String? { get { self[\.wb] } set { self[\.wb] = newValue } }
    var gray: Bool? { get { self[\.gray] } set { self[\.gray] = newValue } }
    var marked: String? { get { self[\.marked] } set { self[\.marked] = newValue } }
    var lightroom: [String]? { get { self[\.lightroom] } set { self[\.lightroom] = newValue } }

    var went: String? { get { self[\.went] } set { self[\.went] = newValue } }
    var moved: String? { get { self[\.moved] } set { self[\.moved] = newValue } }
    var leaving: String? { get { self[\.leaving] } set { self[\.leaving] = newValue } }
    var catalogs: [String]? { get { self[\.catalogs] } set { self[\.catalogs] = newValue } }

    var tags: [String]? { get { self[\.tags] } set { self[\.tags] = newValue } }

    private enum CodingKeys: String, CodingKey { case key, name, type, video, size, mtime, hash, hash8, sent, v, tried }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        type = try c.decodeIfPresent(String.self, forKey: .type)
        video = try c.decodeIfPresent(Bool.self, forKey: .video)
        size = try c.decodeIfPresent(Int64.self, forKey: .size)
        mtime = try c.decodeIfPresent(Int64.self, forKey: .mtime)
        hash = try c.decodeIfPresent(String.self, forKey: .hash)
        hash8 = try c.decodeIfPresent(String.self, forKey: .hash8)
        sent = try c.decodeIfPresent(String.self, forKey: .sent)
        v = try c.decodeIfPresent(Int.self, forKey: .v)
        tried = try c.decodeIfPresent(Bool.self, forKey: .tried)
        d = Details(try Values(from: decoder))
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(video, forKey: .video)
        try c.encodeIfPresent(size, forKey: .size)
        try c.encodeIfPresent(mtime, forKey: .mtime)
        try c.encodeIfPresent(hash, forKey: .hash)
        try c.encodeIfPresent(hash8, forKey: .hash8)
        try c.encodeIfPresent(sent, forKey: .sent)
        try c.encodeIfPresent(v, forKey: .v)
        try c.encodeIfPresent(tried, forKey: .tried)
        try d?.x.encode(to: encoder)
    }
}

struct Decision: Codable {
    var id: String
    var action: String          // keep | discard
    var at: String
    var done: String?           // what was done with a discard (moved, added to an album …)
    var by: String? = nil       // "rule" when a rule made it (running a flow again replaces those); nil: by hand
    var loose: Bool? = nil      // made on a photo in no catalog (Look in: All photos): Clean acts on it all the same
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
    var match: Int? = nil       // photos whose picture (pHash) another photo of the group has; none: an older search
}

final class Catalog: @unchecked Sendable {
    let root: URL
    let lock = NSRecursiveLock()
    var sources: [String: Source] = [:]
    private(set) var photos: [String: [String: Photo]] = [:]     // source id → key → photo
    // folders Backup Manager keeps (Shared.swift): what is stored here about their photos and matches no listed file now
    // (left out, on a list not read yet, or changed), kept as it is
    var spare: [String: [String: Photo]] = [:]
    var shared: [String: SharedFolder] = [:]                      // source id → what its list says
    var waiting = WaitingPaths()                                  // changes Backup Manager was not told yet
    var decisions: [String: Decision] = [:]
    var groups: [Group] = [] { didSet { groupedCache = nil } }
    var groupedCache: Set<String>?
    private(set) var presets: [String: Preset] = [:]
    private(set) var accepted: [String: Accepted] = [:]
    // Catalogs.swift
    var catalogs: [String: LocalCatalog] = [:]
    var search: Search?
    private(set) var finalCuts: [String: AddedLibrary] = [:]     // FinalCutAdded.swift
    /// Changes whenever photos or catalogs do.
    private(set) var version = 0
    var marksCache: [String: [(String, Marks)]] = [:], dirCache: [String: [String: [String]]] = [:]
    var contentCache: [String: Content] = [:], contentStamp = ""
    var tags: [String: Tagged] = [:] { didSet { tagStamp += 1 } }  // Tags.swift
    private(set) var tagStamp = 0
    var exploreCache: Explore?                                    // Explore.swift
    private var sharedCache: [String: [String]]?
    /// Lightroom entry → the entries of other catalogs (not the hidden ones) that are the same file.
    var sharedEntries: [String: [String]] { lock.lock(); defer { lock.unlock() }; if sharedCache == nil { index() }; return sharedCache! }
    private var twinCache: [String: [String]]?
    private var lrCache: (folder: [String: [String]], entry: [String: [String]], hidden: [String: [String]])?

    /// Photo id → the ids of the other photos that are the same file (folders inside one another). Lightroom
    /// catalogs are not photos: see `lightroom`. Kept until photos change.
    var twins: [String: [String]] {
        lock.lock(); defer { lock.unlock() }
        if let t = twinCache { return t }
        index()
        return twinCache!
    }

    /// Folder photo id (or a Photos library's, when a catalog lists its originals) → the Lightroom entries (ids) that are its file: `folder` those of the catalogs shown, `hidden` those of
    /// the hidden ones. `entry`: the other way round, for every catalog (one opened while hidden must find its files).
    var lightroom: (folder: [String: [String]], entry: [String: [String]], hidden: [String: [String]]) {
        lock.lock(); defer { lock.unlock() }
        if let l = lrCache { return l }
        index()
        return lrCache!
    }

    /// The only photos that can be the same file: those of folder sources inside one another, and those Lightroom lists.
    /// The folders (as `Place.fileKey` writes them) of the Lightroom entries whose photo was not moved away and marked.
    private var lrDirs: Set<String>?
    /// Whether a Lightroom catalog (not hidden) lists a photo inside this folder source. Asked of many folders: the entries are gone through once.
    func hasLightroomInside(_ s: Source) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let k = Place.fileKey(s, Photo(key: "x")) else { return false }
        if lrDirs == nil { index() }
        let prefix = String(k.dropLast(1))
        return lrDirs!.contains { ($0 + "/").hasPrefix(prefix) }
    }

    private func index() {
        // folder source → its place as `Place.fileKey` writes it, up to the photo's key
        var base: [String: String] = [:]
        for s in sources.values where s.kind == .folder { if let k = Place.fileKey(s, Photo(key: "x")) { base[s.id] = String(k.dropLast()) } }
        var lrByFile: [String: [String]] = [:]
        let away = Set(sources.values.filter { $0.hidden == true }.map(\.id))
        func shown(_ e: String) -> Bool { away.isEmpty || !away.contains(Self.split(e).0) }
        var dirs = Set<String>()
        for s in sources.values where s.kind == .lightroom {
            let list = Array((photos[s.id] ?? [:]).values)
            for (part, d) in Self.inParts(list.count, { r in
                var d = Set<String>()
                return (list[r].map { p in
                    let f = Place.fileKey(s, p)
                    if p.marked == nil, let f, let cut = f.utf8.lastIndex(of: 47) { d.insert(String(f[..<cut])) }
                    return (f, Self.id(s.id, p.key))
                }, d)
            }) {
                for (f, id) in part { if let f { lrByFile[f, default: []].append(id) } }
                if s.hidden != true { dirs.formUnion(d) }
            }
        }
        var both: [String: [String]] = [:]
        for ids in lrByFile.values where ids.count > 1 { for id in ids { both[id] = ids.filter { $0 != id && shown($0) } } }
        sharedCache = both
        // the photos of a source inside `under` (nil: all), with their files
        func files(_ sid: String, under: String?) -> [(String, String)] {
            let b = base[sid]!, keys = Array((photos[sid] ?? [:]).keys)
            let listed = lrByFile
            return Self.inParts(keys.count) { r in
                keys[r].compactMap { k -> (String, String)? in
                    let f = b + k.precomposedStringWithCanonicalMapping.lowercased()
                    if let under { return f.hasPrefix(under) ? (f, Self.id(sid, k)) : nil }
                    return listed[f] != nil ? (f, Self.id(sid, k)) : nil
                }
            }.flatMap { $0 }
        }
        var t: [String: [String]] = [:], folder: [String: [String]] = [:], entry: [String: [String]] = [:], hidden: [String: [String]] = [:]
        // sources inside another one
        var pairs: [String: Set<String>] = [:]      // file → photo ids
        for (inner, b) in base {
            let outer = base.filter { $0.key != inner && b.hasPrefix($0.value) }
            guard !outer.isEmpty else { continue }
            for sid in [inner] + outer.keys { for (f, id) in files(sid, under: b) { pairs[f, default: []].insert(id) } }
        }
        for ids in pairs.values where ids.count > 1 { for id in ids { t[id] = ids.filter { $0 != id }.sorted() } }
        if !lrByFile.isEmpty {
            for sid in base.keys { for (f, id) in files(sid, under: nil) {
                let es = lrByFile[f]!, seen = es.filter(shown)
                if !seen.isEmpty { folder[id] = seen }
                if seen.count < es.count { hidden[id] = es.filter { !shown($0) } }
                for e in es { entry[e, default: []].append(id) }
            } }
        }
        // a Lightroom catalog can list the originals inside a Photos library: known by their name, the photo's key (also once they are only in iCloud)
        for s in sources.values where s.kind == .library && !lrByFile.isEmpty {
            var asFolder = s; asFolder.kind = .folder
            guard let k = Place.fileKey(asFolder, Photo(key: "originals/x")) else { continue }
            let prefix = String(k.dropLast()), mine = photos[s.id] ?? [:]
            for (f, es) in lrByFile where f.hasPrefix(prefix) {
                let key = ((f as NSString).lastPathComponent as NSString).deletingPathExtension.uppercased()
                guard mine[key] != nil else { continue }
                let id = Self.id(s.id, key), seen = es.filter(shown)
                if !seen.isEmpty { folder[id] = seen }
                if seen.count < es.count { hidden[id] = es.filter { !shown($0) } }
                for e in es { entry[e, default: []].append(id) }
            }
        }
        twinCache = t; lrCache = (folder, entry, hidden); lrDirs = dirs
    }

    var namesakeCache: [String: [Lightroom.Namesake]]?
    private func invalidate() { twinCache = nil; lrCache = nil; lrDirs = nil; sharedCache = nil; namesakeCache = nil; version += 1 }

    init(root: URL) {
        self.root = root
        let attrs = root.appendingPathComponent(".gitattributes")
        if !FileManager.default.fileExists(atPath: attrs.path) {
            try? "# One record per line: keep both sides' lines; the app keeps one record per id.\n*.jsonl merge=union\n".write(to: attrs, atomically: true, encoding: .utf8)
        }
        waiting = WaitingPaths.load(root)
        reload()
    }

    var sourcesFile: URL { root.appendingPathComponent("sources.jsonl") }
    var decisionsFile: URL { root.appendingPathComponent("decisions.jsonl") }
    var groupsFile: URL { root.appendingPathComponent("groups.jsonl") }
    var presetsFile: URL { root.appendingPathComponent("presets.jsonl") }
    var acceptedFile: URL { root.appendingPathComponent("accepted.jsonl") }
    var catalogsFile: URL { root.appendingPathComponent("catalogs.jsonl") }
    var searchesFile: URL { root.appendingPathComponent("searches.jsonl") }
    var finalCutFile: URL { root.appendingPathComponent("finalcut.jsonl") }
    var tagsFile: URL { root.appendingPathComponent("tags.jsonl") }
    func photosFile(_ id: String) -> URL { root.appendingPathComponent("photos/\(id).jsonl") }

    /// Reads everything from the files (at start and after a Sync brought changes).
    func reload() {
        lock.lock(); defer { lock.unlock() }
        invalidate()
        sources = Dictionary(readLines(sourcesFile, Source.self).map { ($0.id, $0) },
                             uniquingKeysWith: { a, b in (a.changed ?? "", a.imported ?? "") > (b.changed ?? "", b.imported ?? "") ? a : b })
        photos = [:]; spare = [:]; shared = [:]
        for (id, s) in sources {
            var m: [String: Photo] = [:]
            for f in photosFiles(id) { for p in readLines(f, Photo.self) { m[p.key] = p } }
            if s.bm != nil { spare[id] = m; photos[id] = [:] } else { photos[id] = m }
        }
        decisions = Dictionary(readLines(decisionsFile, Decision.self).map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.at >= b.at ? a : b })
        tags = Dictionary(readLines(tagsFile, Tagged.self).map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.at >= b.at ? a : b })
        presets = Dictionary(readLines(presetsFile, Preset.self).map { ($0.name, $0) }, uniquingKeysWith: { a, b in (a.at ?? "") >= (b.at ?? "") ? a : b })
        accepted = Dictionary(readLines(acceptedFile, Accepted.self).map { ($0.key, $0) }, uniquingKeysWith: { a, b in a.at >= b.at ? a : b })
        catalogs = Dictionary(readLines(catalogsFile, LocalCatalog.self).map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.changed >= b.changed ? a : b })
        finalCuts = Dictionary(readLines(finalCutFile, AddedLibrary.self).map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.at >= b.at ? a : b })
        marksCache = [:]; dirCache = [:]
        search = readLines(searchesFile, Search.self).max { $0.at < $1.at }
        groups = Array(Dictionary(readLines(groupsFile, Group.self).map { ($0.id, $0) }, uniquingKeysWith: { _, b in b }).values).sorted { $0.id < $1.id }
    }

    /// Rewrites every file from memory (after a merge left two lines for one record). True if anything changed.
    func normalize() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        func now() -> [URL: Data] {
            let files = [sourcesFile, decisionsFile, groupsFile, presetsFile, acceptedFile, catalogsFile, searchesFile, tagsFile, finalCutFile] + sources.keys.flatMap(photosFiles)
            return Dictionary(files.compactMap { f in (try? Data(contentsOf: f)).map { (f, $0) } }, uniquingKeysWith: { a, _ in a })
        }
        let before = now()
        try saveSources(); try saveDecisions(); try saveGroups()
        if !presets.isEmpty { try writeLines(presets.values.sorted { $0.name < $1.name }, to: presetsFile) }
        if !accepted.isEmpty { try saveAccepted() }
        if !catalogs.isEmpty { try saveCatalogs() }
        if !tags.isEmpty { try saveTags() }
        if !finalCuts.isEmpty { try saveFinalCuts() }
        if let search { try saveSearch(search) }
        for id in sources.keys { try savePhotos(id) }
        return now() != before
    }

    private func readLines<T: Decodable>(_ url: URL, _ t: T.Type) -> [T] {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lines = s.split(separator: "\n")
        return Self.inParts(lines.count) { r in let d = JSON.decoder; return lines[r].compactMap { try? d.decode(T.self, from: Data($0.utf8)) } }.flatMap { $0 }
    }

    /// Work on 0..<n in pieces, in parallel; the results in order.
    static func inParts<R>(_ n: Int, _ work: (Range<Int>) -> R) -> [R] {
        let size = 4000, parts = (n + size - 1) / size
        var out = [R?](repeating: nil, count: parts)
        let l = NSLock()
        DispatchQueue.concurrentPerform(iterations: parts) { i in
            let r = autoreleasepool { work((i * size)..<min(n, (i + 1) * size)) }
            l.lock(); out[i] = r; l.unlock()
        }
        return out.compactMap { $0 }
    }

    private func writeLines<T: Encodable>(_ items: [T], to url: URL) throws {
        try writeAtomically(try text(items), to: url)
    }

    private func text<T: Encodable>(_ items: [T]) throws -> String {
        try Self.inParts(items.count) { r in Result { () -> String in
            let e = JSON.encoder(pretty: false)
            var out = ""
            for i in items[r] { out += String(decoding: try e.encode(i), as: UTF8.self) + "\n" }
            return out
        } }.map { try $0.get() }.joined()
    }

    /// Where a source's photos are stored: one file, or 16 in a folder when it would pass 50 MB (GitHub refuses 100 MB).
    func photosFiles(_ id: String) -> [URL] {
        let dir = root.appendingPathComponent("photos/\(id)")
        let parts = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "jsonl" }
        return [photosFile(id)] + parts.sorted { $0.path < $1.path }
    }
    static let splitAbove = ProcessInfo.processInfo.environment["PC_SPLIT_ABOVE"].flatMap(Int.init) ?? 50_000_000

    // MARK: saving

    /// During a long import the photos are written at most this often (seconds): a big source's file is tens of
    /// megabytes, and an interrupted import loses at most this much work.
    static let saveEvery: TimeInterval = 60

    func saveSources() throws {
        lock.lock(); defer { lock.unlock() }
        // of a folder Backup Manager keeps, only the choices made here (the rest is in its lists, and changes with them)
        try writeLines(sources.values.map { s in var x = s; if s.bm != nil { x.photos = 0; x.imported = nil }; return x }.sorted { $0.id < $1.id }, to: sourcesFile)
    }

    func savePhotos(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        var list = Array((photos[id] ?? [:]).values)
        sources[id]?.photos = list.count
        if sources[id]?.bm != nil {     // its files are Backup Manager's: only what is known here besides
            list = list.filter(\.known)
            let have = Set(list.map(\.key))
            list += (spare[id] ?? [:]).values.filter { !have.contains($0.key) }
        }
        list.sort { $0.key < $1.key }
        let t = try text(list), dir = root.appendingPathComponent("photos/\(id)")
        if t.utf8.count > Self.splitAbove {
            let by = Dictionary(grouping: list) { SQLite.fnv(($0.key as NSString).deletingLastPathComponent) % 16 }
            for n in 0..<UInt32(16) { try writeLines(by[n] ?? [], to: dir.appendingPathComponent(String(format: "%x.jsonl", n))) }
            try? FileManager.default.removeItem(at: photosFile(id))
        } else {
            try writeAtomically(t, to: photosFile(id))
            try? FileManager.default.removeItem(at: dir)
        }
        try saveSources()
    }

    func saveDecisions() throws {
        lock.lock(); defer { lock.unlock() }
        try writeLines(decisions.values.sorted { $0.id < $1.id }, to: decisionsFile)
    }

    func saveTags() throws {
        lock.lock(); defer { lock.unlock() }
        try writeLines(tags.values.sorted { $0.id < $1.id }, to: tagsFile)
    }

    func saveGroups() throws {
        lock.lock(); defer { lock.unlock() }
        try writeLines(groups.sorted { $0.id < $1.id }, to: groupsFile)
    }

    func saveCatalogs() throws {
        lock.lock(); defer { lock.unlock() }
        marksCache = [:]; dirCache = [:]; version += 1
        try writeLines(catalogs.values.sorted { $0.id < $1.id }, to: catalogsFile)
    }

    private func saveFinalCuts() throws { try writeLines(finalCuts.values.sorted { $0.id < $1.id }, to: finalCutFile) }
    func setFinalCut(_ a: AddedLibrary) throws {
        lock.lock(); defer { lock.unlock() }
        finalCuts[a.id] = a; version += 1
        try saveFinalCuts()
    }

    func saveSearch(_ s: Search) throws {
        lock.lock(); defer { lock.unlock() }
        search = s
        try writeLines([s], to: searchesFile)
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
        invalidate()
        try savePhotos(s.id)
    }

    func updateSource(_ id: String, _ f: (inout Source) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard var s = sources[id] else { return }
        f(&s); sources[id] = s
        namesakeCache = nil
        try saveSources()
    }

    /// Hides a catalog of any kind, or shows it again: only a flag, what is known of it stays. The groups lose the photos that
    /// are in no other catalog; when it is shown again, Find duplicates brings them back.
    func setHidden(_ id: String, _ on: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        if catalogs[id] != nil { return try updateCatalog(id) { $0.hidden = on ? true : nil } }
        guard sources[id] != nil, sources[id]!.kind != .folder else { throw AppError("Unknown catalog.") }
        sources[id]!.hidden = on ? true : nil
        sources[id]!.changed = isoNow()
        invalidate(); marksCache = [:]; dirCache = [:]
        try saveSources()
        try pruneGroups()
    }

    /// The source's folder or library is now at `path` (moved or copied elsewhere): its photos, decisions and groups
    /// stay as they are (a photo's key is relative to the source), only where they are changes.
    func relocateSource(_ id: String, to path: String, machine: String?, name: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard sources[id] != nil else { return }
        sources[id]!.path = path; sources[id]!.machine = machine; sources[id]!.name = name
        invalidate()
        try saveSources()
    }

    /// Removes a source and everything about its photos (the photos themselves are never touched).
    func removeSource(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        sources[id] = nil; photos[id] = nil; spare[id] = nil; shared[id] = nil; invalidate()
        try? FileManager.default.removeItem(at: photosFile(id))
        try? FileManager.default.removeItem(at: root.appendingPathComponent("photos/\(id)"))
        let prefix = id + "/"
        decisions = decisions.filter { !$0.key.hasPrefix(prefix) }
        groups = groups.compactMap { g in
            var g = g; g.photos = g.photos.filter { !$0.hasPrefix(prefix) }
            return g.photos.count >= 2 ? g : nil
        }
        try saveSources(); try saveDecisions(); try saveGroups()
        if tags.keys.contains(where: { $0.hasPrefix(prefix) }) { tags = tags.filter { !$0.key.hasPrefix(prefix) }; try saveTags() }
    }

    func setPhotos(_ id: String, _ m: [String: Photo]) {
        lock.lock(); defer { lock.unlock() }
        photos[id] = m
        invalidate()
    }

    /// Forgets photos (e.g. files moved away); their decisions and group places go too.
    func forget(_ ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var touched = Set<String>()
        invalidate()
        for pid in ids {
            let (s, k) = Self.split(pid)
            if photos[s]?.removeValue(forKey: k) != nil { touched.insert(s) }
            spare[s]?[k] = nil
            decisions[pid] = nil
        }
        groups = groups.compactMap { g in
            var g = g; g.photos = g.photos.filter { !ids.contains($0) }
            return g.photos.count >= 2 ? g : nil
        }
        for s in touched { try savePhotos(s) }
        try saveDecisions(); try saveGroups()
        if tags.keys.contains(where: ids.contains) { tags = tags.filter { !ids.contains($0.key) }; try saveTags() }
    }

    /// 3.0: a Lightroom catalog is an index of the folders' files, not a source of photos. Data of 2.x: its entries
    /// lose their hashes; decisions on them go to the folder photo that is the same file (`adoptLightroomDecisions`);
    /// groups lose them. True if anything changed (the caller saves and commits).
    func migrateLightroom() -> Bool {
        lock.lock(); defer { lock.unlock() }
        var changed = false
        for (sid, s) in sources where s.kind == .lightroom {
            guard var m = photos[sid], m.values.contains(where: { $0.hash != nil || $0.hash8 != nil || $0.mtime != nil }) else { continue }
            for k in Array(m.keys) { m[k]!.hash = nil; m[k]!.hash8 = nil; m[k]!.mtime = nil; m[k]!.size = nil; m[k]!.v = nil }
            photos[sid] = m; changed = true
        }
        let lr = Set(sources.values.filter { $0.kind == .lightroom }.map { $0.id + "/" })
        func isLR(_ id: String) -> Bool { lr.contains(Self.split(id).0 + "/") }
        let before = groups.count, members = groups.reduce(0) { $0 + $1.photos.count }
        groups = groups.compactMap { g in var g = g; g.photos = g.photos.filter { !isLR($0) }; return g.photos.count >= 2 ? g : nil }
        if groups.count != before || groups.reduce(0, { $0 + $1.photos.count }) != members { changed = true }
        if changed { invalidate() }
        if adoptLightroomDecisions() > 0 { changed = true }
        return changed
    }

    /// Decisions made (in 2.x) on a Lightroom entry, not handled yet, go to the folder photos that are its file;
    /// a folder photo's own decision stays. Returns how many moved.
    @discardableResult
    func adoptLightroomDecisions() -> Int {
        lock.lock(); defer { lock.unlock() }
        guard decisions.values.contains(where: { $0.done == nil && sources[Self.split($0.id).0]?.kind == .lightroom }) else { return 0 }
        let entry = lightroom.entry
        var n = 0
        for d in Array(decisions.values) where d.done == nil && sources[Self.split(d.id).0]?.kind == .lightroom {
            guard let fs = entry[d.id], !fs.isEmpty else { continue }
            for f in fs where decisions[f] == nil { decisions[f] = Decision(id: f, action: d.action, at: d.at, done: nil, by: d.by) }
            decisions[d.id] = nil; n += 1
        }
        return n
    }

    /// Replaces a Lightroom catalog's index (keeping the discards PhotoCatalog marked in it).
    func setLightroom(_ id: String, _ m: [String: Photo], roots: [String]) throws {
        lock.lock(); defer { lock.unlock() }
        var m = m
        for (k, p) in photos[id] ?? [:] where p.marked != nil || p.leaving != nil {
            m[k]?.marked = p.marked
            if let was = p.leaving, m[k]?.leaving != nil { m[k]?.leaving = was }     // still in the collection
        }
        photos[id] = m
        sources[id]?.roots = roots
        invalidate()
        try savePhotos(id)
    }

    /// Photos of a Lightroom catalog now point to a copy elsewhere (old path as Lightroom has it → new): their entries follow until it is read again
    /// (where it has that copy too, that entry stays).
    func moveLightroomFiles(_ id: String, _ moved: [String: String]) throws {
        lock.lock(); defer { lock.unlock() }
        guard var m = photos[id] else { return }
        for (old, new) in moved { if var p = m.removeValue(forKey: old), m[new] == nil { p.key = new; m[new] = p } }
        photos[id] = m
        invalidate()
        try savePhotos(id)
    }

    /// A Lightroom catalog's folder at `old` now points to `new`: its entries there follow (with their marks) until
    /// the catalog is read again.
    func moveLightroomEntries(_ id: String, from old: String, to new: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard var m = photos[id] else { return }
        let o = Lightroom.trim(old).precomposedStringWithCanonicalMapping.lowercased() + "/", n = Lightroom.trim(new) + "/"
        for (k, p) in m where k.precomposedStringWithCanonicalMapping.lowercased().hasPrefix(o) {
            var q = p; q.key = n + String(k.precomposedStringWithCanonicalMapping.dropFirst(o.count))
            m[k] = nil; m[q.key] = q
        }
        photos[id] = m
        invalidate()
        try savePhotos(id)
    }

    /// Marks Lightroom entries as discards PhotoCatalog moved away and marked in the catalog.
    func markLightroom(_ ids: [String], _ how: String) throws {
        lock.lock(); defer { lock.unlock() }
        for e in ids { let (s, k) = Self.split(e); photos[s]?[k]?.marked = how }
        version += 1
        for s in Set(ids.map { Self.split($0).0 }) { try savePhotos(s) }
    }

    static func id(_ source: String, _ key: String) -> String { source + "/" + key }
    static func split(_ pid: String) -> (String, String) {
        guard let i = pid.firstIndex(of: "/") else { return (pid, "") }
        return (String(pid[..<i]), String(pid[pid.index(after: i)...]))
    }

    /// A photo as rules and Review see it: a folder photo with what the Lightroom catalogs listing it know.
    func photo(_ pid: String) -> (Source, Photo)? {
        lock.lock(); defer { lock.unlock() }
        let (s, k) = Self.split(pid)
        guard let src = sources[s], let p = photos[s]?[k] else { return nil }
        var x = p
        if src.kind != .lightroom, lightroom.folder[pid] != nil { x = Self.withLightroom(p, lightroomEntries(pid)) }
        let c = catalogs(s, k)
        if !c.isEmpty { x.catalogs = c.map(catalogName).sorted() }
        let t = tags(of: pid)
        if !t.isEmpty { x.tags = t }
        return (src, x)
    }

    /// The Lightroom catalogs that list this folder photo, with what each says.
    func lightroomEntries(_ pid: String) -> [(Source, Photo)] {
        lock.lock(); defer { lock.unlock() }
        return (lightroom.folder[pid] ?? []).compactMap { e in
            let (s, k) = Self.split(e)
            return sources[s].flatMap { src in photos[s]?[k].map { (src, $0) } }
        }.sorted { $0.0.name < $1.0.name }
    }

    /// The file's own details first; Lightroom fills what the file does not say and gives its own (rating, pick,
    /// label, keywords, edits). Several catalogs: the highest rating, picked if one picked it, edited if one
    /// edited it, every keyword, the first label and white balance.
    static func withLightroom(_ p: Photo, _ es: [(Source, Photo)]) -> Photo {
        guard !es.isEmpty else { return p }
        var x = p
        let b = es.map(\.1)
        x.taken = x.taken ?? b.lazy.compactMap(\.taken).first; x.model = x.model ?? b.lazy.compactMap(\.model).first
        x.lens = x.lens ?? b.lazy.compactMap(\.lens).first; x.focal = x.focal ?? b.lazy.compactMap(\.focal).first
        x.fnum = x.fnum ?? b.lazy.compactMap(\.fnum).first; x.iso = x.iso ?? b.lazy.compactMap(\.iso).first
        x.exposure = x.exposure ?? b.lazy.compactMap(\.exposure).first
        if x.lat == nil, let g = b.first(where: { $0.lat != nil && $0.lon != nil }) { x.lat = g.lat; x.lon = g.lon }
        x.w = x.w ?? b.lazy.compactMap(\.w).first; x.h = x.h ?? b.lazy.compactMap(\.h).first
        x.rating = b.compactMap(\.rating).max(); x.pick = b.compactMap(\.pick).max()
        x.color = b.lazy.compactMap(\.color).first; x.wb = b.lazy.compactMap(\.wb).first
        x.edited = b.contains { $0.edited == true } ? true : b.contains { $0.edited == false } ? false : nil
        x.gray = b.contains { $0.gray == true } ? true : b.contains { $0.gray == false } ? false : nil
        var kw: [String] = []
        for k in (x.keywords ?? []) + b.flatMap({ $0.keywords ?? [] }) where !kw.contains(k) { kw.append(k) }
        x.keywords = kw.isEmpty ? nil : kw
        x.lightroom = es.map(\.0.name)
        return x
    }

    /// Marks folder photos as added to Photos, in memory; `save` writes their sources' files.
    func markSent(_ ids: [String], _ when: String, save: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        for pid in ids { let (s, k) = Self.split(pid); if photos[s]?[k] != nil { photos[s]![k]!.sent = when } }
        if save { for s in Set(ids.map { Self.split($0).0 }) { try savePhotos(s) } }
    }

    /// Every photo, as (id, source, photo), as stored (Lightroom entries are not photos: left out).
    func all() -> [(String, Source, Photo)] {
        lock.lock(); defer { lock.unlock() }
        var out: [(String, Source, Photo)] = []
        for (sid, m) in photos { guard let s = sources[sid], s.kind != .lightroom else { continue }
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
        // asked for every photo of every group: absolute paths without splitting them whole
        let u = path.utf8, root = "/Volumes/".utf8
        if u.first == 47, u.dropFirst().first != 47 {
            guard u.starts(with: root) else { return nil }
            let rest = u.dropFirst(root.count)
            if let f = rest.first, f != 47 { return String(rest.prefix { $0 != 47 }) }
        }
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
