import AVFoundation
import Foundation

// Final Cut libraries: what is in each event (originals and those missing, proxies, optimized media, render and analysis files), read
// from the drive each time and never stored. What Final Cut can make again goes to the Trash when the user asks:
//   - a proxy or optimized file, one by one, only when its original was found and verified (`Media.found`). One without an original
//     may be the only copy of the video (footage kept as proxies on purpose): it is never offered, and `clean` refuses it.
//   - an event's render or analysis files, only when all its originals are there and no video is there only as a proxy.
// `clean` reads everything again, and each file once more just before it is moved. Any doubt: it stays.

enum FinalCut {
    enum State: String, Encodable { case found, only, unsure }
    /// A proxy or an optimized file. `path`: relative to the library, as all the others here.
    struct Media: Encodable { var path: String; var name: String; var bytes: Int64; var seconds: Double?
        var state: State; var original: String?; var why: String }          // original: its full path
    struct Lost: Encodable { var name: String; var target: String; var why: String }
    struct Folder: Encodable { var path: String; var files: Int; var bytes: Int64; var keep: String? }     // keep: why it is not offered
    struct Event: Encodable { var name: String
        var originals = 0, bytes: Int64 = 0, linked = 0                     // linked: outside the library, and there
        var lost: [Lost] = []
        var proxies: [Media] = [], optimized: [Media] = []
        var render: Folder?, analysis: Folder?
        var whole = true }                                                  // everything could be read
    struct Library: Encodable { var path: String; var name: String; var place: String; var here: Bool; var open: Bool; var added: Bool; var outside: String?; var events: [Event] }

    static let proxyFolder = "Transcoded Media/Proxy Media", optimizedFolder = "Transcoded Media/High Quality Media"
    static let renderFolder = "Render Files", analysisFolder = "Analysis Files"

    static var isOpen: Bool { !((try? runCommand("/usr/bin/pgrep", ["-x", "Final Cut Pro|Final Cut Pro Trial"]).output) ?? "").isEmpty }

    // MARK: files

    private static func stem(_ name: String) -> String { (name as NSString).deletingPathExtension.precomposedStringWithCanonicalMapping.lowercased() }
    private static func type(_ path: String) -> mode_t? { var s = stat(); return lstat(path, &s) == 0 ? s.st_mode & S_IFMT : nil }

