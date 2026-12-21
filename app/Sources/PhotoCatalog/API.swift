import Foundation
import AppKit
import Photos

/// What the page asks for (`window.webkit.messageHandlers.api`, or `--api` from the command line).
final class API: @unchecked Sendable {
    let root: URL
    let cat: Catalog
    var git: Git { Git(root: root) }
    var onChange: () -> Void = {}
    /// Asks for a folder or file (main thread). (message, prompt, folders, file extensions, can create)
    var choose: (String, String, Bool, [String], Bool) -> URL? = { _, _, _, _, _ in nil }

    var reveal: (URL) -> Void = { _ in }

    private let jobLock = NSLock()
    private var job: Job?
    private var commitTimer: DispatchWorkItem?
    var bm: BackupManager?          // Shared.swift
    let tellLock = NSLock()

    /// `bm`: Backup Manager's data folder (its drives and folders are followed; `now`: before anything else).
    init(root: URL, bm: URL? = nil, now: Bool = false) {
        self.root = root
        cat = Catalog(root: root)
        migrate()
        self.bm = bm.map { BackupManager(root: $0) }
        if now, let b = self.bm { do { if try cat.follow(b) { migrate(); git.commit("Folders of Backup Manager") } } catch { cat.waiting.error = error.localizedDescription } }
    }

    /// Data written by 2.x (here, or brought by a Sync): Lightroom catalogs become an index of the folders.
    func migrate() {
        guard cat.migrateLightroom() else { return }
        _ = try? cat.normalize()
        git.commit("PhotoCatalog 3.0: Lightroom catalogs list the folders' photos")
    }

    // MARK: jobs

