import Foundation

/// The data folder is a clone of one branch of your own private data repository (a setting: `DataRepo`;
/// the code is in the public PhotoCatalog repository). Every change is committed at once (no network);
/// Sync commits, pulls with rebase and pushes.
struct Git {
    let root: URL
    static let exe = "/usr/bin/git"
    static var dataBranch: String { DataRepo.branch }

    func run(_ args: String...) throws -> String { try run(args) }
    func run(_ args: [String]) throws -> String {
        let r = try runCommand(Self.exe, ["-c", "safe.directory=\(root.path)"] + args, cwd: root)
        guard r.status == 0 else { throw AppError(r.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return r.output
    }

    var isRepo: Bool {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path),
              let top = try? run("rev-parse", "--show-toplevel") else { return false }
        return URL(fileURLWithPath: top.trimmingCharacters(in: .whitespacesAndNewlines)).standardizedFileURL.path
            == root.resolvingSymlinksInPath().standardizedFileURL.path
    }

    struct Status: Encodable {
        var repo: Bool
        var branch: String?
        var changes = 0
        var ahead = 0
        var behind = 0
        var lastCommit: String?
    }

    /// No network unless `fetch`.
    func status(fetch: Bool = false) -> Status {
        guard isRepo else { return Status(repo: false) }
        if fetch { _ = try? run("fetch", "-q") }
        let lines = ((try? run("status", "--porcelain", "--branch")) ?? "").split(separator: "\n")
        var s = Status(repo: true, changes: max(0, lines.count - 1))
        if let head = lines.first, head.hasPrefix("## ") {
            let h = head.dropFirst(3)
            s.branch = h.components(separatedBy: "...").first?.components(separatedBy: " ").first
            if let m = h.range(of: "ahead [0-9]+", options: .regularExpression) { s.ahead = Int(h[m].dropFirst(6)) ?? 0 }
            if let m = h.range(of: "behind [0-9]+", options: .regularExpression) { s.behind = Int(h[m].dropFirst(7)) ?? 0 }
        }
        s.lastCommit = try? run("log", "-1", "--format=%cI").trimmingCharacters(in: .whitespacesAndNewlines)
        return s
    }

    /// Commit whatever changed. No-op when nothing changed or this is not a repo. Local only.
    @discardableResult
    func commit(_ message: String) -> Bool {
        guard isRepo else { return false }
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        _ = try? run("add", "-A")
        guard let st = try? run("status", "--porcelain"), !st.isEmpty else { return false }
        return (try? run("commit", "-q", "-m", message)) != nil
    }

    /// Commit, pull (rebase), push. A failed pull is aborted: nothing changes locally.
    func sync() throws -> String {
        guard isRepo else { throw AppError("The data folder is not a git checkout of the data repository (branch \(Self.dataBranch)).") }
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        commit("Update PhotoCatalog data")
        let before = (try? run("rev-parse", "HEAD"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        do {
            _ = try run("pull", "--rebase", "-q")
        } catch {
            _ = try? run("rebase", "--abort")
            let lines = error.localizedDescription.split(separator: "\n").map(String.init)
            let first = lines.first { $0.contains("CONFLICT") } ?? lines.first ?? ""
            throw AppError("Pull failed, nothing was changed locally.\n\(first)\n\nThe same item was changed here and on another Mac. "
                           + "Resolve it by hand in the data folder (git pull --rebase), then Sync again.")
        }
        let pulled = ((try? run("diff", "--name-only", before, "HEAD")) ?? "").split(separator: "\n")
        _ = try run("push", "-q")
        return pulled.isEmpty ? "Synced" : "Synced: changes came from another Mac"
    }

    /// Takes GitHub's version: this Mac's changes and commits not pushed are dropped, after being kept under a tag
    /// (`local-<date>`) so they can be recovered. Returns how many commits and changed files were dropped.
    func discardLocal() throws -> (commits: Int, files: Int, tag: String) {
        guard isRepo else { throw AppError("The data folder is not a git checkout of the data repository (branch \(Self.dataBranch)).") }
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        _ = try run("fetch", "-q")
        let upstream = try run("rev-parse", "--abbrev-ref", "@{u}").trimmingCharacters(in: .whitespacesAndNewlines)
        let files = ((try? run("status", "--porcelain")) ?? "").split(separator: "\n").count
        let commits = Int(((try? run("rev-list", "--count", "@{u}..HEAD")) ?? "0").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        var tag = ""
        if commits + files > 0 {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
            tag = "local-\(f.string(from: Date()))"
            if files > 0 { _ = try run("add", "-A"); _ = try run("commit", "-q", "-m", "Changes not synced (kept before taking GitHub's version)") }
            _ = try run("tag", tag)
        }
        _ = try run("reset", "-q", "--hard", upstream)
        _ = try run("clean", "-q", "-fd")
        return (commits, files, tag)
    }

    /// Clone only the data branch.
    static func clone(_ url: String, into dest: URL) throws {
        let r = try runCommand(exe, ["clone", "-q", "--branch", dataBranch, "--single-branch", url, dest.path])
        guard r.status == 0 else { throw AppError(r.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

/// Where the data is synced: a private repository of your own and its branch for this app. Kept in this
/// account's preferences (no default URL: the code is public, the data repository is each user's own),
/// prefilled when cloning; changed with PhotoCatalog → Data Repository….
enum DataRepo {
    static let defaultBranch = "photocatalog"
    static var url: String {
        get { UserDefaults.standard.string(forKey: "dataRepository") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "dataRepository") }
    }
    static var branch: String {
        get { UserDefaults.standard.string(forKey: "dataBranch").flatMap { $0.isEmpty ? nil : $0 } ?? defaultBranch }
        set { UserDefaults.standard.set(newValue, forKey: "dataBranch") }
    }
}

/// One writer at a time in a data folder, across threads and processes (flock, released by macOS if the
/// app dies). Re-entrant for the thread holding it.
final class DataLock: @unchecked Sendable {
    private let inner = NSRecursiveLock()
    private let path: String
    private var depth = 0
    private var fd: Int32 = -1
    private nonisolated(unsafe) static var all: [String: DataLock] = [:]
    private static let allLock = NSLock()

    static func of(_ root: URL) -> DataLock {
        allLock.lock(); defer { allLock.unlock() }
        let key = root.standardizedFileURL.path
        if let l = all[key] { return l }
        let l = DataLock(path: key); all[key] = l; return l
    }

    private init(path: String) {
        var isDir: ObjCBool = false
        let inGit = FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &isDir) && isDir.boolValue
        self.path = path + (inGit ? "/.git/photocatalog.lock" : "/.photocatalog.lock")
    }

    func lock() {
        inner.lock()
        depth += 1
        guard depth == 1 else { return }
        fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o666)
        if fd >= 0 { while flock(fd, LOCK_EX) != 0 && errno == EINTR {} }
    }

    func unlock() {
        depth -= 1
        if depth == 0, fd >= 0 { flock(fd, LOCK_UN); close(fd); fd = -1 }
        inner.unlock()
    }
}
