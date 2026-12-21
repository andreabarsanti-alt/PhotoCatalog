import Foundation

// Folders shared with Backup Manager: every drive and Mac folder it keeps is a folder source here, by itself. The files
// are listed only there (one source for files); here are the choices (what is left out) and what PhotoCatalog knows of the
// photos (details, fingerprints), matched to the listed files by path, size and date.

/// What Backup Manager's list says about one of its drives or folders.
struct SharedFolder {
    var stamp: Date?
    var count: [String: Int] = [:]          // folder → photos and videos in it, its subfolders included
    var own: [String: Int] = [:]            // folder → those directly in it
    var children: [String: [String]] = [:]
    var found: [BackupManager.Found] = []   // Lightroom catalogs and libraries
    var copyOf: String?
    var scanned: String?
    var read = false                        // its list was read (a backup copy's is not, unless wanted)
}

/// Paths of files moved, copied or changed here that Backup Manager was not told yet (true: moved away, so hidden until it
/// knows). Kept on this Mac, inside .git, never synced.
struct WaitingPaths {
    var paths: [String: Bool] = [:]
    var error: String?
    static func file(_ root: URL) -> URL {
        let git = root.appendingPathComponent(".git")
        return FileManager.default.fileExists(atPath: git.path) ? git.appendingPathComponent("photocatalog-waiting.json") : root.appendingPathComponent(".photocatalog-waiting.json")
    }
    static func load(_ root: URL) -> WaitingPaths {
        var w = WaitingPaths()
        if let d = try? Data(contentsOf: file(root)), let p = try? JSONDecoder().decode([String: Bool].self, from: d) { w.paths = p }
        return w
    }
    func save(_ root: URL) {
        if paths.isEmpty { try? FileManager.default.removeItem(at: Self.file(root)) }
        else if let d = try? JSONEncoder().encode(paths) { try? d.write(to: Self.file(root), options: .atomic) }
    }
}

extension Photo {
    /// Something is known besides what a file list says.
    var known: Bool { v != nil || hash != nil || sent != nil || taken != nil }
}

/// The folders left out of a source. "x/." leaves out the files directly in x, not its subfolders.
struct Exclusions {
    var set: Set<String>
    init(_ s: Source?) { set = Set(s?.excluded ?? []) }

    func has(_ dir: String) -> Bool { above(dir) != nil }
    /// The excluded folder that is `dir` or holds it.
    func above(_ dir: String) -> String? {
        if set.isEmpty { return nil }
        if set.contains("") { return "" }
        if set.contains(dir) { return dir }
        var d = dir
        while let i = d.lastIndex(of: "/") { d = String(d[..<i]); if set.contains(d) { return d } }
        return nil
    }
    func hasFiles(in dir: String) -> Bool { has(dir) || set.contains(Self.own(dir)) }
    static func own(_ dir: String) -> String { dir.isEmpty ? "." : dir + "/." }
    func state(_ dir: String) -> String {
        if has(dir) { return "off" }
        return set.contains { dir.isEmpty ? true : $0.hasPrefix(dir + "/") } ? "part" : "on"
    }
    mutating func leaveOut(_ dir: String) { set = dir.isEmpty ? [""] : set.filter { !$0.hasPrefix(dir + "/") }.union([dir]) }
    /// Takes `dir` in again; when a folder around it was left out, the rest of that folder stays out.
    mutating func takeIn(_ dir: String, _ f: SharedFolder) {
        if let top = above(dir) {
            set.remove(top)
            var cur = top
            while cur != dir {
                let own = Self.own(cur)
                if dir != own, (f.own[cur] ?? 0) > 0 { set.insert(own) }
                var next = dir
                for c in f.children[cur] ?? [] { if c == dir || dir.hasPrefix(c + "/") { next = c } else { set.insert(c) } }
                cur = next
            }
        }
        set = dir.isEmpty ? [] : set.filter { !$0.hasPrefix(dir + "/") }
    }
}

