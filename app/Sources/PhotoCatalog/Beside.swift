import Foundation

/// The files that go with a photo, of the same name beside it (photo.xmp, photo.cr2.xmp, the JPG of a RAW + JPG pair), when an identical
/// copy takes the photo's place: they must be beside that one too, under its name.
struct Beside {
    private var folders: [String: [String: [String]]] = [:]          // folder → name without extension → the files
    private static func low(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
    private static func stem(_ n: String) -> String { (n as NSString).deletingPathExtension }

    /// The names of the files beside `path`.
    mutating func names(_ path: String) -> [String] {
        let dir = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        if folders[dir] == nil {
            folders[dir] = Dictionary(grouping: ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { !$0.hasPrefix(".") }, by: { Self.low(Self.stem($0)) })
        }
        let whole = Self.low(name)
        return ((folders[dir]![Self.low(Self.stem(name))] ?? []) + (folders[dir]![whole] ?? [])).filter { Self.low($0) != whole }
    }

    /// What to do so that `kept`, the same as `path`, has all that goes with it. `clash`: a file that is there but different: `path` can't be replaced.
    /// `copy`: those `kept` has not (from, to); `extra`: all of them, once they are beside `kept` too. `own`: a photo by itself, not to be looked at.
    mutating func plan(_ path: String, _ kept: String, only: (String) -> Bool = { _ in true }, own: (String) -> Bool, _ job: Job) -> (clash: String?, copy: [(String, String)], extra: [String]) {
        let dir = (path as NSString).deletingLastPathComponent, to = (kept as NSString).deletingLastPathComponent
        let mine = Self.stem((path as NSString).lastPathComponent), theirs = Self.stem((kept as NSString).lastPathComponent)
        var copy: [(String, String)] = [], extra: [String] = []
        for n in names(path) where only(n) && !own(dir + "/" + n) {
            let a = dir + "/" + n, b = to + "/" + theirs + String(n.precomposedStringWithCanonicalMapping.dropFirst(mine.precomposedStringWithCanonicalMapping.count))
            if FileManager.default.fileExists(atPath: b) { if Videos.identical(a, b, job) != true { return (n, [], []) } } else { copy.append((a, b)) }
            extra.append(a)
        }
        return (nil, copy, extra)
    }

    /// Copies them there; false: one could not be, or something is there by now.
    static func bring(_ list: [(String, String)], _ job: Job) -> Bool {
        for (a, b) in list {
            do { try FileManager.default.copyItem(atPath: a, toPath: b); job.touch(b); job.say("Copied \(Catalog.last(a)) beside \(Catalog.last(b)), which goes with the copy that stays") }
            catch { job.say("Could not copy \(a): \(error.localizedDescription)"); return false }
        }
        return true
    }
}