    private struct Entry { var path: String; var name: String; var bytes: Int64; var link: Bool; var error: Int32 }     // error: why a link leads nowhere
    private struct Content { var files: [Entry] = []; var whole = true; var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } } }
    /// The files in a folder at any depth, links to folders not followed.
    private static func content(_ root: String, _ rel: String) -> Content {
        var r = Content()
        func walk(_ rel: String) {
            guard let all = try? FileManager.default.contentsOfDirectory(atPath: root + "/" + rel) else { r.whole = false; return }
            for n in all.sorted() where !n.hasPrefix(".") {
                let q = rel + "/" + n, p = root + "/" + q
                var s = stat()
                guard lstat(p, &s) == 0 else { r.whole = false; continue }
                switch s.st_mode & S_IFMT {
                case S_IFDIR: walk(q)
                case S_IFLNK:
                    let ok = stat(p, &s) == 0
                    r.files.append(Entry(path: q, name: n, bytes: 0, link: true, error: !ok ? errno : s.st_mode & S_IFMT == S_IFREG && s.st_size > 0 ? 0 : ENOENT))
                default: r.files.append(Entry(path: q, name: n, bytes: Int64(s.st_size), link: false, error: 0))
                }
            }
        }
        if type(root + "/" + rel) == S_IFDIR { walk(rel) }
        return r
    }

    // MARK: comparing with the originals

    struct Movie { var seconds: Double; var pixels: Double; var video: Bool; var audio: Bool }
    private static let lock = NSLock()
    private static var movies: [String: (stamp: String, movie: Movie?)] = [:]
    /// Length and picture of a video or sound; nil: it can't be read. Kept while the file doesn't change.
    static func movie(_ path: String, fresh: Bool = false) -> Movie? {
        var s = stat()
        guard stat(path, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_size > 0 else { return nil }
        let stamp = "\(s.st_size) \(s.st_mtimespec.tv_sec) \(s.st_ino)"
        if !fresh { lock.lock(); let had = movies[path]; lock.unlock(); if let had, had.stamp == stamp { return had.movie } }
        let m: Movie? = autoreleasepool {
            let a = AVURLAsset(url: URL(fileURLWithPath: path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let v = a.tracks(withMediaType: .video).first, sound = !a.tracks(withMediaType: .audio).isEmpty, d = a.duration.seconds
            guard d.isFinite, d > 0, v != nil || sound else { return nil }
            return Movie(seconds: d, pixels: v.map { abs($0.naturalSize.width * $0.naturalSize.height) } ?? 0, video: v != nil, audio: sound)
        }
        lock.lock(); movies[path] = (stamp, m); lock.unlock()
        return m
    }

    /// Lengths that differ by more are other videos.
    static let tolerance = 0.05

    /// Whether the original of a proxy or optimized file is there. A name proves nothing (IMG_0001 is everywhere): the length must be the
    /// same, with a picture, and a sound, where the copy has one, and not a smaller picture.
    private static func compare(_ lib: String, _ e: Entry, _ originals: [Entry], fresh: Bool = false) -> Media {
        var m = Media(path: e.path, name: e.name, bytes: e.bytes, seconds: nil, state: .unsure, original: nil, why: "")
        guard !e.link else { m.why = "it is a link to another file"; return m }
        let mine = movie(lib + "/" + e.path, fresh: fresh); m.seconds = mine?.seconds
        guard !originals.isEmpty else { m.state = .only; m.why = "no original in the event: this may be the only copy"; return m }
        guard let mine else { m.why = "it can't be read"; return m }
        var why = ""
        for o in originals {
            let p = lib + "/" + o.path
            guard o.error == 0 else { if why.isEmpty { why = "its original can't be reached from here: " + target(p) }; continue }
            guard isOther(p, lib + "/" + e.path) else { if why.isEmpty { why = "its original is a link to a proxy or optimized file" }; continue }
            guard let x = movie(p, fresh: fresh) else { if why.isEmpty { why = "the file of the same name can't be read as a video" }; continue }
            if abs(x.seconds - mine.seconds) > tolerance { why = "the file of the same name has another length (\(length(x.seconds)), not \(length(mine.seconds)))" }
            else if mine.video && !x.video || mine.audio && !x.audio { why = "the file of the same name has no \(mine.video && !x.video ? "picture" : "sound")" }
            else if x.pixels < mine.pixels * 0.98 { why = "the file of the same name has a smaller picture" }
            else {
                m.state = .found; m.original = o.link ? target(p) : p; m.why = ""
                return m
            }
        }
        m.why = why
        return m
    }

    /// The original is another file than the copy (no link to it, hard or not), and not itself a proxy or optimized file of a library.
    private static func isOther(_ original: String, _ copy: String) -> Bool {
        var a = stat(), b = stat()
        guard stat(original, &a) == 0, stat(copy, &b) == 0, a.st_ino != b.st_ino || a.st_dev != b.st_dev, let real = realpath(original, nil) else { return false }
        defer { free(real) }
        return !String(cString: real).split(separator: "/").contains("Transcoded Media")
    }

    private static func length(_ s: Double) -> String { let n = Int(s); return n >= 60 ? "\(n / 60):\(String(format: "%04.1f", s - Double(n / 60 * 60)))" : String(format: "%.1f s", s) }

    private static func target(_ link: String) -> String {
        guard let t = try? FileManager.default.destinationOfSymbolicLink(atPath: link) else { return link }
        return t.hasPrefix("/") ? t : ((link as NSString).deletingLastPathComponent as NSString).appendingPathComponent(t)
    }

    /// Why a link leads nowhere from here: it may work on another Mac or in another account.
    private static func lost(_ e: Entry, _ lib: String) -> Lost {
        let t = target(lib + "/" + e.path)
        if let v = Place.volume(t), !FileManager.default.fileExists(atPath: "/Volumes/" + v) { return Lost(name: e.name, target: t, why: "drive \(v) not connected") }
        if e.error == EACCES || e.error == EPERM { return Lost(name: e.name, target: t, why: "in a folder this account can't open") }
        return Lost(name: e.name, target: t, why: "not found on this Mac")
    }

    // MARK: a library

    private static func eventNames(_ lib: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: lib)) ?? []).filter { !$0.hasPrefix(".") && !$0.hasPrefix("__") && type(lib + "/" + $0) == S_IFDIR }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func event(_ lib: String, _ name: String) -> Event? {
        let o = content(lib, name + "/Original Media"), p = content(lib, name + "/" + proxyFolder), h = content(lib, name + "/" + optimizedFolder)
        let r = content(lib, name + "/" + renderFolder), a = content(lib, name + "/" + analysisFolder)
        guard [o, p, h, r, a].contains(where: { !$0.files.isEmpty || !$0.whole }) else { return nil }
        var e = Event(name: name)
        let there = o.files.filter { $0.error == 0 && ($0.link || $0.bytes > 0) }
        e.originals = there.count; e.linked = there.filter(\.link).count; e.bytes = o.bytes
        e.lost = o.files.filter { $0.error != 0 }.map { lost($0, lib) }
        e.whole = o.whole && p.whole && h.whole
        let by = Dictionary(grouping: o.files) { stem($0.name) }
        let all = p.files + h.files
        var out = [Media?](repeating: nil, count: all.count)
        let l = NSLock()
        DispatchQueue.concurrentPerform(iterations: all.count) { n in
            let m = compare(lib, all[n], by[stem(all[n].name)] ?? [])
            l.lock(); out[n] = m; l.unlock()
        }
        e.proxies = out[..<p.files.count].compactMap { $0 }; e.optimized = out[p.files.count...].compactMap { $0 }
        let only = (e.proxies + e.optimized).filter { $0.state != .found }.count
        func folder(_ c: Content, _ f: String) -> Folder? {
            guard c.bytes > 0 else { return nil }
            var keep: String?
            if !c.whole || !e.whole || c.files.contains(where: \.link) { keep = "the event can't be read completely" }
            else if !e.lost.isEmpty { keep = "\(e.lost.count) original\(e.lost.count == 1 ? "" : "s") can't be reached from here" }
            else if e.originals == 0 { keep = "the event has no originals" }
            else if only > 0 { keep = "\(only) prox\(only == 1 ? "y or optimized file has" : "ies or optimized files have") no verified original" }
            return Folder(path: name + "/" + f, files: c.files.count, bytes: c.bytes, keep: keep)
        }
        e.render = folder(r, renderFolder); e.analysis = folder(a, analysisFolder)
        return e
    }

    static func library(_ path: String, name: String, place: String, here: Bool, added: Bool) -> Library {
        let cache = path + "/.fcpcache", to = type(cache) == S_IFLNK ? (try? FileManager.default.destinationOfSymbolicLink(atPath: cache)) : nil
        return Library(path: path, name: name, place: place, here: here, open: here && isOpen, added: added, outside: to == "." ? nil : to,
                       events: here ? eventNames(path).compactMap { event(path, $0) } : [])
    }

    // MARK: to the Trash

    /// PC_TRASH: another folder, for tests.
    static func trash(_ path: String) throws {
        let u = URL(fileURLWithPath: path)
        if let t = ProcessInfo.processInfo.environment["PC_TRASH"] { try FileManager.default.moveItem(at: u, to: Actions.freeName(URL(fileURLWithPath: t), u.lastPathComponent)) }
        else { try FileManager.default.trashItem(at: u, resultingItemURL: nil) }
    }

    /// Moves what was chosen (paths in the library) to the Trash: only what is offered now. The folders stay, empty, as Final Cut leaves them.
    static func clean(_ lib: String, _ chosen: Set<String>, _ job: Job) throws -> String {
        var files = 0, bytes: Int64 = 0, kept = 0, failed = 0, left = chosen
        let names = eventNames(lib).filter { n in chosen.contains { $0.hasPrefix(n + "/") } }
        events: for (n, name) in names.enumerated() {
            job.step(n, names.count, "Comparing with the originals: \(name)")
            guard let e = event(lib, name) else { continue }
            let by = Dictionary(grouping: content(lib, name + "/Original Media").files) { stem($0.name) }
            // render and analysis files first: once a proxy is moved nothing says any more that its video needs it
            for f in [e.render, e.analysis].compactMap({ $0 }) where left.remove(f.path) != nil {
                if job.isCancelled { break events }
                if isOpen { throw AppError("Final Cut was opened: stopped. \(files) files were moved to the Trash.") }
                if let k = f.keep { kept += 1; job.say("Left in place: \(f.path): \(k)"); continue }
                var ok = true
                for x in try FileManager.default.contentsOfDirectory(atPath: lib + "/" + f.path) where !x.hasPrefix(".") {
                    do { try trash(lib + "/" + f.path + "/" + x) } catch { ok = false; job.say("Could not move \(f.path)/\(x): \(error.localizedDescription)") }
                }
                if ok { files += f.files; bytes += f.bytes; job.say("Moved \(f.path)") } else { failed += 1 }
            }
            for m in e.proxies + e.optimized where left.remove(m.path) != nil {
                if job.isCancelled { break events }
                if isOpen { throw AppError("Final Cut was opened: stopped. \(files) files were moved to the Trash.") }
                // once more, from the files as they are now
                var s = stat()
                let now = lstat(lib + "/" + m.path, &s) == 0 && s.st_mode & S_IFMT == S_IFREG
                    ? compare(lib, Entry(path: m.path, name: m.name, bytes: Int64(s.st_size), link: false, error: 0), (by[stem(m.name)] ?? []).map { o in
                        var o = o, t = stat(); o.error = stat(lib + "/" + o.path, &t) == 0 && t.st_size > 0 ? 0 : ENOENT; return o }, fresh: true) : nil
                guard m.state == .found, let now, now.state == .found else { kept += 1; job.say("Left in place: \(m.path): \(now?.why ?? "it is not there any more")"); continue }
                do { try trash(lib + "/" + m.path); files += 1; bytes += m.bytes; job.say("Moved \(m.path)") }
                catch { failed += 1; job.say("Could not move \(m.path): \(error.localizedDescription)") }
            }
        }
        if !job.isCancelled { kept += left.count; for p in left.sorted() { job.say("Left in place: \(p): not something that can be removed") } }
        return "Moved \(files) file\(files == 1 ? "" : "s") (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))) to the Trash"
            + (kept > 0 ? "; \(kept) left in place (see Details)" : "") + (failed > 0 ? "; \(failed) could not be moved" : "")
    }
}