extension Catalog {
    /// The same source on every Mac: its id is made from Backup Manager's.
    static func sharedId(_ bm: String) -> String {
        let u = bm.hasPrefix("MAC-") ? String(bm.dropFirst(4)) : bm
        return "B" + u.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(12)
    }

    /// Whether a source is in use: a backup copy only when asked for, and not when all of it is left out.
    func inUse(_ s: Source) -> Bool {
        guard s.bm != nil else { return true }
        if s.excluded?.contains("") == true { return false }
        guard let f = shared[s.id] else { return true }
        return f.copyOf == nil || s.useCopy == true
    }

    /// Follows Backup Manager's lists: its drives and folders become sources, and the lists that changed are read.
    /// Returns whether anything did.
    @discardableResult
    func follow(_ bm: BackupManager, force: Bool = false, only: String? = nil, job: Job? = nil) throws -> Bool {
        let items = try bm.items()
        lock.lock()
        var newSources = false, changed = false
        var todo: [(BackupManager.Item, String, Source, [String: Photo])] = []
        let present = Set(items.map { Self.sharedId($0.id) })
        for i in items {
            let id = Self.sharedId(i.id)
            var s = sources[id] ?? Source(id: id, kind: .folder, path: "", name: "", machine: nil, user: "", added: "")
            let old = s
            s.bm = i.id; s.path = i.path; s.name = i.name; s.machine = i.machine; s.user = i.user ?? ""; s.imported = i.scanned
            if sources[id] == nil || old.path != s.path || old.name != s.name || old.machine != s.machine || old.user != s.user { newSources = true; changed = true }
            sources[id] = s
            var f = shared[id] ?? SharedFolder()
            let was = inUse(s), stamp = bm.stamp(i.id)
            f.copyOf = i.copyOf; f.scanned = i.scanned
            shared[id] = f
            if was != inUse(s) { changed = true }
            let wanted = f.copyOf == nil || s.useCopy == true
            if !wanted {
                if f.read { shared[id] = SharedFolder(copyOf: i.copyOf, scanned: i.scanned); keepKnown(id); setPhotos(id, [:]); changed = true }
            } else if force || only == id || !f.read || f.stamp != stamp { todo.append((i, id, s, knownPhotos(id))) }
        }
        // no longer in Backup Manager: its photos are not here now; what is known of them is kept
        for (id, s) in sources where s.bm != nil && !present.contains(id) && shared[id] != nil { keepKnown(id); setPhotos(id, [:]); shared[id] = nil; changed = true }
        let hidden = Set(waiting.paths.filter(\.value).keys.map { $0.precomposedStringWithCanonicalMapping.lowercased() })
        lock.unlock()

        var results = [Result<(SharedFolder, [String: Photo]), Error>?](repeating: nil, count: todo.count)
        let l = NSLock(); var done = 0
        DispatchQueue.concurrentPerform(iterations: todo.count) { n in
            let (i, _, s, known) = todo[n]
            let mine = i.machine == nil || i.machine == Machine.name
            let r = Result { try Self.readShared(bm, i, s, known, hidden: mine ? hidden : []) }
            l.lock(); results[n] = r; done += 1; job?.step(done, todo.count, i.name); l.unlock()
        }
        lock.lock(); defer { lock.unlock() }
        for (n, t) in todo.enumerated() {
            guard case .success(let (read, m))? = results[n] else {
                if case .failure(let e)? = results[n] { job?.say("\(t.0.name): \(e.localizedDescription)") }
                continue
            }
            var f = read; f.copyOf = t.0.copyOf; f.scanned = t.0.scanned
            shared[t.1] = f
            spare[t.1] = t.3.filter { m[$0.key]?.known != true }
            setPhotos(t.1, m)
            sources[t.1]?.photos = m.count
            changed = true
        }
        if newSources { try saveSources() }
        if !todo.isEmpty { dropMissingFromGroups(Set(todo.map(\.1))) }
        return changed
    }