    /// Runs one long task at a time in the background; commits what it changed when it ends.
    func start(_ title: String, commit message: @escaping (String) -> String, _ work: @escaping (Job) throws -> String) throws -> String {
        jobLock.lock(); defer { jobLock.unlock() }
        if let j = job, !j.finished { throw AppError("\(j.title) is still running.") }
        let j = Job(title); job = j
        j.onTouched = { [weak self] in self?.note($0) }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: title)
            defer { ProcessInfo.processInfo.endActivity(activity) }
            do {
                let r = try work(j)
                j.flushTouched()
                if !cat.waiting.paths.isEmpty { tell(j) }
                j.lock.lock(); j.result = j.cancelled ? "Stopped. " + r : r; j.lock.unlock()
                git.commit(message(r))
            } catch {
                j.flushTouched()
                if !cat.waiting.paths.isEmpty { tell(j) }
                j.lock.lock(); j.error = error.localizedDescription; j.lock.unlock()
                git.commit(title + " (stopped by an error)")
            }
            j.lock.lock(); j.finished = true; j.lock.unlock()
            onChange()
        }
        onChange()
        return #"{"ok":true}"#
    }

    struct JobView: Encodable { var title: String; var done: Int; var total: Int; var detail: String; var log: [String]
        var finished: Bool; var error: String?; var result: String? }

    func jobView() -> JobView? {
        jobLock.lock(); let j = job; jobLock.unlock()
        guard let j else { return nil }
        j.lock.lock(); defer { j.lock.unlock() }
        return JobView(title: j.title, done: j.done, total: j.total, detail: j.detail, log: Array(j.log.suffix(200)), finished: j.finished, error: j.error, result: j.result)
    }

    var busy: Bool { jobLock.lock(); defer { jobLock.unlock() }; return job.map { !$0.finished } ?? false }

    /// Decisions are committed a few seconds after the last click.
    func commitSoon(_ message: String) {
        commitTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.git.commit(message) }
        commitTimer = w
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: w)
    }

    /// Commits what is pending (on quit).
    func flush() { commitTimer?.cancel(); git.commit("Decisions") }

    // MARK: views

    struct SourceView: Encodable {
        var source: Source; var place: String; var here: Bool; var onThisMac: Bool
        var photos: Int; var hashed: Int; var videos: Int
        var prepared: Int               // ready for Find duplicates (details read, fingerprints made)
        var lightroom: [String: Int]    // folder: catalog name → photos it lists inside the folder (known before importing)
        var inLightroom: Int            // folder: its photos a catalog lists
        var shared: Bool                // Backup Manager keeps its files
        var listed: Bool                // its list is on this Mac
        var partly: Bool                // some of its folders are left out
        var namesakes: [Lightroom.Namesake]     // folder: subfolders a catalog lists at another place (same names)
    }

    func sourcesView() -> [SourceView] {
        let twins = Lightroom.namesakes(cat)
        cat.lock.lock(); defer { cat.lock.unlock() }
        let lr = cat.lightroom.folder, insides = Lightroom.insideCounts(cat)
        return cat.sources.values.filter { cat.inUse($0) }.map { s in
            let m = cat.photos[s.id] ?? [:]
            let inside = insides[s.id] ?? [:]
            return SourceView(source: s, place: Place.label(s, nil), here: Place.sourceHere(s),
                              onThisMac: s.machine == Machine.name && (s.kind != .photos || s.user == Machine.user),
                              photos: m.count, hashed: m.values.filter { $0.hash != nil }.count, videos: m.values.filter { $0.video == true }.count,
                              prepared: m.values.filter { Importer.prepared(s, $0) }.count, lightroom: inside, inLightroom: s.kind == .folder ? m.keys.filter { lr[Catalog.id(s.id, $0)] != nil }.count : 0,
                              shared: s.bm != nil, listed: s.bm == nil || cat.shared[s.id] != nil, partly: s.excluded?.isEmpty == false,
                              namesakes: twins[s.id] ?? [])
        }.sorted { ($0.onThisMac ? 0 : 1, $0.source.name) < ($1.onThisMac ? 0 : 1, $1.source.name) }
    }

    struct GroupRow: Encodable { var id: Int; var n: Int; var discards: Int; var label: String; var score: Int; var signals: [String: Bool]; var video: Bool; var here: Int; var disks: Int
        var left: Int           // different files not discarded (the same file in several sources counts once)
        var catalogs: Int       // Lightroom catalogs and Photos libraries with a photo of it not discarded
        var accepted: Bool      // accepted as not duplicates (all kept, for good)
    }

    /// The Lightroom catalogs and Photos libraries these photos are in.
    func catalogCount(_ ids: [String]) -> Int {
        let lr = cat.lightroom.folder
        var c = Set<String>()
        for id in ids {
            if let s = cat.sources[Catalog.split(id).0], s.kind != .folder { c.insert(s.id) }
            for e in lr[id] ?? [] { c.insert(Catalog.split(e).0) }
        }
        return c.count
    }

    func groupsView() -> [GroupRow] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let twins = cat.twins
        return cat.groups.map { g in
            let ps = g.photos.compactMap { cat.photo($0) }
            let alive = g.photos.filter { cat.decisions[$0]?.action != "discard" }
            var names: [String] = []
            for (_, p) in ps { if let n = p.orig ?? p.name, !names.contains(n) { names.append(n) } }
            return GroupRow(id: g.id, n: g.photos.count, discards: g.photos.filter { cat.decisions[$0]?.action == "discard" }.count,
                            label: names.prefix(2).joined(separator: " / "), score: g.score, signals: g.signals,
                            video: ps.contains { $0.1.video == true }, here: ps.filter { Place.here($0.0, $0.1) }.count,
                            disks: Set(ps.map { Place.disk($0.0, $0.1) }).count, left: Duplicates.files(alive, twins), catalogs: catalogCount(alive),
                            accepted: cat.isAccepted(g.photos))
        }
    }

    struct PhotoView: Encodable { var id: String; var kind: String; var here: Bool; var place: String; var video: Bool
        var fields: [String: String]; var decision: String?; var done: String? }

    func groupView(_ gid: Int) throws -> [String: Any] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        guard let g = cat.groups.first(where: { $0.id == gid }) else { throw AppError("Unknown group.") }
        let twins = cat.twins
        let photos = g.photos.compactMap { id -> [String: Any]? in
            guard let (s, p) = cat.photo(id) else { return nil }
            var f: [String: String] = [:]
            for (k, _) in Fields.list { if let v = Fields.value(k, s, p) { f[k] = v } }
            return ["id": id, "kind": s.kind.rawValue, "here": Place.here(s, p), "place": Place.label(s, p), "video": p.video == true,
                    "fields": f, "decision": cat.decisions[id]?.action as Any, "done": cat.decisions[id]?.done as Any, "sent": p.sent as Any,
                    // a folder discard Clean leaves in place: the source that keeps the same file
                    "held": (s.kind == .folder && cat.decisions[id]?.action == "discard" ? Actions.keptElsewhere(cat, id, twins) : nil) as Any,
                    // the other sources that hold this very file
                    "same": (twins[id] ?? []).compactMap { cat.photo($0).map { "\(KindName.of($0.0.kind)) “\($0.0.name)”" } },
                    // what each Lightroom catalog listing it says
                    "lightroom": cat.lightroomEntries(id).map { l, e -> [String: Any] in
                        ["catalog": l.name, "rating": e.rating as Any, "pick": e.pick as Any, "color": e.color as Any,
                         "keywords": e.keywords as Any, "edited": e.edited as Any] }]
        }
        let alive = g.photos.filter { cat.decisions[$0]?.action != "discard" }
        return ["id": g.id, "signals": g.signals, "photos": photos, "left": Duplicates.files(alive, twins), "catalogs": catalogCount(alive),
                "accepted": cat.isAccepted(g.photos)]
    }

    func stats() -> [String: Any] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var k = 0, d = 0, db: Int64 = 0, outside = 0
        let grouped = Set(cat.groups.flatMap(\.photos))
        for x in cat.decisions.values where cat.photo(x.id) != nil {
            if x.action == "keep" { k += 1 } else if x.action == "discard" { d += 1; db += cat.photo(x.id)?.1.size ?? 0 }
            if x.action == "discard", x.done == nil, !grouped.contains(x.id) { outside += 1 }
        }
        return ["keep": k, "discard": d, "discard_bytes": db, "discard_outside": outside, "groups": cat.groups.count,
                "photos": cat.photos.filter { cat.sources[$0.key]?.kind != .lightroom }.values.reduce(0) { $0 + $1.count }, "sources": cat.sources.values.filter(cat.inUse).count]
    }

    func coverage() -> Coverage.Report {
        // when Find duplicates last ran, on any Mac (Sync rewrites the file, so its date says little)
        let found = (try? git.run("log", "-1", "--format=%ct", "--grep=^Find duplicates", "--", "groups.jsonl"))
            .flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.map { Date(timeIntervalSince1970: $0) }
        let saved = found ?? (cat.groups.isEmpty ? nil : (try? FileManager.default.attributesOfItem(atPath: cat.groupsFile.path))?[.modificationDate] as? Date)
        return Coverage.report(cat, groupsSaved: saved)
    }

    // MARK: requests

    func json(_ v: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]), as: UTF8.self) }

    func handle(method: String, path: String, body: [String: Any]) throws -> String {
        let r = path.split(separator: "/").map(String.init).dropFirst()   // drop "api"
        let parts = Array(r)
        switch (method, parts.first ?? "") {
        case ("GET", "state"):
            let st = git.status()
            return try json(["machine": Machine.name, "machine_chosen": Machine.chosenName != nil, "user": Machine.user,
                             "data_folder": root.path, "version": Update.currentVersion, "busy": busy,
                             "sync": ["repo": st.repo, "changes": st.changes, "ahead": st.ahead, "behind": st.behind, "branch": st.branch as Any],
                             "stats": stats()])
        case ("GET", "sources"): return try JSON.string(sourcesView())
        case ("GET", "job"): return try JSON.string(jobView())
        case ("POST", "job"): // cancel
            jobLock.lock(); job?.lock.lock(); job?.cancelled = true; job?.lock.unlock(); jobLock.unlock()
            return #"{"ok":true}"#
        case ("POST", "fetch"):
            let st = git.status(fetch: true)
            return try json(["changes": st.changes, "ahead": st.ahead, "behind": st.behind, "repo": st.repo])
        case ("POST", "sync"):
            guard !busy else { throw AppError("Wait until the running task ends.") }
            flush()
            let msg = try git.sync()
            reload()
            if (try? cat.normalize()) == true, git.commit("Tidy after Sync") { _ = try? git.run("push", "-q") }
            onChange()
            return try json(["message": msg])
        case ("POST", "discard-local"):
            guard !busy else { throw AppError("Wait until the running task ends.") }
            flush()
            let r = try git.discardLocal()
            reload()
            onChange()
            let what = [r.commits > 0 ? "\(r.commits) change\(r.commits == 1 ? "" : "s") not synced" : nil,
                        r.files > 0 ? "\(r.files) file\(r.files == 1 ? "" : "s") not saved" : nil].compactMap { $0 }.joined(separator: " and ")
            return try json(["message": what.isEmpty ? "Nothing to discard: this Mac has GitHub's version"
                             : "Took GitHub's version; \(what) dropped (kept in the data folder as git tag \(r.tag))"])
        case ("POST", "add"): return try addSource(body["kind"] as? String ?? "", path: body["path"] as? String)
        case ("GET", "found"): return try JSON.string(foundView())
        case ("POST", "found"): return try readFound(body["paths"] as? [String] ?? [])
        case ("POST", "videos"): return try videosRequest(parts.dropFirst().first ?? "", body)
        case (_, "shared"): return try sharedRequest(method, parts.dropFirst().first ?? "", body)
        case ("GET", "lightroom"): return try JSON.string(lightroomView())
        case ("POST", "lightroom-move"): return try lightroomMove(body)
        case ("POST", "lightroom-copy"):
            guard let sid = body["source"] as? String, cat.sources[sid]?.kind == .folder, let dir = body["dir"] as? String,
                  let lid = body["catalog"] as? String, let path = body["path"] as? String else { throw AppError("Unknown folder.") }
            let c = LightroomCopy(dir: dir, catalog: lid, path: path), on = body["copy"] as? Bool ?? true
            try cat.updateSource(sid) { s in
                var l = (s.copies ?? []).filter { $0 != c }; if on { l.append(c) }; s.copies = l.isEmpty ? nil : l
            }
            git.commit("\(cat.sources[sid]?.name ?? sid): \(dir.isEmpty ? "" : dir + " ")\(on ? "is" : "is not") a copy of \(path) (\(cat.sources[lid]?.name ?? lid))")
            onChange()
            return try json(["ok": true])
        case ("POST", "import"):
            guard let sid = body["source"] as? String, let s = cat.sources[sid] else { throw AppError("Unknown source.") }
            return s.bm != nil ? try scan(s) : try startImport(sid)
        case ("POST", "prepare"):
            return try start("Preparing for duplicates", commit: { "Prepare for duplicates: \($0)" }) { [self] job in
                try prepare(job, only: body["source"] as? String, download: body["download"] as? Bool ?? false)
            }
        case ("GET", "readiness"): return try json(readiness())
        case ("POST", "remove"):
            guard !busy else { throw AppError("Wait until the running task ends.") }
            guard let sid = body["source"] as? String, let s = cat.sources[sid] else { throw AppError("Unknown source.") }
            guard s.bm == nil || cat.shared[sid] == nil else { throw AppError("\(s.name) is one of Backup Manager's: leave it out instead.") }
            try cat.removeSource(sid)
            git.commit("Remove \(s.name) from the catalog")
            onChange()
            return #"{"ok":true}"#
        case ("POST", "relocate"):
            guard let sid = body["source"] as? String else { throw AppError("Unknown source.") }
            return try relocate(sid)
        case ("POST", "rename-source"):
            guard let sid = body["source"] as? String, let name = (body["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { throw AppError("No name.") }
            try cat.updateSource(sid) { $0.name = name }
            git.commit("Rename a source to \(name)")
            return #"{"ok":true}"#
        case ("POST", "find"):
            let sigs = (body["signals"] as? [String] ?? ["phash"]).filter { Duplicates.signals.contains($0) }
            guard !sigs.isEmpty else { throw AppError("Choose at least one signal.") }
            // without their lists these photos would drop out of the groups
            let un = unlisted
            guard un.isEmpty else { throw AppError("Backup Manager's list of \(un.map(\.name).joined(separator: ", ")) is not on this Mac: sync Backup Manager first, or remove the folder on the Photos tab.") }
            let and = (body["logic"] as? String) == "AND", keep = body["keep_resolved"] as? Bool ?? true, first = body["prepare"] as? Bool ?? false
            return try start(first ? "Preparing and finding duplicates" : "Finding duplicates", commit: { "Find duplicates (\(sigs.joined(separator: and ? " AND " : " OR "))): \($0)" }) { [self] job in
                var pre = ""
                if first { pre = try prepare(job, only: nil, download: false) + "; "; if job.isCancelled { return pre + "find not run" } }
                job.detail = "Comparing…"
                let (g, p) = try Duplicates.find(cat, signals: sigs, and: and, keepResolved: keep, job: job)
                return pre + "\(g) groups, \(p) photos"
            }
        case ("GET", "groups"): return try JSON.string(groupsView())
        case ("GET", "group"):
            guard parts.count > 1, let id = Int(parts[1]) else { throw AppError("Bad group.") }
            return try json(groupView(id))
        case ("GET", "stats"): return try json(stats())
        case ("GET", "fields"): return try json(Fields.list.map { ["value": $0.0, "label": $0.1, "kind": Fields.kind($0.0)] })
        case ("POST", "decide"):
            let ids = body["ids"] as? [String] ?? []
            let action = body["action"] as? String
            cat.lock.lock()
            for id in ids { Duplicates.decide(cat, id, action == "keep" || action == "discard" ? action : nil) }
            try cat.saveDecisions()
            cat.lock.unlock()
            commitSoon("Decisions")
            return try json(stats())
        case ("POST", "accept"):
            // not duplicates: keep every photo of the group (by hand) and leave the group out for good; undo: take that back
            guard let gid = body["group"] as? Int, let g = cat.groups.first(where: { $0.id == gid }) else { throw AppError("Unknown group.") }
            let undo = body["undo"] as? Bool ?? false
            cat.lock.lock()
            if !undo { for id in g.photos { Duplicates.decide(cat, id, "keep") } }
            do { try cat.setAccepted(g.photos, !undo); try cat.saveDecisions() } catch { cat.lock.unlock(); throw error }
            cat.lock.unlock()
            git.commit(undo ? "Group \(gid) is a duplicate group again" : "Keep all \(g.photos.count) photos of group \(gid): not duplicates")
            return try json(stats())
        case ("POST", "reset-decisions"):
            cat.lock.lock()
            // with no groups given: every decision not handled yet, those of photos outside the groups included
            let only = (body["groups"] as? [Int]).map(Set.init)
            let ids = Set(cat.groups.filter { only == nil || only!.contains($0.id) }.flatMap(\.photos))
            // the photos accepted as not duplicates stay kept
            let keptForGood = Set(cat.accepted.values.filter { $0.deleted != true }.flatMap(\.photos))
            cat.decisions = cat.decisions.filter { $0.value.done != nil || (only != nil && !ids.contains($0.key)) || keptForGood.contains($0.key) }
            try cat.saveDecisions()
            cat.lock.unlock()
            git.commit("Clear decisions")
            return try json(stats())
        case ("POST", "auto"):
            let st = Duplicates.Step(action: body["action"] as? String ?? "", field: body["field"] as? String, op: body["op"] as? String,
                                     value: (body["value"] ?? body["pattern"]) as? String, negate: body["negate"] as? Bool)
            let n = try Duplicates.auto(cat, st, only: (body["groups"] as? [Int]).map(Set.init))
            git.commit("Rule \(st.action): \(n) photos")
            return try json(["changed": n])
        case ("POST", "flow"):
            // one flow {steps, groups, finish}, or a sequence {runs: [{steps, groups, finish}]}; replace: once, first
            func run(_ b: [String: Any]) throws -> Duplicates.Run {
                Duplicates.Run(steps: try JSON.decoder.decode([Duplicates.Step].self, from: JSONSerialization.data(withJSONObject: b["steps"] ?? [])),
                               only: (b["groups"] as? [Int]).map(Set.init), finish: b["finish"] as? Bool ?? false)
            }
            let runs = try (body["runs"] as? [[String: Any]])?.map(run) ?? [run(body)]
            let name = (body["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let r = try Duplicates.runFlows(cat, runs, replace: body["replace"] as? Bool ?? true)
            let n = r.runs.reduce(0) { $0 + $1.steps.reduce(0, +) + $1.finish }
            git.commit((body["runs"] != nil ? "Sequence" : "Flow") + (name.map { " “\($0)”" } ?? "") + ": \(n) decisions" + (r.cleared > 0 ? ", \(r.cleared) earlier rule decisions replaced" : ""))
            let views = r.runs.map { ["steps": $0.steps, "finish": $0.finish] as [String: Any] }
            return try json(body["runs"] != nil ? ["cleared": r.cleared, "runs": views] : ["cleared": r.cleared, "steps": r.runs[0].steps, "finish": r.runs[0].finish])
        // the flow being edited on this Mac (not synced; presets are)
        case ("GET", "draft"): return UserDefaults.standard.string(forKey: "reviewFlow") ?? "null"
        case ("POST", "draft"):
            UserDefaults.standard.set(try json(body), forKey: "reviewFlow")
            return #"{"ok":true}"#
        case ("POST", "check-step"):
            try Duplicates.check(try JSON.decoder.decode(Duplicates.Step.self, from: JSONSerialization.data(withJSONObject: body)))
            return #"{"ok":true}"#
        case ("GET", "presets"): return try JSON.string(cat.presets.values.filter { $0.deleted != true }.sorted { $0.name.lowercased() < $1.name.lowercased() })
        case ("POST", "presets"):
            var pr = try JSON.decoder.decode(Preset.self, from: JSONSerialization.data(withJSONObject: body))
            pr.name = pr.name.trimmingCharacters(in: .whitespaces)
            guard !pr.name.isEmpty else { throw AppError("Give the preset a name.") }
            if pr.deleted != true {
                for st in pr.steps { try Duplicates.check(st) }
                for n in pr.presets ?? [] where cat.presets[n].map({ $0.deleted == true || $0.presets != nil }) ?? true {
                    throw AppError("A sequence can only run saved presets: “\(n)” is not one.")
                }
            }
            pr.at = isoNow()
            try cat.savePreset(pr)
            git.commit((pr.deleted == true ? "Delete" : "Save") + (pr.presets != nil ? " the sequence " : " the preset ") + pr.name)
            return #"{"ok":true}"#
        case ("GET", "coverage"): return try JSON.string(coverage())
        case ("POST", "add-to-photos"):
            guard let sid = body["source"] as? String, let s = cat.sources[sid], s.kind == .folder else { throw AppError("Unknown folder source.") }
            guard Place.sourceHere(s) else { throw AppError("\(s.name) is on \(Place.label(s, nil)): do this there.") }
            let dirs = (body["dirs"] as? [String]).map(Set.init)
            let ids = (coverage().loose.first { $0.source == sid }?.folders ?? []).filter { dirs == nil || dirs!.contains($0.dir) }.flatMap(\.ids)
            let album = ((body["album"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let a = album.isEmpty ? "Added by PhotoCatalog" : album
            return try start("Adding photos of \(s.name) to Photos", commit: { "Add photos of \(s.name) to Photos: \($0)" }) { [cat] job in
                try Coverage.addToPhotos(cat, ids: ids, album: a, job: job)
            }
        case ("POST", "lightroom-open"):
            // folders in no catalog, to import in Lightroom (it can't be asked to import): their paths on the
            // clipboard, shown in Finder (drag them onto Lightroom), Lightroom opened (on the catalog chosen)
            guard let sid = body["source"] as? String, let s = cat.sources[sid], s.kind == .folder else { throw AppError("Unknown folder source.") }
            guard Place.sourceHere(s) else { throw AppError("\(s.name) is on \(Place.label(s, nil)): do this there.") }
            let dirs = (body["dirs"] as? [String]).map(Set.init)
            let chosen = (coverage().loose.first { $0.source == sid }?.folders ?? []).filter { dirs == nil || dirs!.contains($0.dir) }
            guard !chosen.isEmpty else { throw AppError("No folder chosen.") }
            let paths = chosen.map { ($0.dir.isEmpty ? s.path : (s.path as NSString).appendingPathComponent($0.dir)) }
            let lrcat = (body["catalog"] as? String).flatMap { cat.sources[$0] }.flatMap { $0.kind == .lightroom && Place.sourceHere($0) ? $0 : nil }
            let r = try runCommand("/usr/bin/open", ["-a", "Adobe Lightroom Classic"] + (lrcat.map { [$0.path] } ?? []))
            guard r.status == 0 else { throw AppError("Lightroom Classic could not be opened: is it installed on this Mac?") }
            DispatchQueue.main.async { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string) }
            reveal(URL(fileURLWithPath: paths.count == 1 ? paths[0] : s.path))
            return try json(["folders": paths.count, "photos": chosen.reduce(0) { $0 + $1.photos }, "catalog": lrcat?.name as Any])
        case ("POST", "reveal-folder"):
            guard let sid = body["source"] as? String, let s = cat.sources[sid], s.kind == .folder, Place.sourceHere(s) else { throw AppError("The folder is not on this Mac.") }
            let u = URL(fileURLWithPath: s.path).appendingPathComponent(body["dir"] as? String ?? "").standardizedFileURL
            guard u.path == s.path || u.path.hasPrefix(s.path + "/") else { throw AppError("Not a folder of \(s.name).") }
            guard FileManager.default.fileExists(atPath: u.path) else { throw AppError("\(u.path) is no longer there.") }
            reveal(u)
            return #"{"ok":true}"#
        case ("GET", "pending"): return try JSON.string(Actions.pending(cat))
        case ("POST", "clean"): return try clean(body)
        case ("POST", "export"):
            let keptOnly = body["kept_only"] as? Bool ?? false
            guard let dest = choose("Choose the folder to copy the photos into (by date: YYYY/MM/DD)", "Export Here", true, [], true) else { return #"{"cancelled":true}"# }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            try leaveOutDestination(dest)
            return try start("Exporting", commit: { _ in "Export" }) { [cat] job in try Actions.export(cat, keptOnly: keptOnly, to: dest, job: job) }
        case ("POST", "reveal"):
            guard let id = body["id"] as? String, let (s, p) = cat.photo(id), Place.here(s, p), let f = Place.file(s, p),
                  FileManager.default.fileExists(atPath: f) else { throw AppError("The file is not on this Mac.") }
            reveal(URL(fileURLWithPath: f))
            return #"{"ok":true}"#
        case ("GET", "update"): return try JSON.string(Update.check())
        case ("POST", "update"):
            flush()
            let u = Update.check()
            guard u.newer else { throw AppError("No newer version to install.") }
            Update.relaunch(try Update.install(u))
            return #"{"ok":true}"#
        default: throw AppError("Unknown request \(method) \(path)")
        }
    }

    /// `path`: a folder given by the page (a Lightroom catalog's folder that is in no source), else chosen.
    /// Lists a folder or Photos library (fast: no picture is opened), or reads a Lightroom catalog.
    func startImport(_ sid: String) throws -> String {
        guard let s = cat.sources[sid] else { throw AppError("Unknown source.") }
        let verb = s.kind == .lightroom ? "Read" : "List"
        return try start("\(verb == "Read" ? "Reading" : "Listing") \(s.name)", commit: { "\(verb) \(s.name): \($0)" }) { [cat] job in
            var text: String
            switch s.kind {
            case .folder: text = try Importer.listFolder(s, cat: cat, task: job).text
            case .lightroom: text = try Lightroom.read(s, cat: cat, task: job)
            case .library: text = try Library.importLibrary(s, cat: cat, task: job).text
            case .photos: text = try Importer.importPhotos(s, cat: cat, task: job).text
            }
            if s.kind != .lightroom, !job.isCancelled {
                let n = cat.adoptLightroomDecisions()
                if n > 0 { try cat.saveDecisions(); text += "; \(n) earlier Lightroom decisions moved to its photos" }
            }
            if !job.isCancelled { try cat.updateSource(sid) { $0.imported = isoNow() } }
            return text
        }
    }

    /// Prepares for Find duplicates the photos not prepared yet that this Mac can reach (all sources, or one):
    /// details read and fingerprints made. Stops and continues where it stopped.
    @discardableResult
    func prepare(_ job: Job, only: String?, download: Bool) throws -> String {
        let list = cat.sources.values.filter { $0.kind != .lightroom && (only == nil || $0.id == only) && Place.sourceHere($0) }.sorted { $0.name < $1.name }
        var done = 0, failed = 0, names: [String] = []
        for s in list where !job.isCancelled {
            let n = (cat.photos[s.id] ?? [:]).values.filter { !Importer.prepared(s, $0) }.count
            guard n > 0 else { continue }
            job.say("\(s.name): \(n) photos to prepare")
            job.detail = s.name
            let r: ImportResult
            switch s.kind {
            case .folder: r = Importer.prepareFolder(s, cat: cat, task: job)
            case .library: r = try Library.prepareLibrary(s, cat: cat, task: job)
            case .photos: r = try Importer.preparePhotos(s, cat: cat, task: job, download: download)
            case .lightroom: continue
            }
            done += n - (job.isCancelled ? (cat.photos[s.id] ?? [:]).values.filter { !Importer.prepared(s, $0) }.count : 0)
            failed += r.failed; names.append(s.name)
        }
        return done == 0 ? "nothing to prepare" : "\(done) photos prepared (\(names.joined(separator: ", ")))" + (failed > 0 ? ", \(failed) compared by their details only" : "")
    }

    /// How many photos are ready for Find duplicates, and how many can be prepared here.
    func readiness() -> [String: Any] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var total = 0, ready = 0, here = 0, away = 0
        for (sid, m) in cat.photos {
            guard let s = cat.sources[sid], s.kind != .lightroom else { continue }
            let canHere = Place.sourceHere(s)
            for p in m.values {
                total += 1
                if Importer.prepared(s, p) { ready += 1 } else if canHere { here += 1 } else { away += 1 }
            }
        }
        return ["photos": total, "prepared": ready, "here": here, "elsewhere": away]
    }

    func addSource(_ kind: String, path: String? = nil) throws -> String {
        var s = Source(id: "S" + String(UUID().uuidString.prefix(8)).lowercased(), kind: .folder, path: "", name: "", machine: Machine.name,
                       user: Machine.user, added: isoNow())
        switch kind {
        case "folder":
            var isDir: ObjCBool = false
            if let path, !(FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue) { throw AppError("\(path) is not on this Mac now.") }
            guard let u = path.map({ URL(fileURLWithPath: $0) }) ?? choose("Choose a folder with photos", "Add", true, [], false) else { return #"{"cancelled":true}"# }
            s.path = u.standardizedFileURL.path; s.name = u.lastPathComponent
            if let r = try addShared(s.path) { return r }
            if let v = Place.volume(s.path) { s.machine = nil; s.name += " (\(v))" }
        case "lightroom":
            guard let u = choose("Choose a Lightroom Classic catalog (.lrcat)", "Add", false, ["lrcat"], false) else { return #"{"cancelled":true}"# }
            s.kind = .lightroom; s.path = u.standardizedFileURL.path; s.name = u.deletingPathExtension().lastPathComponent
            if Place.volume(s.path) != nil { s.machine = nil }
        case "library":
            guard let u = choose("Choose a Photos library (.photoslibrary), on this Mac or on a drive", "Add", false, ["photoslibrary"], false) else { return #"{"cancelled":true}"# }
            guard FileManager.default.fileExists(atPath: u.appendingPathComponent("database/Photos.sqlite").path) else {
                throw AppError("\(u.lastPathComponent) is not a Photos library PhotoCatalog can read (no database/Photos.sqlite).")
            }
            s.kind = .library; s.path = u.standardizedFileURL.path; s.name = u.deletingPathExtension().lastPathComponent
            if let v = Place.volume(s.path) { s.machine = nil; s.name += " (\(v))" }
        case "photos":
            s.kind = .photos; s.name = "Photos (\(Machine.name), \(Machine.user))"
        default: throw AppError("Unknown kind of source.")
        }
        if let same = cat.sources.values.first(where: { $0.kind == s.kind && $0.path == s.path && $0.machine == s.machine && ($0.kind != .photos || $0.user == s.user) }) {
            throw AppError("\(same.name) is already in the catalog: import it again to update it.")
        }
        try cat.addSource(s)
        git.commit("Add \(s.name) (\(Place.label(s, nil)))")
        if Place.sourceHere(s) { _ = try? startImport(s.id) }     // listed (or read) at once: fast
        onChange()
        return try JSON.string(s)
    }

    /// A folder or Photos library that was moved: point its source at the new place, without importing it again.
    /// Refused unless the photos are found there (a sample of them).
    func relocate(_ sid: String) throws -> String {
        guard !busy else { throw AppError("Wait until the running task ends.") }
        guard let s = cat.sources[sid], s.kind == .folder || s.kind == .library else { throw AppError("Only a folder or a Photos library can be moved.") }
        guard s.bm == nil else { throw AppError("\(s.name) is one of Backup Manager's folders: it follows what Backup Manager lists.") }
        let lib = s.kind == .library
        guard let u = choose(lib ? "Choose where the Photos library \(s.name) is now" : "Choose the folder where the photos of \(s.name) are now", "Choose", !lib, lib ? ["photoslibrary"] : [], false)
        else { return #"{"cancelled":true}"# }
        let path = u.standardizedFileURL.path
        guard path != s.path else { throw AppError("\(s.name) is already there.") }
        if let other = cat.sources.values.first(where: { $0.id != sid && $0.kind == s.kind && $0.path == path && $0.machine == Place.machine(for: path) }) {
            throw AppError("\(path) is already the source \(other.name).")
        }
        // the photos must be there: check a sample (library photos only in iCloud have no file and are skipped)
        var moved = s; moved.path = path; moved.machine = Place.machine(for: path)
        let ps = Array((cat.photos[sid] ?? [:]).values)
        let sample = ps.count <= 300 ? ps : (0..<300).map { ps[$0 * ps.count / 300] }
        let files = sample.compactMap { Place.file(moved, $0) }
        let found = files.filter { FileManager.default.fileExists(atPath: $0) }.count
        if !files.isEmpty && found == 0 { throw AppError("None of the photos of \(s.name) are in \(path). Choose the folder that took its place.") }
        // a name made from the old place follows it
        func auto(_ p: String) -> String {
            let n = lib ? ((p as NSString).lastPathComponent as NSString).deletingPathExtension : (p as NSString).lastPathComponent
            return Place.volume(p).map { "\(n) (\($0))" } ?? n
        }
        let name = s.name == auto(s.path) ? auto(path) : s.name
        let catalogs = s.kind == .folder ? Lightroom.entriesInside(cat, folder: s) : []
        try cat.relocateSource(sid, to: path, machine: moved.machine, name: name)
        git.commit("Move \(s.name) to \(path) (\(Place.label(moved, nil)))")
        onChange()
        let missing = files.count - found
        return try json(["name": name, "checked": files.count, "missing": missing, "old": s.path, "new": path,
                         "lightroom": catalogs.map { ["source": $0.0.id, "name": $0.0.name, "photos": $0.1, "here": Place.sourceHere($0.0)] as [String: Any] }])
    }

    /// After a folder moved (`old` → the folder source's path now): the Lightroom catalogs that list it point to the
    /// new place too (backed up first when asked), then are read again.
    func lightroomMove(_ body: [String: Any]) throws -> String {
        guard let sid = body["source"] as? String, let f = cat.sources[sid], f.kind == .folder, let old = body["old"] as? String else { throw AppError("Unknown folder.") }
        let ids = body["catalogs"] as? [String] ?? [], backup = body["backup"] as? Bool ?? true
        let ls = ids.compactMap { cat.sources[$0] }.filter { $0.kind == .lightroom }
        guard !ls.isEmpty else { throw AppError("No Lightroom catalog chosen.") }
        for l in ls { guard Place.sourceHere(l) else { throw AppError("\(l.name) is on \(Place.label(l, nil)): do this where it is.") }; try Lightroom.checkClosed(l.path) }
        let new = (body["new"] as? String) ?? f.path
        return try start("Updating Lightroom catalogs", commit: { body["new"] != nil ? "\(old) moved to \(new): \($0)" : "\(f.name) moved: Lightroom catalogs updated: \($0)" }) { [cat] job in
            var out: [String] = []
            for l in ls {
                _ = try Lightroom.prepare(l.path, backup: backup, job: job)
                let n = try Lightroom.moveFolder(l.path, from: old, to: new)
                job.say("\(l.name): \(n) folders now point to \(new)")
                try cat.moveLightroomEntries(l.id, from: old, to: new)
                job.say(try Lightroom.read(l, cat: cat, task: job))
                try cat.updateSource(l.id) { $0.imported = isoNow() }
                out.append("\(l.name) (\(n) folders)")
            }
            return out.joined(separator: ", ")
        }
    }

    struct CatalogView: Encodable { var source: Source; var place: String; var here: Bool; var photos: Int
        var inFolders: Int; var marked: Int; var missing: [Lightroom.Missing] }

    func lightroomView() -> [CatalogView] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        return cat.sources.values.filter { $0.kind == .lightroom }.sorted { $0.name < $1.name }.map { l in
            let m = Lightroom.missing(cat, l)
            return CatalogView(source: l, place: Place.label(l, nil), here: Place.sourceHere(l), photos: cat.photos[l.id]?.count ?? 0,
                               inFolders: m.inFolders, marked: m.marked, missing: m.missing)
        }
    }

    func clean(_ body: [String: Any]) throws -> String {
        guard let sid = body["source"] as? String, let s = cat.sources[sid] else { throw AppError("Unknown source.") }
        let name = (body["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        switch s.kind {
        case .folder:
            guard let dest = choose("Choose where to move the discarded photos of \(s.name) (by date: YYYY/MM/DD)", "Move Here", true, [], true) else { return #"{"cancelled":true}"# }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            try leaveOutDestination(dest, from: s)
            let mark = name.isEmpty ? nil : Actions.Mark(name: name, keyword: (body["mode"] as? String) == "keyword", backup: body["backup"] as? Bool ?? true)
            return try start("Moving discards of \(s.name)", commit: { "Clean \(s.name): \($0)" }) { [cat, bm] job in try Actions.moveFolderDiscards(cat, source: sid, to: dest, mark: mark, bm: bm, job: job) }
        case .photos, .library:
            let album = name.isEmpty ? "PhotoCatalog Discards" : name
            return try start("Adding discards to “\(album)”", commit: { "Clean \(s.name): \($0)" }) { [cat, bm] job in try Actions.addToAlbum(cat, source: sid, album: album, bm: bm, job: job) }
        case .lightroom:
            let keyword = (body["mode"] as? String) == "keyword"
            let n = name.isEmpty ? "PhotoCatalog Discards" : name
            let backup = body["backup"] as? Bool ?? true
            return try start("Marking discards in \(s.name)", commit: { "Clean \(s.name): \($0)" }) { [cat] job in try Actions.markInLightroom(cat, source: sid, name: n, keyword: keyword, backup: backup, job: job) }
        }
    }

    // MARK: previews

    private var previews: [String: Data] = [:]
    private var previewOrder: [String] = []
    private let previewLock = NSLock()

    /// A JPEG of the photo (≤ 480 px), when this Mac can reach it.
    func preview(_ id: String) -> Data? {
        previewLock.lock(); if let d = previews[id] { previewLock.unlock(); return d }; previewLock.unlock()
        guard let (s, p) = cat.photo(id), Place.here(s, p) else { return nil }
        var d: Data?
        if s.kind == .photos {
            if (try? Importer.photosAccess()) != nil, let a = PHAsset.fetchAssets(withLocalIdentifiers: [p.key], options: nil).firstObject,
               let img = Importer.image(a, .default(), size: 480, network: false) { d = Media.jpeg(img) }
        } else if s.kind == .library, let f = Library.previewFile(s, p) { d = Media.preview(path: f)
        } else if let f = Place.file(s, p) { d = Media.preview(path: f) }
        if let d {
            previewLock.lock(); previews[id] = d; previewOrder.append(id)
            if previewOrder.count > 400 { previews[previewOrder.removeFirst()] = nil }
            previewLock.unlock()
        }
        return d
    }
}
