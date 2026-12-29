import Foundation
import UniformTypeIdentifiers

/// The BackupManager app keeps the files: which drives and Mac folders there are, and the path, size and date of every
/// file (docs/DESIGN.md in its repository). PhotoCatalog reads its lists, also for drives that are not connected, and never
/// writes them: what it moves or changes is reported to the app (`tell`), which looks at the files and updates its lists.
final class BackupManager: @unchecked Sendable {
    static let folderKey = "backupManagerData"

    /// Its data folder: the one chosen here, the one the app uses in this account, or the one the Mac's accounts share.
    static func dataFolder() -> URL? {
        let app = CFPreferencesCopyAppValue("dataRoot" as CFString, "com.backupmanager.app" as CFString) as? String
        return [UserDefaults.standard.string(forKey: folderKey), app, "/Users/Shared/BackupManagerData"].compactMap { $0 }
            .map { URL(fileURLWithPath: $0) }.first(where: isData)
    }
    static func isData(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.appendingPathComponent("data/volumes.json").path) }

    private struct Volume: Decodable { var name: String }
    private struct MacFolder: Decodable { var name: String; var path: String; var machine: String; var user: String? }
    private struct Backup: Decodable { var primary: String; var copies: [String]? }
    private struct Scan: Decodable { var scannedAt: String?; var status: String? }

    /// A drive volume, or a folder of a Mac.
    struct Item { var id: String; var name: String; var path: String; var machine: String?; var user: String?; var copyOf: String?; var scanned: String? }

    let root: URL
    init(root: URL) { self.root = root.appendingPathComponent("data") }

    private func read<T: Decodable>(_ name: String, _ t: T.Type) throws -> T {
        do { return try JSON.decoder.decode(t, from: Data(contentsOf: root.appendingPathComponent(name))) }
        catch { throw AppError("Can't read Backup Manager's \(name): \(error.localizedDescription)") }
    }

    /// The volumes and Mac folders that have a file list.
    func items() throws -> [Item] {
        let volumes = try read("volumes.json", [String: Volume].self)
        func has(_ f: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(f).path) }
        let folders = has("folders.json") ? try read("folders.json", [String: MacFolder].self) : [:]
        let backups = has("backups.json") ? try read("backups.json", [String: Backup].self) : [:]
        var copyOf: [String: String] = [:]
        for b in backups.values { for c in b.copies ?? [] { copyOf[c] = volumes[b.primary]?.name ?? folders[b.primary]?.name ?? "another drive" } }
        let out = volumes.map { id, v in
            // a "/" in a volume's name is a ":" in its path
            Item(id: id, name: v.name, path: "/Volumes/" + v.name.replacingOccurrences(of: "/", with: ":"), copyOf: copyOf[id], scanned: scanned(id))
        } + folders.map { id, f in Item(id: id, name: f.name, path: Lightroom.trim(f.path), machine: f.machine, user: f.user, copyOf: copyOf[id], scanned: scanned(id)) }
        return out.filter { !lists($0.id).isEmpty }
            .sorted { ($0.machine == nil ? 0 : 1, $0.machine ?? "", $0.name) < ($1.machine == nil ? 0 : 1, $1.machine ?? "", $1.name) }
    }

    /// Every volume and Mac folder it has, with a list or not; nil: can't be read.
    func knownIds() -> Set<String>? {
        guard let v = try? read("volumes.json", [String: Volume].self), let f = try? read("folders.json", [String: MacFolder].self) else { return nil }
        return Set(v.keys).union(f.keys)
    }

    /// The id of this Mac's folder at `path`.
    func folderId(_ path: String) throws -> String? {
        try read("folders.json", [String: MacFolder].self).first { $0.value.machine == Machine.name && $0.value.path.precomposedStringWithCanonicalMapping == path }?.key
    }

    /// When the list was made (a stopped scan keeps the previous list).
    private func scanned(_ id: String) -> String? {
        guard let t = try? String(contentsOf: root.appendingPathComponent("scans/\(id).jsonl"), encoding: .utf8) else { return nil }
        return t.split(separator: "\n").reversed().lazy.compactMap { try? JSON.decoder.decode(Scan.self, from: Data($0.utf8)) }.first { $0.status == "complete" }?.scannedAt
    }

    /// One file, or a folder of parts.
    func lists(_ id: String) -> [URL] {
        let one = root.appendingPathComponent("files/\(id).tsv")
        if FileManager.default.fileExists(atPath: one.path) { return [one] }
        return ((try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("files/\(id)"), includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "tsv" }.sorted { $0.path < $1.path }
    }

    struct File { var path: String; var size: Int64; var mtime: Int64 }

    /// A Lightroom catalog (zipped too), or an app's library, found in a list.
    struct Found { enum Kind: String { case lightroom, library, finalcut }
        var kind: Kind; var path: String        // relative to the item
        var files = 0                           // originals listed inside a library
        var videos: [File] = []                 // of those, the videos
        var size: Int64 = 0 }

    /// One pass over a list: every photo and video as listing the folder itself would find them (none hidden or inside an
    /// app's library or package), and the catalogs and libraries.
    func read(_ id: String, photo each: (File) -> Void) throws -> [Found] {
        let media = Set((Media.imageExtensions.union(Media.videoExtensions)).map { Array($0.utf8) }), lrcat = Array("lrcat".utf8), zip = Array("zip".utf8)
        var lastDir: [UInt8] = [255], lastOK = true, lastLib: String?
        var catalogs: [Found] = [], libs: [String: Found] = [:]
        for u in lists(id) {
            let data = try Data(contentsOf: u, options: .mappedIfSafe)
            data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                var i = 0, first = true
                while i < b.count {
                    var end = i; while end < b.count, b[end] != 10 { end += 1 }
                    defer { i = end + 1 }
                    if first { first = false; continue }        // the header
                    var tab = i, slash = -1, dot = -1
                    while tab < end, b[tab] != 9 { if b[tab] == 47 { slash = tab; dot = -1 } else if b[tab] == 46 { dot = tab }; tab += 1 }
                    guard dot >= 0, tab - dot <= 6, tab < end else { continue }
                    let e = b[(dot + 1)..<tab].map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }
                    let isMedia = media.contains(e)
                    guard isMedia || e == lrcat || e == zip, b[slash >= 0 ? slash + 1 : i] != 46 else { continue }
                    let d = slash >= 0 ? b[i..<slash] : b[i..<i]
                    if !d.elementsEqual(lastDir) {
                        lastDir = Array(d); lastOK = true; lastLib = nil
                        let parts = Self.unescape(String(decoding: d, as: UTF8.self)).split(separator: "/")
                        for (n, x) in parts.enumerated() where x.hasPrefix(".") || Self.isPackage(x) {
                            lastOK = false
                            if !x.hasPrefix(".") { lastLib = parts[0...n].joined(separator: "/") }
                            break
                        }
                    }
                    guard lastOK || lastLib != nil else { continue }
                    if e == zip, !Self.isZippedCatalog(Self.unescape(String(decoding: b[i..<tab], as: UTF8.self))) { continue }
                    let c = String(decoding: b[(tab + 1)..<end], as: UTF8.self).split(separator: "\t")
                    guard c.count >= 2, let size = Int64(c[0]), let mtime = Int64(c[1]) else { continue }
                    let file = File(path: Self.unescape(String(decoding: b[i..<tab], as: UTF8.self)), size: size, mtime: mtime)
                    if let lib = lastLib {
                        guard isMedia, let kind = Self.libraryKind(lib) else { continue }
                        if libs[lib] == nil { libs[lib] = Found(kind: kind, path: lib) }
                        libs[lib]!.files += 1; libs[lib]!.size += size
                        if Media.videoExtensions.contains(String(decoding: e, as: UTF8.self)) { libs[lib]!.videos.append(file) }
                    } else if isMedia { each(file) } else { catalogs.append(Found(kind: .lightroom, path: file.path, size: size)) }
                }
            }
        }
        return (catalogs + libs.values).sorted { $0.path < $1.path }
    }

    /// Folders of old catalogs: Lightroom's backups, those PhotoCatalog makes, and those Lightroom leaves after an upgrade.
    static let backupFolders: Set<String> = ["backups", "photocatalog backups", "old lightroom catalogs"]
    static func inBackups(_ path: String) -> Bool { path.lowercased().split(separator: "/").dropLast().contains { backupFolders.contains(String($0)) } }

    /// Whether a zip seems to hold a Lightroom catalog: "Name.lrcat.zip" anywhere, any zip in a folder of old catalogs. The
    /// name of another one doesn't tell: it can be added by hand.
    static func isZippedCatalog(_ path: String) -> Bool { path.lowercased().hasSuffix(".lrcat.zip") || inBackups(path) }

    private static func libraryKind(_ path: String) -> Found.Kind? {
        switch (path as NSString).pathExtension.lowercased() { case "photoslibrary": .library; case "fcpbundle": .finalcut; default: nil }
    }

    /// When a list last changed (a new scan, an update, a Sync).
    func stamp(_ id: String) -> Date? {
        lists(id).compactMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }.max()
    }

    static func unescape(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var out = "", it = s.makeIterator()
        while let c = it.next() {
            if c == "\\", let n = it.next() { out.append(n == "t" ? "\t" : n == "n" ? "\n" : n == "r" ? "\r" : n) } else { out.append(c) }
        }
        return out
    }

    private static let packages: Set<String> = ["photoslibrary", "photolibrary", "migratedphotolibrary", "aplibrary", "lrdata", "lrlibrary", "lrcat-data",
                                                "fcpbundle", "imovielibrary", "app", "bundle"]
    private static var known: [String: Bool] = [:]
    private static let knownLock = NSLock()
    static func isPackage(_ name: Substring) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let e = name[name.index(after: dot)...].lowercased()
        if packages.contains(e) { return true }
        guard !e.isEmpty, e.count <= 20, !e.contains(" ") else { return false }
        knownLock.lock(); defer { knownLock.unlock() }
        if let k = known[e] { return k }
        let k = UTType(filenameExtension: e, conformingTo: .directory)?.conforms(to: .package) ?? false
        known[e] = k
        return k
    }

    // MARK: telling the app

    /// The installed app's command line (PC_BACKUPMANAGER: another copy, for tests).
    static var program: String? {
        let e = ProcessInfo.processInfo.environment["PC_BACKUPMANAGER"]
        return ([e].compactMap { $0 } + ["/Applications/Backup Manager.app/Contents/MacOS/BackupManager"]).first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// One request to the app, on this data folder.
    func ask(_ path: String, _ body: [String: Any]) throws -> [String: Any] {
        guard let exe = Self.program else { throw AppError("Backup Manager is not installed in Applications.") }
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("photocatalog-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: body).write(to: f)
        defer { try? FileManager.default.removeItem(at: f) }
        let r = try runCommand(exe, ["--data", root.deletingLastPathComponent().path, "--api", path, "--post-file", f.path])
        let text = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        // the answer is the first line; a task it started may add "Error: …"
        let lines = text.split(separator: "\n").map(String.init)
        if let e = lines.first(where: { $0.hasPrefix("Error: ") }) { throw AppError("Backup Manager: " + e.dropFirst(7)) }
        guard r.status == 0, let l = lines.last(where: { $0.hasPrefix("{") }), let o = try? JSONSerialization.jsonObject(with: Data(l.utf8)) as? [String: Any] else {
            if text.contains("Unknown request") || text.contains("Unknown option") || text.isEmpty { throw AppError("This Backup Manager is too old for PhotoCatalog: update it.") }
            throw AppError("Backup Manager: \(text.prefix(300))")
        }
        return o
    }
}