    /// Everything stored about a shared source's photos, matched to a listed file or not.
    private func knownPhotos(_ id: String) -> [String: Photo] {
        (spare[id] ?? [:]).merging((photos[id] ?? [:]).filter { $0.value.known }) { _, now in now }
    }
    private func keepKnown(_ id: String) { spare[id] = knownPhotos(id) }

    /// Groups lose the photos that are in none of these sources any more (moved, left out). Decisions stay.
    private func dropMissingFromGroups(_ ids: Set<String>) {
        groups = groups.compactMap { g in
            let left = g.photos.filter { let (s, k) = Self.split($0); return !ids.contains(s) || photos[s]?[k] != nil }
            if left.count == g.photos.count { return g }
            var g = g; g.photos = left
            return left.count >= 2 ? g : nil
        }
    }

    private static func readShared(_ bm: BackupManager, _ i: BackupManager.Item, _ s: Source, _ known: [String: Photo], hidden: Set<String>) throws -> (SharedFolder, [String: Photo]) {
        var f = SharedFolder(stamp: bm.stamp(i.id), read: true)
        let ex = Exclusions(s)
        var m: [String: Photo] = [:], dir = "\u{0}", out = false
        f.found = try bm.read(i.id) { x in
            let cut = x.path.lastIndex(of: "/")
            let d = cut.map { x.path[..<$0] } ?? ""
            if d != dir { dir = String(d); out = ex.hasFiles(in: dir) }
            f.own[dir, default: 0] += 1
            if out { return }
            if !hidden.isEmpty, hidden.contains((i.path + "/" + x.path).lowercased()) { return }
            if let k = known[x.path], k.size == x.size, k.mtime == x.mtime { m[x.path] = k; return }
            let name = cut.map { String(x.path[x.path.index(after: $0)...]) } ?? x.path, e = (name as NSString).pathExtension.lowercased()
            var p = Photo(key: x.path)
            p.name = name
            p.type = Media.type(ofExtension: e)
            p.video = Media.videoExtensions.contains(e) ? true : nil
            p.size = x.size; p.mtime = x.mtime
            m[x.path] = p
        }
        for (dir, n) in f.own {
            var d = dir
            while true {
                let known = f.count[d] != nil
                f.count[d, default: 0] += n
                if d.isEmpty { break }
                let up = (d as NSString).deletingLastPathComponent
                if !known { f.children[up, default: []].append(d) }
                d = up
            }
        }
        for k in Array(f.children.keys) { f.children[k]!.sort { $0.localizedStandardCompare($1) == .orderedAscending } }
        return (f, m)
    }
}

// MARK: - Requests

extension API {
    var bmHasFolders: Bool { cat.sources.values.contains { $0.bm != nil } }

