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
    private var takingIn = false    // Sync.swift: the catalog is being read again
    private(set) var sync: AutoSync!
    private var commitTimer: DispatchWorkItem?
    var bm: BackupManager?          // Shared.swift
    let tellLock = NSLock()
    // FileDuplicates.swift: what was read of Backup Manager's lists, by drive, while they don't change
    let fileDupLock = NSLock()
    var fileDupCache: [String: (stamp: String, groups: [FileDuplicates.Group])] = [:]
    var fileOtherCache: [String: (stamp: String, groups: [FileDuplicates.Group])] = [:]
    var fileDupListed: (version: Int, files: [String: String])?
    var fileDupUse: (version: Int, use: FileDuplicates.LightroomUse)?
    private var photoCounted = (version: -1, n: (catalogs: 0, all: 0))

    /// `bm`: Backup Manager's data folder (its drives and folders are followed; `now`: before anything else).
    init(root: URL, bm: URL? = nil, now: Bool = false) {
        self.root = root
        Git(root: root).recover()
        cat = Catalog(root: root)
        sync = AutoSync(self)
        migrate()
        self.bm = bm.map { BackupManager(root: $0) }
        if now, let b = self.bm { do { if try cat.follow(b) { migrate(); git.commit("Folders of Backup Manager") } } catch { cat.waiting.error = error.localizedDescription } }
    }

    /// Data written by 2.x (here, or brought by a Sync): Lightroom catalogs become an index of the folders. By 3.x: folders
    /// added by hand go to a local catalog.
    func migrate() {
        if cat.migrateLightroom() {
            _ = try? cat.normalize()
            git.commit("PhotoCatalog 3.0: Lightroom catalogs list the folders' photos")
        }
        if (try? cat.startCatalogs()) == true { git.commit("PhotoCatalog 4.0: photos belong to catalogs") }
    }

    // MARK: jobs

    /// Runs one long task at a time in the background; commits what it changed when it ends.
    func start(_ title: String, commit message: @escaping (String) -> String, _ work: @escaping (Job) throws -> String) throws -> String {
        jobLock.lock(); defer { jobLock.unlock() }
        if let j = job, !j.finished { throw AppError("\(j.title) is still running.") }
        if takingIn { throw AppError("Changes from another Mac are being read: try again in a moment.") }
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
            sync.taskEnded()
        }
        onChange()
        return #"{"ok":true}"#
    }

    /// No task runs until `release` (Sync reads the catalog again). False when one is running.
    func claim() -> Bool {
        jobLock.lock(); defer { jobLock.unlock() }
        if takingIn || job.map({ !$0.finished }) == true { return false }
        takingIn = true; return true
    }
    func release() { jobLock.lock(); takingIn = false; jobLock.unlock() }

    struct JobView: Encodable { var title: String; var done: Int; var total: Int; var detail: String; var log: [String]
        var finished: Bool; var error: String?; var result: String? }

    func jobView() -> JobView? {
        jobLock.lock(); let j = job; jobLock.unlock()
        guard let j else { return nil }
        j.lock.lock(); defer { j.lock.unlock() }
        return JobView(title: j.title, done: j.done, total: j.total, detail: j.detail, log: Array(j.log.suffix(200)), finished: j.finished, error: j.error, result: j.result)
    }

    var busy: Bool { jobLock.lock(); defer { jobLock.unlock() }; return takingIn || job.map { !$0.finished } ?? false }

    var taskRunning: Bool { jobLock.lock(); defer { jobLock.unlock() }; return job.map { !$0.finished } ?? false }

    /// Decisions are committed a few seconds after the last click.
    func commitSoon(_ message: String) {
        commitTimer?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.git.commit(message); self?.sync.onStatus() }
        commitTimer = w
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: w)
    }

    /// Commits what is pending (on quit).
    func flush() { commitTimer?.cancel(); git.commit("Decisions") }

    // MARK: views

    struct GroupRow: Encodable { var id: Int; var n: Int; var discards: Int; var label: String; var score: Int; var signals: [String: Bool]; var video: Bool; var here: Int; var disks: Int
        var left: Int           // different files not discarded (the same file in several sources counts once)
        var catalogs: Int       // catalogs with a photo of it not discarded
        var accepted: Bool      // accepted as not duplicates (all kept, for good)
        var unchecked: Int      // photos with no fingerprint: their picture is not compared
        var match: Int?         // photos whose picture another one of the group has
    }

    /// How many catalogs these photos are in.
    func catalogCount(_ ids: [String]) -> Int {
        Set(ids.flatMap { cat.catalogs(of: $0) }).count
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
                            accepted: cat.isAccepted(g.photos), unchecked: ps.filter { $0.1.hash == nil }.count, match: g.match)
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
                "accepted": cat.isAccepted(g.photos), "unchecked": g.photos.filter { cat.photo($0)?.1.hash == nil }.count, "match": g.match as Any]
    }

    func stats() -> [String: Any] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        var k = 0, d = 0, db: Int64 = 0, outside = 0
        let grouped = Set(cat.groups.flatMap(\.photos))
        for x in cat.decisions.values where cat.photo(x.id) != nil && cat.isUsed(x.id) {
            if x.action == "keep" { k += 1 } else if x.action == "discard" { d += 1; db += cat.photo(x.id)?.1.size ?? 0 }
            if x.action == "discard", x.done == nil, !grouped.contains(x.id), cat.photo(x.id)?.1.video != true { outside += 1 }
        }
        return ["keep": k, "discard": d, "discard_bytes": db, "discard_outside": outside, "groups": cat.groups.count,
                "photos": photoCount().catalogs, "all_photos": photoCount().all]
    }

    /// Photos in the catalogs, and with those in none (All photos), each once.
    private func photoCount() -> (catalogs: Int, all: Int) {
        if photoCounted.version != cat.version {
            var n = 0, loose = 0
            for x in cat.all() { if cat.isMember(x.0) { n += 1 } else if cat.isLoose(x.0) { loose += 1 } }
            photoCounted = (cat.version, (n, n + loose))
        }
        return photoCounted.n
    }

    func coverage() -> Coverage.Report {
        let file = (try? FileManager.default.attributesOfItem(atPath: cat.groupsFile.path))?[.modificationDate] as? Date
        let saved = cat.search?.at ?? (cat.groups.isEmpty ? nil : file.map(Coverage.isoString))
        return Coverage.report(cat, groupsSaved: saved)
    }

    // MARK: requests

    func json(_ v: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]), as: UTF8.self) }

    func handle(method: String, path: String, body: [String: Any]) throws -> String {
        let r = path.split(separator: "/").map(String.init).dropFirst()   // drop "api"
        let parts = Array(r)
        switch (method, parts.first ?? "") {
        case ("GET", "state"):
            return try json(["machine": Machine.name, "machine_chosen": Machine.chosenName != nil, "user": Machine.user,
                             "data_folder": root.path, "version": Update.currentVersion, "busy": busy,
                             "sync": sync.view(),
                             "search": cat.search.map { ["at": $0.at, "catalogs": ($0.catalogs ?? []).map(cat.catalogName)] as [String: Any] } as Any,
                             "stats": stats()])
        case ("GET", "catalogs"): return try JSON.string(catalogRows())
        case ("POST", "file-duplicates"): return try fileDuplicatesRequest(parts.dropFirst().first ?? "", body)
        case ("POST", "lightroom-files"): return try lightroomFilesRequest(parts.dropFirst().first ?? "", body)
        case ("POST", "finalcut"): return try finalCutRequest(parts.dropFirst().first ?? "", body)
        case ("POST", "catalog"): return try catalogRequest(parts.dropFirst().first ?? "", body)
        case (_, "explore"): return try exploreRequest(method, parts.dropFirst().first ?? "", body)
        case ("GET", "job"): return try JSON.string(jobView())
        case ("POST", "job"): // cancel
            jobLock.lock(); job?.lock.lock(); job?.cancelled = true; job?.lock.unlock(); jobLock.unlock()
            return #"{"ok":true}"#
        case ("POST", "fetch"):
            if SyncMode.current == .off { sync.fetch() }      // else the automatic Sync does
            return try json(sync.view())
        case ("POST", "sync"):
            if parts.count > 1 { try sync.event(parts[1]); return try json(sync.view()) }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            return try json(["message": sync.sync()])
        case ("POST", "discard-local"):
            guard !busy else { throw AppError("Wait until the running task ends.") }
            flush()
            let r = try sync.discardLocal()
            let what = [r.commits > 0 ? "\(r.commits) change\(r.commits == 1 ? "" : "s") not synced" : nil,
                        r.files > 0 ? "\(r.files) file\(r.files == 1 ? "" : "s") not saved" : nil].compactMap { $0 }.joined(separator: " and ")
            return try json(["message": what.isEmpty ? "Nothing to discard: this Mac has GitHub's version"
                             : "Took GitHub's version; \(what) dropped (kept in the data folder as git tag \(r.tag))"])
        case ("POST", "add"): return try addSource(body["kind"] as? String ?? "", path: body["path"] as? String)
        case ("GET", "found"): return try JSON.string(foundView())
        case ("POST", "found"): return try readFound(body["paths"] as? [String] ?? [])
        case ("POST", "videos"): return try videosRequest(parts.dropFirst().first ?? "", body)
        case (_, "shared"): return try sharedRequest(method, parts.dropFirst().first ?? "", body)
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
            // `fingerprints` false: only the details (quick); `places`: only on these drives or Macs, as `readiness` names them
            let prints = body["fingerprints"] as? Bool ?? true
            let places = (body["places"] as? [String]).map(Set.init)
            let on = places.map { p in Set(cat.sources.values.filter { p.contains(Place.label($0, nil)) }.map(\.id)) }
            return try start(prints ? "Making fingerprints" : "Reading details", commit: { "Prepare for duplicates: \($0)" }) { [self] job in
                try prepare(job, catalogs: body["catalogs"] as? [String], download: body["download"] as? Bool ?? false, fingerprints: prints, sources: on)
            }
        case ("POST", "readiness"): return try json(readiness(body["catalogs"] as? [String]))
        case ("POST", "remove"):
            guard !busy else { throw AppError("Wait until the running task ends.") }
            guard let sid = body["source"] as? String, let s = cat.sources[sid] else { throw AppError("Unknown source.") }
            guard s.bm == nil || cat.shared[sid] == nil else { throw AppError("\(s.name) is one of Backup Manager's: leave it out instead.") }
            try cat.removeSource(sid)
            try cat.dropUnusedFolders(); try cat.pruneGroups()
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
            guard un.isEmpty else { throw AppError("Backup Manager's list of \(un.map(\.name).joined(separator: ", ")) is not on this Mac: sync Backup Manager first, or take its folders out of the catalogs.") }
            let and = (body["logic"] as? String) == "AND", keep = body["keep_resolved"] as? Bool ?? true, first = body["prepare"] as? Bool ?? false
            let scope = (body["catalogs"] as? [String]).flatMap { $0.isEmpty ? nil : $0 }, on = scope.map { " in " + $0.map(cat.catalogName).joined(separator: ", ") } ?? ""
            return try start(first ? "Preparing and finding duplicates" : "Finding duplicates", commit: { "Find duplicates\(on) (\(sigs.joined(separator: and ? " AND " : " OR "))): \($0)" }) { [self] job in
                var pre = ""
                if first { pre = try prepareFor(sigs, and: and, keepResolved: keep, catalogs: scope, job); if job.isCancelled { return pre + "find not run" } }
                job.detail = "Comparing…"
                let (g, p) = try Duplicates.find(cat, signals: sigs, and: and, keepResolved: keep, catalogs: scope, job: job)
                return pre + "\(g) groups, \(p) photos" + notListed(scope) + notCompared(sigs, and: and, keepResolved: keep, catalogs: scope)
            }
        case ("POST", "check"):
            // the pictures of these groups are compared: only their photos are fingerprinted
            let ids = Set(body["groups"] as? [Int] ?? [])
            let photos = Set(cat.groups.filter { ids.contains($0.id) }.flatMap(\.photos))
            guard !photos.isEmpty else { throw AppError("No group to check.") }
            return try start("Checking \(ids.count) groups with pHash", commit: { "Check groups with pHash: \($0)" }) { [self] job in
                let pre = try prepare(job, catalogs: [Catalog.everything], only: photos)
                return pre + "; " + (try Duplicates.confirm(cat, groups: ids))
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
            let paths = chosen.map { f -> String in let d = Marks.ownParent(f.dir) ?? f.dir; return d.isEmpty ? s.path : (s.path as NSString).appendingPathComponent(d) }
            let lrcat = (body["catalog"] as? String).flatMap { cat.sources[$0] }.flatMap { $0.kind == .lightroom && !$0.isZip && Place.sourceHere($0) ? $0 : nil }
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
        case ("GET", "pending"): return try JSON.string(Actions.pending(cat, videos: parts.count > 1 ? parts[1] == "videos" : nil))
        case ("POST", "clean"): return try clean(body)
        case ("POST", "export"):
            let keptOnly = body["kept_only"] as? Bool ?? false, videos = body["videos"] as? Bool
            guard let dest = choose("Choose the folder to copy the \(videos == true ? "videos" : "photos") into (by date: YYYY/MM/DD)", "Export Here", true, [], true) else { return #"{"cancelled":true}"# }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            try leaveOutDestination(dest)
            return try start("Exporting", commit: { _ in "Export" }) { [cat] job in try Actions.export(cat, keptOnly: keptOnly, videos: videos, to: dest, job: job) }
        case ("POST", "reveal"):
            guard let id = body["id"] as? String, let (s, p) = cat.photoOrVideo(id), Place.here(s, p), let f = Place.file(s, p),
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
            case .lightroom: text = try Lightroom.read(s, cat: cat, task: job); text += try self.listFolders(of: s, job)
            case .library: text = try Library.importLibrary(s, cat: cat, task: job).text
            case .photos: text = try Importer.importPhotos(s, cat: cat, task: job).text
            }
            if s.kind != .lightroom, !job.isCancelled {
                let n = cat.adoptLightroomDecisions()
                if n > 0 { try cat.saveDecisions(); text += "; \(n) earlier Lightroom decisions moved to its photos" }
            }
            if !job.isCancelled { try cat.updateSource(sid) { $0.imported = isoNow() } }
            try cat.pruneGroups()
            if s.kind == .folder { text += self.readDetails(job, [sid]) }
            return text
        }
    }

    /// Gets photos that this Mac can reach ready for Find duplicates (in all catalogs, or some; `only` these ids, `sources`):
    /// their details read and, with `fingerprints`, their fingerprints made. Stops and continues where it stopped.
    @discardableResult
    func prepare(_ job: Job, catalogs: [String]?, download: Bool = false, fingerprints: Bool = true, only: Set<String>? = nil, sources: Set<String>? = nil) throws -> String {
        let member = cat.inScope(catalogs)
        let inScope = { (id: String) in only?.contains(id) != false && member(id) }
        let ready = fingerprints ? Importer.prepared : Importer.detailsRead
        func todo(_ s: Source) -> Int { (cat.photos[s.id] ?? [:]).values.filter { !ready(s, $0) && inScope(Catalog.id(s.id, $0.key)) }.count }
        let list = cat.sources.values.filter { $0.kind != .lightroom && sources?.contains($0.id) != false && Place.sourceHere($0) }.sorted { $0.name < $1.name }
        var done = 0, failed = 0, gone = 0, names: [String] = []
        for s in list where !job.isCancelled {
            let n = todo(s)
            guard n > 0 else { continue }
            job.say("\(s.name): \(n) photos to \(fingerprints ? "fingerprint" : "read the details of")")
            job.detail = s.name
            let r: ImportResult
            switch s.kind {
            case .folder: r = Importer.prepareFolder(s, cat: cat, task: job, fingerprints: fingerprints, only: inScope)
            case .library: r = try Library.prepareLibrary(s, cat: cat, task: job, only: inScope)
            case .photos: r = try Importer.preparePhotos(s, cat: cat, task: job, download: download, only: inScope)
            case .lightroom: continue
            }
            let left = todo(s)      // stopped, or files no longer there
            done += n - left; if !job.isCancelled { gone += left }
            failed += r.failed; names.append(s.name)
        }
        let what = fingerprints ? "fingerprints made" : "details read"
        let lost = gone > 0 ? ", \(gone) files no longer there (refresh the catalog)" : ""
        return done == 0 ? "no \(what)" + lost : "\(what) of \(done) photos (\(names.joined(separator: ", ")))" + (failed > 0 ? ", \(failed) compared by their details only" : "") + lost
    }

    /// The details of the photos just listed in these folders (those in a catalog), in the same task. The list stands whatever happens.
    func readDetails(_ job: Job, _ sources: Set<String>) -> String {
        guard !job.isCancelled, detailsWaiting(sources) else { return "" }
        do { return "; " + (try prepare(job, catalogs: nil, fingerprints: false, sources: sources)) } catch { job.say(error.localizedDescription); return "" }
    }

    func detailsWaiting(_ sources: Set<String>) -> Bool {
        cat.lock.lock(); defer { cat.lock.unlock() }
        return sources.contains { sid in
            guard let s = cat.sources[sid], s.kind == .folder, Place.sourceHere(s) else { return false }
            return (cat.photos[sid] ?? [:]).values.contains { !Importer.detailsRead(s, $0) && cat.isMember(Catalog.id(sid, $0.key)) }
        }
    }

    /// Find duplicates prepares only what its signals need. When all must match (AND), the quick ones choose the photos first
    /// and only those are fingerprinted.
    func prepareFor(_ sigs: [String], and: Bool, keepResolved: Bool, catalogs: [String]?, _ job: Job) throws -> String {
        let quick = sigs.filter { !Duplicates.printSignals.contains($0) }, prints = quick.count < sigs.count
        if prints, !and || quick.isEmpty { return try prepare(job, catalogs: catalogs) + "; " }
        var out = ""
        if quick.contains(where: Duplicates.detailSignals.contains) { out = try prepare(job, catalogs: catalogs, fingerprints: false) + "; " }
        guard prints, !job.isCancelled else { return out }
        job.detail = "Comparing…"
        let c = Duplicates.candidates(cat, signals: quick, keepResolved: keepResolved, catalogs: catalogs)
        job.say("\(c.count) photos share \(quick.joined(separator: " and ")) with another: only they are fingerprinted")
        return out + (try prepare(job, catalogs: catalogs, only: c)) + "; "
    }

    /// All photos: the drives and folders whose list is not on this Mac were not looked in.
    func notListed(_ catalogs: [String]?) -> String {
        guard Catalog.all(catalogs) else { return "" }
        cat.lock.lock(); defer { cat.lock.unlock() }
        let on = cat.sourcesOn(catalogs)
        let l = cat.sources.values.filter { $0.bm != nil && cat.inUse($0) && cat.shared[$0.id]?.read != true && on?.contains($0.id) != false }.map(\.name).sorted()
        return l.isEmpty ? "" : "; not looked in, no list on this Mac: " + l.joined(separator: ", ")
    }

    /// Says how many photos a search could not compare, and where they are: "0 groups" alone would look like an answer.
    func notCompared(_ sigs: [String], and: Bool, keepResolved: Bool, catalogs: [String]?) -> String {
        let quick = sigs.filter { !Duplicates.printSignals.contains($0) }, prints = quick.count < sigs.count
        cat.lock.lock(); defer { cat.lock.unlock() }
        func count(_ what: String, _ only: Set<String>?, _ lacks: (Source, Photo) -> Bool) -> String {
            let inScope = cat.inScope(catalogs)
            var n = 0, places = Set<String>()
            for (sid, m) in cat.photos {
                guard let s = cat.sources[sid], s.kind != .lightroom else { continue }
                let k = m.values.reduce(0) { let id = Catalog.id(sid, $1.key); return $0 + ($1.video != true && lacks(s, $1) && only?.contains(id) != false && inScope(id) ? 1 : 0) }
                if k > 0 { n += k; if !Place.sourceHere(s) { places.insert(Place.label(s, nil)) } }
            }
            return n == 0 ? "" : "; \(n) photos not compared: no \(what)" + (places.isEmpty ? "" : " (\(places.sorted().joined(separator: ", ")))")
        }
        var out = ""
        if quick.contains(where: Duplicates.detailSignals.contains) { out += count("details", nil) { !Importer.detailsRead($0, $1) } }
        if prints { out += count("fingerprint", and && !quick.isEmpty ? Duplicates.candidates(cat, signals: quick, keepResolved: keepResolved, catalogs: catalogs) : nil) { $1.hash == nil } }
        return out
    }

    /// How many photos have their details and their fingerprints, and how many can get them here: in all, and by drive or Mac (`rows`).
    func readiness(_ catalogs: [String]?) -> [String: Any] {
        cat.lock.lock(); defer { cat.lock.unlock() }
        let inScope = cat.inScope(catalogs)
        var total = 0
        var n = [String: [String: Int]]()
        let zero = ["ready": 0, "here": 0, "elsewhere": 0]
        var rows: [String: [String: [String: Int]]] = [:], count: [String: Int] = [:]
        for (sid, m) in cat.photos {
            guard let s = cat.sources[sid], s.kind != .lightroom else { continue }
            let other = Place.sourceHere(s) ? "here" : "elsewhere", place = Place.label(s, nil)
            var here = ["details": zero, "prints": zero], photos = 0
            func add(_ k: String, _ done: Bool) { here[k]![done ? "ready" : other]! += 1 }
            for p in m.values where inScope(Catalog.id(sid, p.key)) {
                photos += 1
                add("details", Importer.detailsRead(s, p)); add("prints", Importer.fingerprinted(s, p))
            }
            guard photos > 0 else { continue }
            total += photos; count[place, default: 0] += photos
            for (k, v) in here { rows[place, default: [:]][k, default: zero].merge(v, uniquingKeysWith: +); n[k, default: zero].merge(v, uniquingKeysWith: +) }
        }
        return ["photos": total, "details": n["details"] ?? zero, "prints": n["prints"] ?? zero,
                "rows": rows.keys.sorted().map { ["place": $0, "photos": count[$0]!, "details": rows[$0]!["details"]!, "prints": rows[$0]!["prints"]!] as [String: Any] }]
    }

    func addSource(_ kind: String, path: String? = nil) throws -> String {
        var s = Source(id: "S" + String(UUID().uuidString.prefix(8)).lowercased(), kind: .folder, path: "", name: "", machine: Machine.name,
                       user: Machine.user, added: isoNow())
        switch kind {
        case "folder":
            // only listed, in no local catalog: a folder with photos of a Lightroom catalog
            guard let path else { throw AppError("Add folders to a local catalog.") }
            try addFolder(path) { _, _ in }
            onChange()
            return try json(["name": (path as NSString).lastPathComponent])
        case "lightroom":
            guard let u = choose("Choose a Lightroom Classic catalog (.lrcat, or a .zip with one)", "Add", false, ["lrcat", "zip"], false) else { return #"{"cancelled":true}"# }
            s.kind = .lightroom; s.path = u.standardizedFileURL.path; s.name = Lightroom.name(s.path)
            if s.isZip { try Lightroom.checkZip(s.path); s.hidden = true; s.changed = isoNow() }
            if Place.volume(s.path) != nil { s.machine = nil }
        case "library":
            guard let u = choose("Choose a Photos library (.photoslibrary), on this Mac or on a drive", "Add", false, ["photoslibrary"], false) else { return #"{"cancelled":true}"# }
            guard FileManager.default.fileExists(atPath: u.appendingPathComponent("database/Photos.sqlite").path) else {
                throw AppError("\(u.lastPathComponent) is not a Photos library PhotoCatalog can read (no database/Photos.sqlite).")
            }
            s.kind = .library; s.path = u.standardizedFileURL.path; s.name = u.deletingPathExtension().lastPathComponent
            if let v = Place.volume(s.path) { s.machine = nil; s.name += " (\(v))" }
        case "finalcut": return try addFinalCut()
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
        guard let s = cat.sources[sid], s.kind != .photos else { throw AppError("The System Photos library can't be moved.") }
        guard s.bm == nil else { throw AppError("\(s.name) is one of Backup Manager's folders: it follows what Backup Manager lists.") }
        if s.kind == .lightroom {
            guard let u = choose("Choose where the Lightroom catalog \(s.name) is now", "Choose", false, ["lrcat", "zip"], false) else { return #"{"cancelled":true}"# }
            let path = u.standardizedFileURL.path
            guard !cat.sources.values.contains(where: { $0.kind == .lightroom && $0.path == path }) else { throw AppError("\(path) is in the list already.") }
            if Lightroom.isZip(path) { try Lightroom.checkZip(path) }
            try cat.relocateSource(sid, to: path, machine: Place.machine(for: path), name: s.name)
            git.commit("\(s.name) is now \(path)")
            _ = try startImport(sid)
            return try json(["name": s.name])
        }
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
        // a hidden catalog is changed only from its own page, a zipped one never
        let catalogs = s.kind == .folder ? Lightroom.entriesInside(cat, folder: s).filter { $0.0.hidden != true && !$0.0.isZip } : []
        try cat.relocateSource(sid, to: path, machine: moved.machine, name: name)
        git.commit("Move \(s.name) to \(path) (\(Place.label(moved, nil)))")
        onChange()
        let missing = files.count - found
        return try json(["name": name, "checked": files.count, "missing": missing, "old": s.path, "new": path,
                         "lightroom": catalogs.map { ["source": $0.0.id, "name": $0.0.name, "photos": $0.1, "here": Place.sourceHere($0.0)] as [String: Any] }])
    }

    /// After a folder moved (`old` → `new`, or the folder source's path now): the Lightroom catalogs that list it point to the
    /// new place too (backed up first when asked), then are read again.
    func lightroomMove(_ body: [String: Any]) throws -> String {
        let f = (body["source"] as? String).flatMap { cat.sources[$0] }
        guard let old = body["old"] as? String, let new = (body["new"] as? String) ?? f?.path else { throw AppError("Unknown folder.") }
        let ids = body["catalogs"] as? [String] ?? [], backup = body["backup"] as? Bool ?? true
        let ls = ids.compactMap { cat.sources[$0] }.filter { $0.kind == .lightroom }
        guard !ls.isEmpty else { throw AppError("No Lightroom catalog chosen.") }
        for l in ls { guard Place.sourceHere(l) else { throw AppError("\(l.name) is on \(Place.label(l, nil)): do this where it is.") }; try Lightroom.checkClosed(l.path) }
        return try start("Updating Lightroom catalogs", commit: { "\(old) moved to \(new): \($0)" }) { [cat] job in
            var out: [String] = []
            for l in ls {
                _ = try Lightroom.prepare(l.path, backup: backup, job: job)
                let n = try Lightroom.moveFolder(l.path, from: old, to: new)
                job.say("\(l.name): \(n) folders now point to \(new)")
                try cat.moveLightroomEntries(l.id, from: old, to: new)
                job.say(try Lightroom.read(l, cat: cat, task: job))
                _ = try self.listFolders(of: l, job)
                try cat.updateSource(l.id) { $0.imported = isoNow() }
                out.append("\(l.name) (\(n) folders)")
            }
            return out.joined(separator: ", ")
        }
    }

    func clean(_ body: [String: Any]) throws -> String {
        guard let sid = body["source"] as? String, let s = cat.sources[sid] else { throw AppError("Unknown source.") }
        let name = (body["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let only = body["videos"] as? Bool
        switch s.kind {
        case .folder:
            guard let dest = choose("Choose where to move the discarded \(only == true ? "videos" : "photos") of \(s.name) (by date: YYYY/MM/DD)", "Move Here", true, [], true) else { return #"{"cancelled":true}"# }
            guard !busy else { throw AppError("Wait until the running task ends.") }
            try leaveOutDestination(dest, from: s)
            let mark = name.isEmpty ? nil : Actions.Mark(name: name, keyword: (body["mode"] as? String) == "keyword", backup: body["backup"] as? Bool ?? true, replace: body["replace"] as? Bool ?? true)
            return try start("Moving discards of \(s.name)", commit: { "Clean \(s.name): \($0)" }) { [cat, bm] job in try Actions.moveFolderDiscards(cat, source: sid, to: dest, mark: mark, bm: bm, job: job, only: only) }
        case .photos, .library:
            let album = name.isEmpty ? "PhotoCatalog Discards" : name
            return try start("Adding discards to “\(album)”", commit: { "Clean \(s.name): \($0)" }) { [cat, bm] job in try Actions.addToAlbum(cat, source: sid, album: album, bm: bm, job: job, only: only) }
        case .lightroom:
            let keyword = (body["mode"] as? String) == "keyword"
            let n = name.isEmpty ? "PhotoCatalog Discards" : name
            let backup = body["backup"] as? Bool ?? true
            return try start("Marking discards in \(s.name)", commit: { "Clean \(s.name): \($0)" }) { [cat] job in try Actions.markInLightroom(cat, source: sid, name: n, keyword: keyword, backup: backup, job: job, only: only) }
        }
    }

    // MARK: previews

    private var previews: [String: Data] = [:]
    private var previewOrder: [String] = []
    private let previewLock = NSLock()

    /// A JPEG of the photo (≤ 480 px), when this Mac can reach it.
    func preview(_ id: String) -> Data? {
        previewLock.lock(); if let d = previews[id] { previewLock.unlock(); return d }; previewLock.unlock()
        guard let (s, p) = cat.photoOrVideo(id), Place.here(s, p) else { return nil }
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
