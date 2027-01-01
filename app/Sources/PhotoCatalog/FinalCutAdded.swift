import Foundation

// Final Cut libraries added by hand, for those not in Backup Manager's lists (finalcut.jsonl). What is kept of one is what those lists would say
// of it: its videos, so that Explore and Duplicates know them when its drive is not connected. Its page reads the library itself.

/// Removed, it stays as a line without videos, so that a Sync does not bring it back.
struct AddedLibrary: Codable, Equatable {
    struct Video: Codable, Equatable { var path: String; var size: Int64; var mtime: Int64 }     // path: in the library
    var id: String              // made from its place: the same on every Mac
    var path: String
    var name: String
    var machine: String?        // the Mac it is on; nil on an external drive
    var user: String
    var at: String              // when it was added, removed or found changed: the newest wins after a Sync
    var files = 0               // photos, videos and their sizes, as Backup Manager's lists count them
    var size: Int64 = 0
    var videos: [Video] = []
    var deleted: Bool? = nil

    /// The folder it is in, as if it were a source: the id of a video is "<id>/<library>/<path in it>", as in a listed folder.
    var source: Source { Source(id: id, kind: .folder, path: (path as NSString).deletingLastPathComponent, name: name, machine: machine, user: user, added: at) }
    var found: BackupManager.Found {
        let lib = Catalog.last(path)
        return .init(kind: .finalcut, path: lib, files: files, videos: videos.map { .init(path: lib + "/" + $0.path, size: $0.size, mtime: $0.mtime) }, size: size)
    }

    /// Looks at its files again. Throws, and changes nothing, when a folder can't be read.
    mutating func read() throws {
        var n = 0, total: Int64 = 0, list: [Video] = []
        func walk(_ rel: String) throws {
            let dir = rel.isEmpty ? path : path + "/" + rel
            let all: [String]
            do { all = try FileManager.default.contentsOfDirectory(atPath: dir) } catch { throw AppError("Can't read \(dir): \(error.localizedDescription)") }
            for f in all.sorted() where !f.hasPrefix(".") {
                let q = rel.isEmpty ? f : rel + "/" + f, ext = (f as NSString).pathExtension.lowercased()
                var s = stat()
                guard lstat(path + "/" + q, &s) == 0 else { continue }
                if s.st_mode & S_IFMT == S_IFDIR { try walk(q); continue }
                let video = Media.videoExtensions.contains(ext)
                guard s.st_mode & S_IFMT == S_IFREG, video || Media.imageExtensions.contains(ext) else { continue }     // a link's file is not in the library
                n += 1; total += Int64(s.st_size)
                if video { list.append(Video(path: q, size: Int64(s.st_size), mtime: Int64(s.st_mtimespec.tv_sec))) }
            }
        }
        try walk("")
        files = n; size = total; videos = list
    }
}

extension Catalog {
    /// Every Final Cut library with the folder it is found from: those in Backup Manager's lists (not in folders left out), then those added by hand that are not among them.
    func finalCutFound() -> [(Source, BackupManager.Found)] {
        lock.lock(); defer { lock.unlock() }
        var seen = Set<String>(), out: [(Source, BackupManager.Found)] = []
        func add(_ s: Source, _ l: BackupManager.Found) { if seen.insert(Videos.libraryKey(s.machine, s.path + "/" + l.path)).inserted { out.append((s, l)) } }
        for (sid, f) in shared.sorted(by: { $0.key < $1.key }) {
            guard let s = sources[sid], inUse(s) else { continue }
            let ex = Exclusions(s)
            for l in f.found where l.kind == .finalcut && !ex.hasFiles(in: (l.path as NSString).deletingLastPathComponent) { add(s, l) }
        }
        for a in finalCuts.values.sorted(by: { $0.id < $1.id }) where a.deleted != true { add(a.source, a.found) }
        return out
    }

    /// The source of an id, or what stands for it when it is a Final Cut library added by hand.
    func sourceOrLibrary(_ sid: String) -> Source? {
        lock.lock(); defer { lock.unlock() }
        return sources[sid] ?? finalCuts[sid].flatMap { $0.deleted == true ? nil : $0.source }
    }
}

extension API {
    func addFinalCut() throws -> String {
        guard let u = choose("Choose a Final Cut library (.fcpbundle), on this Mac or on a drive", "Add", false, ["fcpbundle"], false) else { return #"{"cancelled":true}"# }
        let path = u.standardizedFileURL.path, name = u.deletingPathExtension().lastPathComponent, fm = FileManager.default
        guard u.pathExtension.lowercased() == "fcpbundle", ["CurrentVersion.flexolibrary", "CurrentVersion.plist"].contains(where: { fm.fileExists(atPath: path + "/" + $0) }) else {
            throw AppError("\(u.lastPathComponent) is not a Final Cut library.")
        }
        let machine = Place.volume(path) == nil ? Machine.name : nil, key = Videos.libraryKey(machine, path)
        if foundView().contains(where: { $0.kind == "finalcut" && Videos.libraryKey($0.machine, $0.path) == key }) { throw AppError("\(name) is already in Catalogs, under Final Cut.") }
        var a = AddedLibrary(id: "F" + String(format: "%08x%04x", SQLite.fnv(key), SQLite.fnv("2" + key) & 0xffff), path: path, name: name, machine: machine, user: Machine.user, at: isoNow())
        try a.read()
        try cat.setFinalCut(a)
        git.commit("Add Final Cut library \(name) (\(Place.label(a.source, nil)))")
        onChange()
        return try json(["name": name, "path": path])
    }

    /// Its page was opened: what is kept of a library added by hand follows its files. One that can't be read now stays as it was.
    func refreshFinalCut(_ id: String) {
        cat.lock.lock(); let was = cat.finalCuts[id]; cat.lock.unlock()
        guard let was, was.deleted != true else { return }
        var a = was
        guard (try? a.read()) != nil, a != was else { return }
        a.at = isoNow()
        cat.lock.lock(); let same = cat.finalCuts[id] == was; if same { try? cat.setFinalCut(a) }; cat.lock.unlock()     // not when removed meanwhile
        if same { git.commit("Final Cut library \(a.name): read again") }
    }

    func removeFinalCut(_ id: String) throws -> String {
        cat.lock.lock(); let had = cat.finalCuts[id]; cat.lock.unlock()
        guard var a = had, a.deleted != true else { throw AppError("This library was not added by hand.") }
        a.deleted = true; a.videos = []; a.files = 0; a.size = 0; a.at = isoNow()
        try cat.setFinalCut(a)
        git.commit("Remove Final Cut library \(a.name) from the list")
        onChange()
        return #"{"ok":true}"#
    }
}