    /// Reads the lists that changed, in the background (at launch, when the window comes forward).
    func followSoon() {
        guard let bm else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            guard !busy else { return }
            let items = (try? bm.items()) ?? []
            let stale = items.contains { i in
                let id = Catalog.sharedId(i.id)
                guard cat.sources[id]?.bm != nil, let f = cat.shared[id], f.copyOf == i.copyOf else { return true }
                return f.read && f.stamp != bm.stamp(i.id)
            } || cat.shared.keys.contains { k in !items.contains { Catalog.sharedId($0.id) == k } }
            guard stale || !cat.waiting.paths.isEmpty else { return }
            _ = try? start("Reading Backup Manager's lists", commit: { _ in "Folders of Backup Manager" }) { [self] job in
                try cat.follow(bm, job: job); migrate()
                if !cat.waiting.paths.isEmpty { tell(job) }
                return ""
            }
        }
    }

    /// Everything from the files again (after a Sync).
    func reload() {
        cat.reload(); migrate()
        if let bm { _ = try? cat.follow(bm, force: true); migrate() }
    }

    /// Adds paths to tell Backup Manager about (kept until it knows them).
    func note(_ paths: [String: Bool]) {
        guard !paths.isEmpty, bm != nil || bmHasFolders else { return }
        cat.lock.lock(); defer { cat.lock.unlock() }
        cat.waiting.paths.merge(paths) { _, new in new }
        cat.waiting.save(root)
    }

    /// Tells Backup Manager what changed: it looks at the files and updates its lists, which are then read again.
    @discardableResult
    func tell(_ job: Job?) -> Bool {
        tellLock.lock(); defer { tellLock.unlock() }
        cat.lock.lock(); let sent = cat.waiting.paths; cat.lock.unlock()
        guard !sent.isEmpty else { return true }
        var error: String?
        do {
            guard let bm else { throw AppError("Backup Manager's data is not on this Mac.") }
            job?.detail = "Telling Backup Manager…"
            let r = try bm.ask("/api/files/recheck", ["by": "PhotoCatalog", "paths": sent.keys.sorted()])
            guard let notDone = (r["not_done"] as? [String]).map(Set.init) else { throw AppError("Backup Manager gave no answer.") }
            cat.lock.lock()
            for (p, g) in sent where !notDone.contains(p) && cat.waiting.paths[p] == g { cat.waiting.paths[p] = nil }
            cat.waiting.save(root)
            cat.lock.unlock()
            let n = { (k: String) in r[k] as? Int ?? 0 }
            job?.say("Backup Manager's lists: \(n("added")) added, \(n("removed")) removed, \(n("modified")) changed" + (notDone.isEmpty ? "" : "; \(notDone.count) wait until their drive or folder can be read"))
            if !notDone.isEmpty { error = "Some files are on a drive or in a folder that can't be read now." }
            try cat.follow(bm, job: nil)
        } catch let e {
            error = e.localizedDescription
            job?.say("Backup Manager was not told of \(sent.count) changed files: \(e.localizedDescription) They are sent later.")
        }
        cat.lock.lock(); cat.waiting.error = error; cat.lock.unlock()
        return error == nil
    }

    struct SharedDir: Encodable { var dir: String; var name: String; var photos: Int; var folders: Int; var state: String }
    struct SharedItem: Encodable { var source: String; var name: String; var path: String; var place: String; var drive: Bool; var here: Bool
        var copyOf: String?; var scanned: String?; var read: Bool; var used: Bool; var included: Int; var root: SharedDir }
    struct SharedView: Encodable { var folder: String?; var app: Bool; var waiting: Int; var error: String?; var missing: Int; var items: [SharedItem] }

    private func dirView(_ s: Source, _ f: SharedFolder, _ dir: String, _ ex: Exclusions) -> SharedDir {
        SharedDir(dir: dir, name: dir.isEmpty ? s.name : (dir as NSString).lastPathComponent, photos: f.count[dir] ?? 0, folders: f.children[dir]?.count ?? 0, state: ex.state(dir))
    }

    func sharedView() -> SharedView {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let all = cat.sources.values.filter { $0.bm != nil }
        let items = all.compactMap { s -> SharedItem? in
            guard let f = cat.shared[s.id] else { return nil }
            var root = dirView(s, f, "", Exclusions(s))
            if !cat.inUse(s) { root.state = "off" }
            return SharedItem(source: s.id, name: s.name, path: s.path, place: Place.label(s, nil), drive: s.machine == nil, here: Place.sourceHere(s), copyOf: f.copyOf,
                              scanned: f.scanned, read: f.read, used: cat.inUse(s), included: cat.photos[s.id]?.count ?? 0, root: root)
        }.sorted { ($0.copyOf == nil ? 0 : 1, $0.drive ? 0 : 1, $0.place, $0.name) < ($1.copyOf == nil ? 0 : 1, $1.drive ? 0 : 1, $1.place, $1.name) }
        return SharedView(folder: bm?.root.deletingLastPathComponent().path, app: BackupManager.program != nil, waiting: cat.waiting.paths.count, error: cat.waiting.error,
                          missing: all.count - items.count, items: items)
    }

    private func sharedSource(_ body: [String: Any]) throws -> (Source, SharedFolder) {
        guard let id = body["source"] as? String, let s = cat.sources[id], s.bm != nil, let f = cat.shared[id] else { throw AppError("Unknown drive or folder of Backup Manager.") }
        return (s, f)
    }

    func sharedRequest(_ method: String, _ what: String, _ body: [String: Any]) throws -> String {
        let dir = body["dir"] as? String ?? ""
        switch (method, what) {
        case ("GET", ""): return try JSON.string(sharedView())
        case ("POST", "folders"):
            let (s, f) = try sharedSource(body), ex = Exclusions(s)
            var out = (f.children[dir] ?? []).map { dirView(s, f, $0, ex) }
            if !out.isEmpty, let n = f.own[dir], n > 0 {
                let own = Exclusions.own(dir)
                out.append(SharedDir(dir: own, name: "(directly in this folder)", photos: n, folders: 0, state: ex.hasFiles(in: dir) ? "off" : "on"))
            }
            return try JSON.string(out)
        case ("POST", "include"):
            guard !busy, let bm else { throw AppError("Wait until the running task ends.") }
            let (s, _) = try sharedSource(body), on = body["on"] as? Bool ?? true
            try include(s.id, dir, on)
            try cat.follow(bm, only: s.id)
            git.commit("\(s.name): \(on ? "take in" : "leave out") \(dir.isEmpty ? "all" : dir)")
            return try JSON.string(sharedView())
        case ("POST", "scan"): return try scan(try sharedSource(body).0)
        case ("POST", "retry"):
            return try start("Telling Backup Manager", commit: { _ in "Files changed" }) { [self] job in tell(job) ? "Backup Manager is up to date" : "Some changes still wait: \(cat.waiting.error ?? "")" }
        case ("POST", "choose"):
            guard let u = choose("Choose Backup Manager's data folder", "Choose", true, [], false) else { return #"{"cancelled":true}"# }
            guard BackupManager.isData(u) else { throw AppError("\(u.path) is not Backup Manager's data folder (it has no data/volumes.json).") }
            UserDefaults.standard.set(u.path, forKey: BackupManager.folderKey)
            bm = BackupManager(root: u)
            followSoon()
            return #"{"ok":true}"#
        default: throw AppError("Unknown request \(method) shared/\(what)")
        }
    }

    /// Takes a folder of a shared source in, or leaves it out. The caller reads the list again.
    private func include(_ id: String, _ dir: String, _ on: Bool) throws {
        guard let f = cat.shared[id] else { return }
        try cat.updateSource(id) { s in
            var ex = Exclusions(s)
            if f.copyOf != nil, !f.read { ex.set = [] }
            if on { ex.takeIn(dir, f) } else { ex.leaveOut(dir) }
            if f.copyOf != nil, dir.isEmpty || on { s.useCopy = on ? true : nil }
            s.excluded = ex.set.isEmpty ? nil : ex.set.sorted()
            if f.copyOf != nil, s.useCopy != true { s.excluded = nil }
            s.changed = isoNow()
        }
    }

    /// Files moved or copied to `dest` are not duplicates to look at again: a folder inside one followed here is left out,
    /// unless it already holds photos that are followed (they must not disappear). `from`: the folder the files leave; they
    /// can go to a folder inside it only when that one is left out.
    func leaveOutDestination(_ dest: URL, from: Source? = nil) throws {
        let p = dest.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        func inside(_ s: Source) -> String? {
            let base = s.path.precomposedStringWithCanonicalMapping
            for b in [base, "/private" + base] { if p == b { return "" }; if p.hasPrefix(b + "/") { return String(p.dropFirst(b.count + 1)) } }
            return nil
        }
        if let from, from.bm == nil, inside(from) != nil { throw AppError("Choose a folder outside \(from.path).") }
        var out: [(String, String)] = []
        for s in cat.sources.values where s.bm != nil && s.machine == Place.machine(for: p) && cat.inUse(s) && cat.shared[s.id] != nil {
            guard let dir = inside(s), dir.isEmpty || !Exclusions(s).has(dir) else { continue }
            if dir.isEmpty || (cat.photos[s.id] ?? [:]).keys.contains(where: { $0.precomposedStringWithCanonicalMapping.hasPrefix(dir + "/") }) {
                if s.id == from?.id { throw AppError("This folder holds photos of \(s.name) that PhotoCatalog follows. Choose a new or empty folder: it is then left out of PhotoCatalog, so that the discards don't come back.") }
                continue
            }
            out.append((s.id, dir))
        }
        for (id, dir) in out { try include(id, dir, false) }
    }

    /// Folders of Backup Manager in use whose list can't be read on this Mac now: their photos are not gone.
    var unlisted: [Source] { cat.sources.values.filter { $0.bm != nil && cat.inUse($0) && cat.shared[$0.id]?.read != true }.sorted { $0.name < $1.name } }

    /// Backup Manager lists the drive or folder again.
    func scan(_ s: Source) throws -> String {
        guard let bm, let id = s.bm else { throw AppError("Backup Manager's data is not on this Mac.") }
        guard Place.sourceHere(s) else { throw AppError("\(s.name) can't be read from here (it is on \(Place.label(s, nil))).") }
        return try start("Backup Manager is scanning \(s.name)", commit: { "Scan \(s.name): \($0)" }) { [self] job in
            let before = cat.photos[s.id]?.count ?? 0
            job.detail = "Listing files…"
            _ = try bm.ask("/api/files/recheck", ["paths": [String]()])      // an older app can't do this: say so first
            _ = try bm.ask("/api/volumes/\(id)/scan", [:])
            try cat.follow(bm, job: nil); migrate()
            let now = cat.photos[s.id]?.count ?? 0
            return "\(now) photos" + (now == before ? "" : " (\(now > before ? "+" : "−")\(abs(now - before)))")
        }
    }

    /// Add folder… when Backup Manager keeps the folders: one it has already is taken in; a new Mac folder is added there.
    /// nil: not something for Backup Manager.
    func addShared(_ path: String) throws -> String? {
        guard let bm else { return nil }
        let p = path.precomposedStringWithCanonicalMapping, machine = Place.machine(for: p)
        if let s = cat.sources.values.filter({ $0.bm != nil && $0.machine == machine && cat.shared[$0.id]?.copyOf == nil && cat.shared[$0.id] != nil })
            .first(where: { p.lowercased() == $0.path.lowercased() || p.lowercased().hasPrefix($0.path.lowercased() + "/") }) {
            let dir = String(p.dropFirst(s.path.count + 1))
            guard Exclusions(s).has(dir) || !cat.inUse(s) else { throw AppError("\(p) is in the catalog already, with \(s.name).") }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            try include(s.id, dir, true); try cat.follow(bm, only: s.id)
            git.commit("\(s.name): take in \(dir.isEmpty ? "all" : dir)"); onChange()
            return try JSON.string(s)
        }
        guard machine != nil else { throw AppError("Backup Manager doesn't have this drive (or its list) yet. Read and scan it there: it then appears here by itself.") }
        let name = (p as NSString).lastPathComponent
        _ = try start("Adding \(name)", commit: { "Add \(name): \($0)" }) { [self] job in
            job.detail = "Backup Manager is listing it…"
            _ = try bm.ask("/api/files/recheck", ["paths": [String]()])
            _ = try bm.ask("/api/folders/add", ["paths": [p]])
            guard let id = try bm.folderId(p) else { throw AppError("Backup Manager did not add \(p).") }
            _ = try bm.ask("/api/volumes/\(id)/scan", [:])
            try cat.follow(bm, job: nil); migrate()
            return "\(cat.photos[Catalog.sharedId(id)]?.count ?? 0) photos"
        }
        return try json(["name": name])
    }
}