extension API {
    func finalCutRequest(_ what: String, _ body: [String: Any]) throws -> String {
        guard let path = body["path"] as? String, let f = foundView().first(where: { $0.kind == "finalcut" && $0.path == path }) else { throw AppError("This library is not in Catalogs any more.") }
        if what == "remove" { return try removeFinalCut(f.added ?? "") }
        if what.isEmpty, f.here, let id = f.added { refreshFinalCut(id) }
        if what.isEmpty { return try JSON.string(FinalCut.library(f.path, name: f.name, place: f.place, here: f.here, added: f.added != nil)) }
        guard f.here else { throw AppError("\(f.name) can't be reached now (\(f.place)).") }
        switch what {
        case "reveal":
            let p = body["file"] as? String ?? ""
            // in the library, or an original outside it that a link leads to
            guard !p.split(separator: "/").contains("..") else { throw AppError("Unknown file.") }
            let full = p.hasPrefix("/") ? p : p.isEmpty ? path : path + "/" + p
            guard FileManager.default.fileExists(atPath: full) else { throw AppError("It is not there any more.") }
            reveal(URL(fileURLWithPath: full))
            return #"{"ok":true}"#
        case "outside": return try finalCutOutside(path)
        case "outside-move": return try moveFinalCutOutside(path, f.name, body)
        case "clean":
            let chosen = Set(body["files"] as? [String] ?? [])
            guard !chosen.isEmpty else { throw AppError("Choose something first.") }
            guard !FinalCut.isOpen else { throw AppError("Quit Final Cut Pro first.") }
            return try start("Moving to the Trash from \(f.name)", commit: { "Final Cut library \(f.name): \($0)" }) { job in try FinalCut.clean(path, chosen, job) }
        default: throw AppError("Unknown request finalcut/\(what)")
        }
    }
}
