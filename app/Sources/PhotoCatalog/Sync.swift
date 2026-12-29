import Foundation

/// PhotoCatalog → Automatic Sync, per account.
enum SyncMode: String, CaseIterable {
    case send, receive, off
    static let key = "automaticSync"
    /// Off with a data folder given on the command line and in snapshots; PC_AUTOSYNC=send|receive turns it on (tests),
    /// and is then used instead of the setting.
    private static let forced = ProcessInfo.processInfo.environment["PC_AUTOSYNC"].map { SyncMode(rawValue: $0) ?? .off }
    static let testing = forced != nil
    static let allowed = testing || (!["--data", "--api"].contains(where: CommandLine.arguments.contains) && ProcessInfo.processInfo.environment["PC_SNAPSHOT"] == nil)
    static var current: SyncMode {
        get { forced ?? (allowed ? UserDefaults.standard.string(forKey: key).flatMap(SyncMode.init) ?? .send : .off) }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
    var title: String { self == .send ? "Sends Too" : self == .receive ? "Only Receives" : "Off" }
}

struct SyncConflict: LocalizedError { let errorDescription: String? }

/// Sync, by hand and automatic (docs/DESIGN.md, Sync). The network part (fetch, push) holds no lock the page could wait for;
/// what came in is put in the files and read again in one go (`takeIn`), as saving writes whole files from memory.
final class AutoSync: @unchecked Sendable {
    /// The version of the data this app understands (`data-format.json`; none: 1). Above 1, the app must also write the file.
    static let dataVersion = 1
    static let quitLimit = 5.0

    private unowned let api: API
    private var git: Git { api.git }
    private let net: NetGit
    private let q = DispatchQueue(label: "sync")        // one sync at a time in this app; `alone`: on this Mac
    private let lock = NSLock()                         // the fields below
    private var last = Date.distantPast, error: String?, note: String?, tooNew: String?
    private var waiting = false, retrying = false       // changes were fetched, and wait for a moment when nothing is lost
    private var wanted = false                          // a sync was put off by a task
    private var byHand = 0, quitting = false
    private(set) var closed = false

    /// Whether the catalog can be read again now (the page: no typing, dialog, Review). Not asked for on the main thread.
    var ready: () -> Bool = { true }
    /// The status line changed.
    var onStatus: () -> Void = {}

    init(_ api: API) { self.api = api; net = NetGit(root: api.root) }

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    private func soon(_ s: Double, _ f: @escaping (AutoSync) -> Void) {
        q.asyncAfter(deadline: .now() + s) { [weak api] in if let api { withExtendedLifetime(api) { f(api.sync) } } }
    }

    // MARK: when

    func opened() { soon(1) { $0.automatic() } }
    func cameBack() { if locked({ Date().timeIntervalSince(last) >= 60 }) { soon(0) { $0.automatic() } } }
    func left() { soon(0) { if $0.toSend { $0.automatic() } } }
    func taskEnded() { soon(2) { s in if s.locked({ s.wanted || s.waiting }) || s.toSend { s.automatic() } } }

