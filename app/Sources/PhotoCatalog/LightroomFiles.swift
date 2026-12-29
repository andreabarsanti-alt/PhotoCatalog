import Foundation

// What Lightroom keeps beside a catalog: previews and helper files, which it makes again and can go to the Trash when the user asks; smart
// previews, edit data and backups, which are only shown. A preview may be the only picture left of a photo whose file is gone: with such
// photos in the catalog its previews stay (they are one store: a part of them can't be taken out). Nothing is stored here.

enum LightroomFiles {
    struct Item: Encodable { var name: String; var what: String; var files: Int; var bytes: Int64; var note: String
        var keep: String? }                         // why it is not offered
    struct View: Encodable { var items: [Item]; var missing: Int; var open: Bool }

    /// Photos of the catalog whose file is not there, or that nobody knows of. (On a drive not connected but in its list: there.)
    private static func missing(_ cat: Catalog, _ id: String) -> Int? { cat.content(id).map { $0.count(.missing) + $0.count(.unknown) } }

    /// A list read before the catalog was last changed does not know its new photos.
    private static func isStale(_ s: Source) -> Bool {
        guard let read = s.imported.flatMap({ ISO8601DateFormatter().date(from: $0) }),
              let d = (try? FileManager.default.attributesOfItem(atPath: s.path))?[.modificationDate] as? Date else { return true }
        return d > read
    }

    static func view(_ cat: Catalog, _ s: Source) -> View {
        let gone = missing(cat, s.id), stale = isStale(s)
        let dir = (s.path as NSString).deletingLastPathComponent, name = ((s.path as NSString).lastPathComponent as NSString).deletingPathExtension
        func item(_ file: String, _ what: String, _ note: String, _ keep: String?) -> Item? {
            var st = stat()
            guard lstat(dir + "/" + file, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
            let m = measure(dir + "/" + file)
            return m.files == 0 ? nil : Item(name: file, what: what, files: m.files, bytes: m.bytes, note: note, keep: keep ?? (m.whole ? nil : "it can't be read completely"))
        }
        let previews = stale ? "the catalog changed since it was read here: Read again first" : gone == nil ? "the catalog is not read yet"
            : gone! > 0 ? "\(gone!) photo\(gone! == 1 ? "" : "s") of this catalog can't be found: a preview may be the only picture left of \(gone! == 1 ? "it" : "them")" : nil
        let only = "only shown: PhotoCatalog never removes them"
        return View(items: [
            item(name + " Previews.lrdata", "Previews", "Lightroom makes them again as you look at the photos, with their drives connected", previews),
            item(name + " Helper.lrdata", "Helper files", "Lightroom makes them again when it opens the catalog", nil),
            item(name + " Smart Previews.lrdata", "Smart previews", "Small copies to edit without the originals; one may be the only copy of a photo", only),
            item(name + ".lrcat-data", "Edit data", "Masks and other edits: part of the catalog", only),
            item("Backups", "Backups", "Lightroom's copies of the catalogs in this folder", only),
        ].compactMap { $0 }, missing: gone ?? 0, open: (try? Lightroom.checkClosed(s.path)) == nil)
    }

    private static func measure(_ dir: String) -> (files: Int, bytes: Int64, whole: Bool) {
        var r = (files: 0, bytes: Int64(0), whole: true)
        func walk(_ d: String) {
            guard let all = try? FileManager.default.contentsOfDirectory(atPath: d) else { r.whole = false; return }
            for n in all where n != ".DS_Store" {
                var s = stat()
                guard lstat(d + "/" + n, &s) == 0 else { r.whole = false; continue }
                if s.st_mode & S_IFMT == S_IFDIR { walk(d + "/" + n) } else { r.files += 1; r.bytes += Int64(s.st_size) }
            }
        }
        walk(dir)
        return r
    }
}

extension API {
    func lightroomFilesRequest(_ what: String, _ body: [String: Any]) throws -> String {
        guard let id = body["id"] as? String, let s = cat.sources[id], s.kind == .lightroom, !s.isZip else { throw AppError("Unknown Lightroom catalog.") }
        guard Place.sourceHere(s), FileManager.default.fileExists(atPath: s.path) else { throw AppError("\(s.name) can't be reached now.") }
        switch what {
        case "": return try JSON.string(LightroomFiles.view(cat, s))
        case "trash":
            guard let name = body["name"] as? String else { throw AppError("Choose something first.") }
            try Lightroom.checkClosed(s.path)
            return try start("Moving \(name) to the Trash", commit: { "\(s.name): \($0)" }) { [self] _ in
                // as it is now: only what is offered can go
                guard let x = LightroomFiles.view(cat, s).items.first(where: { $0.name == name }) else { throw AppError("\(name) is not there any more.") }
                if let k = x.keep { throw AppError("\(name) stays: \(k).") }
                try Lightroom.checkClosed(s.path)
                try FinalCut.trash((s.path as NSString).deletingLastPathComponent + "/" + x.name)
                return "Moved \(x.name) (\(ByteCountFormatter.string(fromByteCount: x.bytes, countStyle: .file))) to the Trash"
            }
        default: throw AppError("Unknown request lightroom-files/\(what)")
        }
    }
}