    /// Quitting: `done` is called once, within `quitLimit` seconds, at once when there is nothing to send. False: no need to wait.
    func close(_ done: @escaping () -> Void) -> Bool {
        guard SyncMode.current != .off, !api.taskRunning, !closed else { return false }
        locked { quitting = true }
        // Not through the main queue: when quitting began in a block of that queue (after an update), the app is still inside it,
        // waiting for this answer, and another block of the queue would never run.
        let end: () -> Void = {
            CFRunLoopPerformBlock(CFRunLoopGetMain(), [CFRunLoopMode.commonModes.rawValue, RunLoop.Mode.modalPanel.rawValue as CFString] as CFArray) { [self] in
                if !closed { closed = true; net.stop(); done() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        let limit = Date().addingTimeInterval(Self.quitLimit - 0.8)     // the rest is for undoing a rebase cut short
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.quitLimit, execute: end)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            api.flush()
            guard toSend, locked({ tooNew == nil }) else { return end() }
            net.deadline = limit
            q.async { [self] in _ = try? alone { try run(.closing) }; end() }
        }
        return true
    }

    /// Something not committed or not pushed that an automatic sync would send.
    private var toSend: Bool {
        guard SyncMode.current == .send, git.syncState.paused == nil, hasUpstream else { return false }
        let s = git.status(); return s.changes + s.ahead > 0
    }
    private var hasUpstream: Bool { (try? git.run("rev-parse", "@{u}")) != nil }

    private func automatic(fetch: Bool = true) {
        let mode = SyncMode.current
        guard mode != .off, locked({ byHand == 0 && !quitting }), git.syncState.paused == nil, hasUpstream else { return }
        guard !api.busy else { return locked { wanted = true } }
        locked { if fetch { last = Date() }; wanted = false }
        do {
            let r = try alone(wait: 0) { try run(.automatic, push: mode == .send, fetch: fetch) }       // nil: another account's is under way
            locked { error = nil; wanted = r == nil; if r == true { note = "changes came in from another Mac at \(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short))" } }
            if r == true { api.followSoon() }
        } catch let e {
            if api.taskRunning { locked { wanted = true } }
            if locked({ byHand == 0 && !quitting }) { locked { error = e.localizedDescription } }
        }
        onStatus()
        if locked({ waiting }) { retry() }
    }

    private func retry() {
        guard locked({ let r = retrying; retrying = true; return !r }) else { return }
        soon(5) { s in
            s.locked { s.retrying = false }
            guard s.locked({ s.waiting }) else { return }
            if !s.api.busy, s.ready() { s.automatic(fetch: false) } else { s.retry() }
        }
    }

    // MARK: by hand

    /// Goes before an automatic sync waiting for the network.
    private func hand<T>(_ f: () throws -> T) throws -> T {
        guard git.isRepo else { throw AppError("The data folder is not a git checkout of the data repository (branch \(Git.dataBranch)).") }
        locked { byHand += 1 }
        defer { locked { byHand -= 1 }; onStatus() }
        net.stop()
        return try q.sync {
            guard let r = try alone(wait: 30, f) else { throw AppError("Another account on this Mac is syncing: try again in a moment.") }
            locked { error = nil; note = nil; waiting = false; wanted = false; last = Date() }
            git.syncState.paused = nil
            return r
        }
    }

    func sync() throws -> String { try hand { try run(.hand) } ? "Synced: changes came from another Mac" : "Synced" }

    func discardLocal() throws -> (commits: Int, files: Int, tag: String) {
        try hand {
            try net.run(["fetch", "-q"], limit: 600)
            try checkVersion()
            return try exclusively { try git.discardLocal() }
        }
    }

    /// Only fetches, for the status (when automatic Sync is off).
    func fetch() { q.sync { _ = try? alone(wait: 0) { try net.run(["fetch", "-q"], limit: 60) } } }

    // MARK: the sync

    private enum How { case automatic, hand, closing }

    /// True when changes came in.
    private func run(_ how: How, push: Bool = true, fetch: Bool = true) throws -> Bool {
        guard !git.inRebase else { throw AppError("A rebase is under way in the data folder: finish it (git rebase --continue) or undo it (git rebase --abort), then Sync.") }
        guard hasUpstream else { throw AppError("The data folder's branch has no repository to sync with (origin/\(Git.dataBranch)).") }
        api.flush()
        var came = false
        func goOn() throws { if how == .automatic, locked({ byHand > 0 || quitting }) { throw NetGit.Cut(errorDescription: "Sync was stopped") } }
        for round in 0..<2 {
            try goOn()
            if fetch || round > 0 { try net.run(["fetch", "-q"], limit: how == .hand ? 600 : 120) }
            try checkVersion()
            let n = try behind()
            if n > 0 || (git.syncState.tidy == true && how != .closing) {
                if how == .automatic, !ready() || api.busy { locked { waiting = n > 0 }; return came }
                locked { waiting = false }
                try takeIn(read: how != .closing)
                came = came || n > 0
            }
            locked { waiting = false }
            guard push, git.status().ahead > 0 else { break }
            try goOn()
            do { try net.run(["push", "-q"], limit: how == .hand ? 1800 : 300); break }
            catch { if round > 0 || !error.localizedDescription.contains("rejected") { throw error } }      // another Mac was faster: once more
        }
        return came
    }

    private func behind() throws -> Int { Int(try git.run("rev-list", "--count", "HEAD..@{u}").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }

    /// Before anything is taken from GitHub or sent: is the data there of a newer PhotoCatalog?
    private func checkVersion() throws {
        var v = 1
        if try !git.run("ls-tree", "--name-only", "@{u}", "data-format.json").isEmpty {
            let o = try? JSONSerialization.jsonObject(with: Data(git.run("show", "@{u}:data-format.json").utf8)) as? [String: Any]
            v = o?["version"] as? Int ?? .max
        }
        let text = v > Self.dataVersion ? "Update PhotoCatalog on this Mac: the data on GitHub is of a newer version. Nothing is synced until then." : nil
        locked { tooNew = text }
        if let text { throw AppError(text) }
    }

    /// Puts what was fetched under this Mac's changes and reads the catalog again. Nothing is saved in between: a file written
    /// from the memory of before would undo what came in. `read` false: when quitting, only the files.
    private func takeIn(read: Bool) throws {
        try exclusively(read: read) {
            git.commit("Update PhotoCatalog data")
            guard try behind() > 0 else { return }
            let tidy = git.syncState.tidy
            git.syncState.rebasing = true; git.syncState.tidy = true
            do { try net.run(["rebase", "-q", "@{u}"], limit: 600) }
            catch {
                let conflict = git.inRebase && !(error is NetGit.Cut)
                if git.inRebase { try net.run(["rebase", "--abort"], limit: 60, always: true) }     // cut too: undone at the next start (`Git.recover`)
                git.syncState.rebasing = nil; git.syncState.tidy = tidy
                guard conflict else { throw error }
                let lines = error.localizedDescription.split(separator: "\n").map(String.init)
                let text = "Pull failed, nothing was changed locally.\n\(lines.first { $0.contains("CONFLICT") } ?? lines.first ?? "")\n\nThe same item was changed here and on another Mac. "
                    + "Resolve it by hand in the data folder (git pull --rebase), then Sync again."
                git.syncState.paused = text
                throw SyncConflict(errorDescription: text)
            }
            git.syncState.rebasing = nil
        }
    }

    /// Changes the files with no task running and nothing saved meanwhile, then reads everything again: one record per id is
    /// kept, and the files are written again when a merge left two lines for one.
    private func exclusively<T>(read: Bool = true, _ f: () throws -> T) throws -> T {
        guard api.claim() else { throw AppError("Wait until the running task ends.") }
        defer { api.release() }
        let r: T = try {
            api.cat.lock.lock(); defer { api.cat.lock.unlock() }
            let l = DataLock.of(api.root); l.lock(); defer { l.unlock() }
            let r = try f()
            if read { api.cat.reload() }
            return r
        }()
        guard read else { return r }
        api.afterReload()
        if (try? api.cat.normalize()) == true { git.commit("Tidy after Sync") }
        git.syncState.tidy = nil
        api.onChange()
        return r
    }

    /// One sync at a time on this Mac: the checkout can be shared by several accounts. Nil when another has it for longer than `wait`.
    private func alone<T>(wait: Double = 0, _ f: () throws -> T) throws -> T? {
        let fd = open(git.file("photocatalog-sync.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw AppError("The data folder can't be written.") }
        defer { Darwin.close(fd) }
        let until = Date().addingTimeInterval(wait)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < until else { return nil }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return try f()
    }

    // MARK: status

    /// For the page's status line. No network.
    func view() -> [String: Any] {
        let st = git.status(), paused = st.repo ? git.syncState.paused : nil, mode = SyncMode.current
        return locked {
            var v: [String: Any] = ["repo": st.repo, "changes": st.changes, "ahead": st.ahead, "behind": st.behind, "branch": st.branch as Any, "mode": mode.rawValue]
            v["error"] = tooNew == nil && paused == nil ? error.map { String(($0.split(separator: "\n").first ?? "").replacingOccurrences(of: "fatal: ", with: "").prefix(160)) } : nil
            v["note"] = note
            v["waiting"] = waiting
            v["alert"] = tooNew ?? paused.map { (mode == .off ? "" : "Automatic Sync is paused until a Sync by hand succeeds. ") + $0 }
            return v
        }
    }

    /// Test aid (`--api /api/sync/<event>`, with PC_AUTOSYNC): what the app does then, waiting for its end.
    func event(_ name: String) throws {
        guard SyncMode.testing else { throw AppError("Only with PC_AUTOSYNC.") }
        switch name {
        case "open", "back": q.sync { automatic() }
        case "leave": q.sync { if toSend { automatic() } }
        case "wait": q.sync { ready = { false }; automatic() }      // the page is in use
        case "relaunch": Update.relaunch(URL(fileURLWithPath: "/nonexistent/PhotoCatalog.app"))      // quits as after an update; nothing is opened
        default: throw AppError("Unknown event \(name).")
        }
    }
}

/// git for Sync: never asks for anything, has a time limit, and can be stopped with the programs it started.
final class NetGit: @unchecked Sendable {
    struct Cut: LocalizedError { let errorDescription: String? }
    private let root: URL, lock = NSLock()
    private var running: Process?, network = false, stopped = false, end: Date?
    init(root: URL) { self.root = root }

    /// Quitting: everything ends by then.
    var deadline: Date? { get { lock.lock(); defer { lock.unlock() }; return end } set { lock.lock(); end = newValue; lock.unlock() } }

    /// Stops a fetch or push under way (a rebase only when quitting: `deadline`).
    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard let p = running, network || end != nil else { return }
        stopped = true
        kill(-p.processIdentifier, SIGTERM)     // git removes its lock files
    }

    /// `always`: also when quitting, for a second.
    @discardableResult
    func run(_ args: [String], limit: Double, always: Bool = false) throws -> String {
        var until = Date().addingTimeInterval(limit)
        if let d = deadline { until = always ? Date().addingTimeInterval(1) : min(until, d) }
        guard until > Date() else { throw Cut(errorDescription: "No time left") }
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: Git.exe)
        p.arguments = ["-c", "safe.directory=\(root.path)", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "-c", "rebase.autoStash=false",
                       "-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=30"] + args
        p.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GCM_INTERACTIVE"] = "never"
        env["GIT_ASKPASS"] = "/usr/bin/false"; env["SSH_ASKPASS"] = "/usr/bin/false"
        let ssh = env["GIT_SSH_COMMAND"] ?? (try? Git(root: root).run("config", "core.sshCommand"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "ssh"
        env["GIT_SSH_COMMAND"] = ssh + " -o BatchMode=yes -o ConnectTimeout=15"
        p.environment = env
        p.standardInput = FileHandle.nullDevice; p.standardOutput = pipe; p.standardError = pipe
        lock.lock()
        do { try p.run() } catch { lock.unlock(); throw error }
        running = p; network = ["fetch", "push"].contains(args[0]); stopped = false
        lock.unlock()
        let ended = DispatchSemaphore(value: 0)
        var data = Data()
        DispatchQueue.global(qos: .userInitiated).async { data = pipe.fileHandleForReading.readDataToEndOfFile(); ended.signal() }
        // Process gives each program a process group of its own: git's helpers (https, ssh) are in it
        var late = false
        if ended.wait(timeout: .now() + until.timeIntervalSinceNow) == .timedOut {
            late = true
            kill(-p.processIdentifier, SIGTERM)
            if ended.wait(timeout: .now() + 0.3) == .timedOut { kill(-p.processIdentifier, SIGKILL); ended.wait() }
        }
        p.waitUntilExit()
        lock.lock(); running = nil; let cut = stopped || late; lock.unlock()
        let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cut || p.terminationStatus == 0 else { throw Cut(errorDescription: late && deadline == nil ? "No answer from the data repository in \(Int(limit)) seconds" : "Sync was stopped") }
        guard p.terminationStatus == 0 else { throw AppError(out) }
        return out
    }
}

/// Kept in .git, never synced.
struct SyncState: Codable, Equatable {
    var paused: String?         // a conflict: no automatic Sync until one by hand succeeds
    var rebasing: Bool?         // our rebase is under way (one made by hand is never undone)
    var tidy: Bool?             // what came in was not read and written again with one record per id yet
}

extension Git {
    func file(_ name: String) -> URL { root.appendingPathComponent(".git/" + name) }
    var inRebase: Bool { ["rebase-merge", "rebase-apply"].contains { FileManager.default.fileExists(atPath: file($0).path) } }

    var syncState: SyncState {
        get { (try? Data(contentsOf: file("photocatalog-sync.json"))).flatMap { try? JSON.decoder.decode(SyncState.self, from: $0) } ?? SyncState() }
        nonmutating set {
            guard newValue != syncState else { return }
            if newValue == SyncState() { try? FileManager.default.removeItem(at: file("photocatalog-sync.json")) }
            else { try? JSON.encoder().encode(newValue).write(to: file("photocatalog-sync.json"), options: .atomic) }
        }
    }

    /// Undoes a Sync cut short (the app was stopped during its rebase), before the catalog is read.
    func recover() {
        guard syncState.rebasing == true, isRepo else { return }
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }       // one still under way in another account ends first
        guard syncState.rebasing == true else { return }
        for f in ["index.lock", "HEAD.lock"] { try? FileManager.default.removeItem(at: file(f)) }
        if inRebase { _ = try? run("rebase", "--abort") }
        if !inRebase { syncState.rebasing = nil }
    }
}
