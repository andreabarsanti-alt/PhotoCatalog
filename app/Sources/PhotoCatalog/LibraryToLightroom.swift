import AVFoundation
import CryptoKit
import Foundation
import ImageIO

/// A Lightroom catalog of a Photos library's photos: they stay in the library, and the catalog lists the originals where they are.
/// Photos' own database and files are only read. `Source.library` links the two; run again, it adds what is new in the library.
extension Lightroom {
    /// What Lightroom opens, by extension, as it names it.
    static func format(_ path: String) -> String? {
        let e = (path as NSString).pathExtension.lowercased()
        switch e {
        case "jpg", "jpeg": return "JPG"
        case "heic", "heif", "hif": return "HEIC"
        case "tif", "tiff": return "TIFF"
        case "png": return "PNG"
        case "psd": return "PSD"
        case "dng": return "DNG"
        case "mov", "mp4", "m4v", "avi", "mpg", "mpeg", "mts", "m2ts", "3gp": return "VIDEO"
        case "gif", "bmp", "webp": return nil
        default: return Media.imageExtensions.contains(e) ? "RAW" : nil
        }
    }

    struct Filled { var added = 0, already = 0, cloud = 0, other = 0, albums = 0 }

    // MARK: a new catalog

    /// An empty catalog at `path`, with the tables of `model` (a catalog of the Lightroom used here), so it is of the version that Lightroom opens.
    /// Nothing of the model's photos, keywords, collections or settings is taken: only what says which version it is.
    static func createEmpty(_ path: String, like model: SQLite) throws {
        guard !FileManager.default.fileExists(atPath: path), FileManager.default.createFile(atPath: path, contents: nil) else { throw AppError("Can't write \(path).") }
        let db = try SQLite(path, readOnly: false)
        var sql: [(Int, String)] = []
        try model.query("SELECT type, sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%'") { r in
            if let t = r.text(0), let s = r.text(1) { sql.append((t == "table" ? 0 : t == "index" ? 1 : t == "view" ? 2 : 3, s)) }
        }
        try db.query("BEGIN")
        for (_, s) in sql.sorted(by: { $0.0 < $1.0 }) { try db.query(s) }
        // which version it is, and the repairs that a new catalog doesn't need
        let same = ["Adobe_DBVersion", "Adobe_CrsVersion", "AgLibraryFolderRepair_version", "AgMetadataRepair", "CullingSchemaVersion", "LR4ToneCurvesOkOrWereRepaired", "didRepairLR4StackData",
                    "LrCatalogCorruptionHandlerVersion", "LrCatalog_GenealogyFixedStatus", "LrCatalog_GenealogyFixedTime", "syncDownloadMigrationStatus"]
        var vars: [(String, String?, Any?)] = []
        try model.query("SELECT name, type, value, typeof(value) FROM Adobe_variablesTable") { r in
            guard let n = r.text(0), same.contains(n) else { return }
            var v: Any? = r.text(2)
            if r.text(3) == "integer" { v = r.int(2) } else if r.text(3) == "real" { v = r.double(2) }
            vars.append((n, r.text(1), v))
        }
        guard vars.contains(where: { $0.0 == "Adobe_DBVersion" }) else { throw AppError("The Lightroom catalog used as a model has no version: open it in Lightroom first.") }
        let root = 20
        let new: [(String, String?, Any?)] = [("Adobe_storeProviderID", nil, UUID().uuidString), ("Adobe_entityIDCounter", nil, 100.0), ("AgLibraryKeyword_rootTagID", nil, Double(root)),
                 // Lightroom must not write into the originals
                 ("AgMetadata_autoWriteXmp", "boolean", 0), ("targetCollection", nil, "qc"), ("targetCollectionTable", nil, "qc")]
        for (n, t, v) in vars + new { _ = try insert(db, "Adobe_variablesTable", [("id_global", UUID().uuidString), ("name", n), ("type", t), ("value", v)]) }
        _ = try insert(db, "AgLibraryKeyword", [("id_local", root), ("id_global", UUID().uuidString), ("dateCreated", Date().timeIntervalSinceReferenceDate), ("genealogy", genealogy(root)),
                                                ("includeOnExport", 1), ("includeParents", 1), ("includeSynonyms", 1)])
        _ = try insert(db, "AgLibraryCollection", [("id_local", 5), ("creationId", "com.adobe.ag.library.collection"), ("genealogy", genealogy(5)), ("name", "quick collection"), ("systemOnly", 1.0)])
        for t in ["MigrationSchemaVersion", "LrMobileSyncChangeCounter"] {
            var has = false
            try model.query("SELECT 1 FROM sqlite_master WHERE name = ?", [t]) { _ in has = true }
            if has { try db.query(t == "MigrationSchemaVersion" ? "INSERT INTO \(t) (version) VALUES ('1')" : "INSERT INTO \(t) (id, changeCounter) VALUES (1, 1)") }
        }
        try db.query("COMMIT")
    }

    static func md5(_ s: String) -> String { md5(Data(s.utf8)) }
    static func md5(_ d: Data) -> String { Insecure.MD5.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    // MARK: photos

    /// What the file itself says, for the rows of its photo.
    private struct Facts {
        var w = 0, h = 0, orientation = 1, depth = 8.0, grey = false, profile = "", xmp: Data?, embedded = false
        var modified = 0.0, size = 0
        var model: String?, lens: String?, fnum: Double?, exposure: Double?, iso: Double?, focal: Double?, flash: Bool?
        var duration = "0000000000000000/0000000000000001", rate = "000000000000001E/0000000000000001", audio = false
        /// The corners of the picture as stored (A to D, clockwise from the top left), by which are now at the top.
        var turn: String { ["AB", "BA", "CD", "DC", "AD", "BC", "CB", "DA"][max(1, min(8, orientation)) - 1] }
    }

    private static func facts(_ path: String, _ format: String, _ p: Photo, title: String?) -> Facts? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        var f = Facts()
        f.size = (a[.size] as? NSNumber)?.intValue ?? 0
        f.modified = (a[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate.rounded(.down) ?? 0
        f.model = p.model; f.lens = p.lens; f.fnum = p.fnum; f.exposure = p.exposure; f.iso = p.iso.map(Double.init); f.focal = p.focal
        let url = URL(fileURLWithPath: path)
        var meta: CGMutableImageMetadata?
        if format == "VIDEO" {
            let asset = AVURLAsset(url: url)
            f.w = p.w ?? 0; f.h = p.h ?? 0; f.depth = 0
            if let t = asset.tracks(withMediaType: .video).first {
                let s = t.naturalSize.applying(t.preferredTransform); f.w = Int(abs(s.width)); f.h = Int(abs(s.height))
                if t.nominalFrameRate > 0 { f.rate = String(format: "%016lX/%016lX", Int((t.nominalFrameRate * 1000).rounded()), 1000) }
            }
            f.audio = !asset.tracks(withMediaType: .audio).isEmpty
            if asset.duration.isNumeric { f.duration = String(format: "%016lX/%016lX", Int(asset.duration.value), Int(asset.duration.timescale)) }
        } else {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
            f.w = props[kCGImagePropertyPixelWidth] as? Int ?? p.w ?? 0; f.h = props[kCGImagePropertyPixelHeight] as? Int ?? p.h ?? 0
            f.orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
            f.depth = props[kCGImagePropertyDepth] as? Double ?? 8
            f.grey = props[kCGImagePropertyColorModel] as? String == "Gray"
            f.profile = props[kCGImagePropertyProfileName] as? String ?? ""
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:], tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            f.model = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces) ?? f.model
            f.lens = exif[kCGImagePropertyExifLensModel] as? String ?? f.lens
            f.fnum = exif[kCGImagePropertyExifFNumber] as? Double ?? f.fnum
            f.exposure = exif[kCGImagePropertyExifExposureTime] as? Double ?? f.exposure
            f.iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Double])?.first ?? f.iso
            f.focal = exif[kCGImagePropertyExifFocalLength] as? Double ?? f.focal
            f.flash = (exif[kCGImagePropertyExifFlash] as? Int).map { $0 & 1 == 1 }
            meta = CGImageSourceCopyMetadataAtIndex(src, 0, nil).flatMap(CGImageMetadataCreateMutableCopy)
            f.embedded = meta != nil
        }
        // Lightroom shows a photo's details from its copy of the file's metadata: with what Photos knows
        let m = meta ?? CGImageMetadataCreateMutable()
        func set(_ path: String, _ v: Any) { _ = CGImageMetadataSetValueWithPath(m, nil, path as CFString, v as CFTypeRef) }
        if let t = title { set("dc:title", t) }
        if let c = p.caption { set("dc:description", c) }
        if let k = p.keywords, !k.isEmpty { set("dc:subject", k) }
        if let t = p.taken { set("photoshop:DateCreated", t); set("exif:DateTimeOriginal", t) }
        if let la = p.lat, let lo = p.lon {
            func dm(_ x: Double, _ r: String) -> String { let v = abs(x); return String(format: "%d,%.6f%@", Int(v), (v - Double(Int(v))) * 60, r) }
            set("exif:GPSLatitude", dm(la, la < 0 ? "S" : "N")); set("exif:GPSLongitude", dm(lo, lo < 0 ? "W" : "E"))
        }
        if let d = CGImageMetadataCreateXMPData(m, nil) as Data?, let s = String(data: d, encoding: .utf8),
           let i = s.range(of: "<x:xmpmeta"), let j = s.range(of: "</x:xmpmeta>") {
            // fractions as the standard (and Lightroom) writes them: 2 is 2/1
            f.xmp = pack(String(s[i.lowerBound..<j.upperBound]).replacingOccurrences(of: "(<exif:(ExposureTime|FNumber|FocalLength|ApertureValue|ShutterSpeedValue|ExposureBiasValue|MaxApertureValue|SubjectDistance|DigitalZoomRatio)>-?[0-9]+)(</)",
                                                                                     with: "$1/1$3", options: .regularExpression))
        }
        return f
    }

    /// Text as Lightroom stores it: its length (4 bytes), then zlib.
    static func pack(_ s: String) -> Data? {
        let raw = Data(s.utf8)
        guard let z = try? (raw as NSData).compressed(using: .zlib) as Data else { return nil }
        var a: UInt32 = 1, b: UInt32 = 0
        for x in raw { a = (a + UInt32(x)) % 65521; b = (b + a) % 65521 }
        func be(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
        return be(UInt32(raw.count)) + Data([0x78, 0x9C]) + z + be(b << 16 | a)
    }

    /// The settings of a photo not developed yet.
    static func undeveloped(_ format: String, _ process: String) -> String {
        guard format != "VIDEO" else { return "" }
        let raw = format == "RAW" || format == "DNG"
        let v: [(String, String)] = [("Blacks2012", "0"), ("CameraProfile", raw ? "\"Adobe Standard\"" : "\"Embedded\"")] + (raw ? [("ColorNoiseReduction", "25")] : [])
            + [("Contrast2012", "0"), ("ConvertToGrayscale", "false"), ("Exposure2012", "0"), ("Highlights2012", "0"), ("ProcessVersion", "\"\(process)\""), ("Saturation", "0"), ("Shadows2012", "0"),
               ("SharpenDetail", "25"), ("SharpenEdgeMasking", "0"), ("SharpenRadius", "1")] + (raw ? [("Sharpness", "40")] : [])
            + [("ToneCurveName2012", "\"Linear\""), ("ToneCurvePV2012", "{ 0,\n0,\n255,\n255 }"), ("Vibrance", "0"), ("WhiteBalance", "\"As Shot\""), ("Whites2012", "0")]
        return "s = { " + v.map { "\($0.0) = \($0.1)" }.joined(separator: ",\n") + " }\n"
    }

    /// Adds to the catalog at `path` the photos that it doesn't have, with their keywords, captions, places and albums. `file`: where each one is, inside
    /// `base` (a root folder, ending with "/"); none: only in iCloud. One transaction: all or nothing.
    static func fill(_ path: String, base: String, _ photos: [Photo], file: (Photo) -> String?, titles: [String: String], albums: [Library.Album], job: Job) throws -> Filled {
        let db = try SQLite(path, readOnly: false), now = Date().timeIntervalSinceReferenceDate
        var out = Filled(), columns: [String: Set<String>] = [:], last = 0
        try db.query("SELECT value FROM Adobe_variablesTable WHERE name = 'Adobe_entityIDCounter'") { last = Int($0.double(0) ?? 0) }
        guard last > 0 else { throw AppError("\(path): not a catalog PhotoCatalog can add photos to.") }
        // every row has an id of its own in the whole catalog
        func add(_ table: String, _ v: [(String, Any?)], id: Int? = nil, own: Bool = true) throws -> Int {
            if columns[table] == nil { var c = Set<String>(); try db.query("PRAGMA table_info(\(table))") { if let n = $0.text(1) { c.insert(n) } }; columns[table] = c }
            let cols = columns[table]!
            guard !cols.isEmpty else { return 0 }
            var n = id ?? 0
            if own && id == nil { last += 1; n = last }
            let all = ((own ? [("id_local", n), ("id_global", UUID().uuidString)] : []) + v).filter { cols.contains($0.0) }
            try db.query("INSERT INTO \(table) (\(all.map(\.0).joined(separator: ", "))) VALUES (\(all.map { _ in "?" }.joined(separator: ", ")))", all.map(\.1))
            return n
        }
        func next() -> Int { last += 1; return last }

        let low = { (s: String) in s.precomposedStringWithCanonicalMapping.lowercased() }
        var have: [String: Int] = [:]           // file in the library → its photo
        try db.query("""
            SELECT rf.absolutePath || f.pathFromRoot || lf.idx_filename, i.id_local FROM Adobe_images i JOIN AgLibraryFile lf ON i.rootFile = lf.id_local
            JOIN AgLibraryFolder f ON lf.folder = f.id_local JOIN AgLibraryRootFolder rf ON f.rootFolder = rf.id_local WHERE i.masterImage IS NULL
            """) { r in if let p = r.text(0), let i = r.int(1) { have[low(p)] = i } }
        var images: [String: Int] = [:], todo: [(Photo, String, String)] = []       // photo, path, format
        for p in photos {
            // one that left the library: where it went, unless Lightroom moved or removed it since
            let full = file(p)
            if let i = full.flatMap({ have[low($0)] }) ?? p.went.flatMap({ have[low($0)] }) { images[p.key] = i; out.already += 1; continue }
            if p.moved != nil { out.already += 1; continue }
            guard let full else { out.cloud += 1; continue }
            guard full.hasPrefix(base), let f = format(full) else { out.other += 1; continue }
            todo.append((p, full, f))
        }
        var process = "11.0"
        try? db.query("SELECT processVersion FROM Adobe_imageDevelopSettings WHERE processVersion IS NOT NULL ORDER BY id_local DESC LIMIT 1") { process = $0.text(0) ?? process }

        try db.query("BEGIN IMMEDIATE")
        do {
            // folders
            var root: Int?, folders: [String: Int] = [:], names: [String: Int] = [:], tags: [String: Int] = [:]
            try db.query("SELECT id_local, absolutePath FROM AgLibraryRootFolder") { if low($0.text(1) ?? "") == low(base) { root = $0.int(0) } }
            if let root { try db.query("SELECT id_local, pathFromRoot FROM AgLibraryFolder WHERE rootFolder = ?", [root]) { if let i = $0.int(0), let p = $0.text(1) { folders[p] = i } } }
            func folder(_ rel: String) throws -> Int {
                if root == nil { root = try add("AgLibraryRootFolder", [("absolutePath", base), ("name", Catalog.last(trim(base)))]) }
                if folders[""] == nil { folders[""] = try add("AgLibraryFolder", [("pathFromRoot", ""), ("rootFolder", root!)]) }
                if let f = folders[rel] { return f }
                folders[rel] = try add("AgLibraryFolder", [("pathFromRoot", rel), ("rootFolder", root!)])
                return folders[rel]!
            }
            func words(_ s: [String?]) -> String {
                let w = Set(s.compactMap { $0 }.flatMap { $0.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") } }.map(String.init)).sorted()
                return w.isEmpty ? "" : w.map { "/t" + $0 }.joined() + "/t"
            }
            func named(_ table: String, _ value: String?) throws -> Int? {
                guard let value, !value.isEmpty else { return nil }
                if let i = names[table + "|" + value] { return i }
                var i: Int?
                try db.query("SELECT id_local FROM \(table) WHERE value = ?", [value]) { i = $0.int(0) }
                let n = try i ?? add(table, [("searchIndex", words([value])), ("value", value)])
                names[table + "|" + value] = n
                return n
            }
            var tagRoot: (Int, String)?
            try db.query("SELECT id_local, genealogy FROM AgLibraryKeyword WHERE name IS NULL AND parent IS NULL") { if let i = $0.int(0) { tagRoot = (i, $0.text(1) ?? "") } }
            func tag(_ name: String) throws -> Int? {
                guard let tagRoot else { return nil }
                if let t = tags[name.lowercased()] { return t }
                var i: Int?
                try db.query("SELECT id_local FROM AgLibraryKeyword WHERE lc_name = ? AND parent = ?", [name.lowercased(), tagRoot.0]) { i = $0.int(0) }
                if i == nil {
                    let n = next()
                    i = try add("AgLibraryKeyword", [("dateCreated", now), ("genealogy", tagRoot.1 + genealogy(n)), ("includeOnExport", 1), ("includeParents", 1), ("includeSynonyms", 1),
                                                     ("lastApplied", now), ("lc_name", name.lowercased()), ("name", name), ("parent", tagRoot.0)], id: n)
                }
                tags[name.lowercased()] = i
                return i
            }

            let batch = todo.isEmpty ? 0 : try add("AgLibraryImport", [("importDate", ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime]))])
            let stamp = DateFormatter(); stamp.locale = Locale(identifier: "en_US_POSIX"); stamp.dateFormat = "dd/MM/yy HH:mm:ss"
            let step = "Added by PhotoCatalog (\(stamp.string(from: Date())))"
            let sync = ISO8601DateFormatter(); sync.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let when = sync.string(from: Date())
            var settings: [String: (text: String, packed: Data?, digest: String)] = [:]
            for f in Set(todo.map(\.2)) { let t = undeveloped(f, process); settings[f] = (t, pack(t), md5(t)) }

            for start in stride(from: 0, to: todo.count, by: 400) {
                if job.isCancelled { throw AppError("Stopped: the catalog was not changed.") }
                job.step(start, todo.count, "Adding photos to the Lightroom catalog")
                let part = Array(todo[start..<min(start + 400, todo.count)])
                nonisolated(unsafe) var read = [Facts?](repeating: nil, count: part.count)
                let lock = NSLock()
                DispatchQueue.concurrentPerform(iterations: part.count) { i in
                    autoreleasepool { let f = facts(part[i].1, part[i].2, part[i].0, title: titles[part[i].0.key]); lock.lock(); read[i] = f; lock.unlock() }
                }
                for ((p, full, format), f) in zip(part, read) {
                    guard let f else { out.other += 1; job.say("Can't be read, left out: \(p.orig ?? p.key) (\(full))"); continue }
                    let rel = String(full.dropFirst(base.count)), name = Catalog.last(rel), stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                    let video = format == "VIDEO", raw = format == "RAW" || format == "DNG", orig = p.orig ?? name, s = settings[format]!
                    let img = next(), dev = next(), props = next(), hist = UUID().uuidString
                    let file = try add("AgLibraryFile", [("baseName", stem), ("extension", ext), ("externalModTime", f.modified), ("folder", try folder(String(rel.dropLast(name.count)))), ("idx_filename", name),
                                                         ("importHash", "\(Int(f.modified)):\(orig):\(f.size)"), ("lc_idx_filename", name.lowercased()), ("lc_idx_filenameExtension", ext.lowercased()),
                                                         ("modTime", f.modified), ("originalFilename", orig), ("sidecarExtensions", "")])
                    let turned = !video && f.orientation >= 5, ratio = f.w > 0 && f.h > 0 ? (turned ? Double(f.h) / Double(f.w) : Double(f.w) / Double(f.h)) : -1
                    _ = try add("Adobe_images", [("aspectRatioCache", ratio), ("bitDepth", f.depth), ("captureTime", p.taken), ("colorChannels", video ? 0.0 : f.grey ? 1.0 : 3.0), ("colorLabels", ""),
                                                 ("colorMode", video ? -1.0 : raw || format == "HEIC" ? 32803.0 : f.grey ? 1.0 : 2.0), ("copyCreationTime", -63113817600.0), ("developSettingsIDCache", Double(dev)),
                                                 ("editLock", 0), ("fileFormat", format), ("fileHeight", Double(f.h)), ("fileWidth", Double(f.w)), ("orientation", f.turn), ("pick", p.favorite == true ? 1.0 : 0.0),
                                                 ("positionInFolder", "z"), ("propertiesCache", Double(props)), ("pyramidIDCache", "none"), ("rootFile", file), ("sidecarStatus", 0.0), ("touchCount", 0.0), ("touchTime", 0.0)], id: img)
                    let words1 = words([f.model, f.lens]), words2 = words([p.caption, titles[p.key]] + (p.keywords ?? []))
                    let me: (String, Any?) = ("image", img), digest = f.xmp.map { md5($0) } ?? ""
                    _ = try add("Adobe_AdditionalMetadata", [me, ("additionalInfoSet", 1), ("embeddedXmp", f.embedded ? 1 : 0), ("externalXmpIsDirty", 0), ("incrementalWhiteBalance", raw ? 0 : 1),
                                                             ("internalXmpDigest", digest), ("isRawFile", raw ? 1 : 0), ("lastSynchronizedHash", digest), ("lastSynchronizedTimestamp", f.modified),
                                                             ("metadataVersion", 4.0), ("monochrome", 0), ("xmp", f.xmp)])
                    _ = try add("AgMetadataSearchIndex", [me, ("exifSearchIndex", words1), ("iptcSearchIndex", words2), ("otherSearchIndex", ""), ("searchIndex", words([f.model, f.lens, p.caption, titles[p.key]] + (p.keywords ?? [])))])
                    _ = try add("Adobe_imageProperties", [me, ("propertiesString", "properties = {\n}\n")], id: props)
                    _ = try add("Adobe_imageDevelopSettings", [me, ("aiEditStatus", "000000000000000"), ("aiUpdateRequiredStatus", "100000000000000"), ("croppedWidth", video ? nil : "uncropped"), ("digest", s.digest),
                                                               ("grayscale", 0), ("hasDevelopAdjustmentsEx", video ? 0.0 : -1.0), ("historySettingsID", hist), ("processVersion", video ? nil : process),
                                                               ("profileCorrections", video ? nil : 0.0), ("removeChromaticAberration", video ? nil : 0.0), ("settingsID", video ? nil : "default"), ("text", s.text),
                                                               ("validatedForVersion", 3.0), ("whiteBalance", "As Shot")], id: dev)
                    _ = try add("Adobe_libraryImageDevelopHistoryStep", [("id_local", next()), ("id_global", hist), me, ("dateCreated", now), ("digest", s.digest), ("hasBigData", 0),
                                                                         ("hasDevelopAdjustments", video ? 0.0 : -1.0), ("name", step), ("text", s.packed)], own: false)
                    _ = try add("AgDevelopAdditionalMetadata", [me, ("hasDepthMap", 0)])
                    _ = try add("AgLibraryIPTC", [me, ("caption", p.caption)])
                    _ = try add("AgLibraryImportImage", [me, ("import", batch)])
                    _ = try add("AgLibraryImageAttributes", [me, ("lastExportTimestamp", 0.0), ("lastPublishTimestamp", 0.0)])
                    _ = try add("AgSourceColorProfileConstants", [me, ("profileName", f.profile.isEmpty ? "Untagged" : f.profile)])
                    let d = (p.taken ?? "").prefix(10).split(separator: "-").compactMap { Double($0) }
                    _ = try add("AgHarvestedExifMetadata", [me, ("aperture", f.fnum.flatMap { $0 > 0 ? 2 * log2($0) : nil }), ("cameraModelRef", try named("AgInternedExifCameraModel", f.model)),
                                                            ("dateDay", d.count == 3 ? d[2] : nil), ("dateMonth", d.count == 3 ? d[1] : nil), ("dateYear", d.count == 3 ? d[0] : nil), ("flashFired", f.flash.map { $0 ? 1 : 0 }),
                                                            ("focalLength", f.focal), ("gpsLatitude", p.lat), ("gpsLongitude", p.lon), ("gpsSequence", p.lat == nil ? 0.0 : 1.0), ("hasGPS", p.lat == nil ? 0 : 1),
                                                            ("isoSpeedRating", f.iso), ("lensRef", try named("AgInternedExifLens", f.lens)), ("shutterSpeed", f.exposure.flatMap { $0 > 0 ? -log2($0) : nil })])
                    _ = try add("AgHarvestedIptcMetadata", [me, ("locationDataOrigination", "unset"), ("locationGPSSequence", -1.0)])
                    _ = try add("AgHarvestedDNGMetadata", [me, ("hasFastLoadData", 0), ("hasLossyCompression", 0), ("isDNG", format == "DNG" ? 1 : 0), ("isHDR", 0), ("isPano", 0), ("isReducedResolution", 0)])
                    _ = try add("AgLibraryImageChangeCounter", [me, ("changeCounter", 1), ("lastSyncedChangeCounter", 0), ("changedAtTime", when), ("localTimeOffsetSecs", TimeZone.current.secondsFromGMT())], own: false)
                    if video {
                        _ = try add("AgVideoInfo", [me, ("duration", f.duration), ("frame_rate", f.rate), ("has_audio", f.audio ? 1 : 0), ("has_video", 1), ("poster_frame", "0000000000000000/0000000000000001"),
                                                    ("poster_frame_set_by_user", 0), ("trim_end", "0000000000000000/0000000000000001"), ("trim_start", "0000000000000000/0000000000000001")])
                    }
                    for k in Set((p.keywords ?? []).map { $0.lowercased() }) {
                        if let t = try tag(p.keywords!.first { $0.lowercased() == k }!) { _ = try add("AgLibraryKeywordImage", [me, ("tag", t)]) }
                    }
                    images[p.key] = img; out.added += 1
                }
            }

            // albums → collections, their folders → collection sets
            job.detail = "Adding the albums…"
            func collection(_ name: String, _ parent: (Int, String)?, set: Bool) throws -> (Int, String) {
                let kind = "com.adobe.ag.library." + (set ? "group" : "collection")
                var c: (Int, String)?
                try db.query("SELECT id_local, genealogy FROM AgLibraryCollection WHERE name = ? AND creationId = ? AND parent IS ?", [name, kind, parent?.0]) { if let i = $0.int(0) { c = (i, $0.text(1) ?? "") } }
                if let c { return c }
                let n = next(), g = (parent?.1 ?? "") + genealogy(n)
                _ = try add("AgLibraryCollection", [("creationId", kind), ("genealogy", g), ("imageCount", -1.0), ("name", name), ("parent", parent?.0), ("systemOnly", 0.0)], id: n)
                return (n, g)
            }
            let edited = photos.filter { $0.edited == true }.map(\.key)
            for a in albums + (edited.isEmpty ? [] : [Library.Album(name: "Edited in Photos", folders: [], photos: edited)]) {
                let mine = a.photos.compactMap { images[$0] }
                guard !mine.isEmpty else { continue }
                var parent: (Int, String)?
                for f in a.folders { parent = try collection(f, parent, set: true) }
                let c = try collection(a.name, parent, set: false).0
                var there = Set<Int>()
                try db.query("SELECT image FROM AgLibraryCollectionImage WHERE collection = ?", [c]) { if let i = $0.int(0) { there.insert(i) } }
                for i in mine where there.insert(i).inserted { _ = try add("AgLibraryCollectionImage", [("collection", c), ("image", i), ("pick", 0.0)]) }
                out.albums += 1
            }
            try db.query("UPDATE Adobe_variablesTable SET value = ? WHERE name = 'Adobe_entityIDCounter'", [Double(last + 1)])
            var bad = 0
            try db.query("SELECT COUNT(*) FROM Adobe_images i LEFT JOIN AgLibraryFile f ON f.id_local = i.rootFile WHERE f.id_local IS NULL") { bad = $0.int(0) ?? 0 }
            guard bad == 0 else { throw AppError("Something went wrong: the catalog was not changed.") }
            try db.query("COMMIT")
        } catch { try? db.query("ROLLBACK"); throw error }
        return out
    }
}

extension Library {
    /// An album made by the user, inside its folders (outermost first).
    struct Album { var name: String; var folders: [String]; var photos: [String] }

    /// The user's albums (not the shared or smart ones) with their photos' keys, and the photos' titles.
    static func albums(_ lib: String) throws -> (albums: [Album], titles: [String: String]) {
        let db = try openCopy(lib)
        var tables: [String] = [], keys: [Int: String] = [:], titles: [String: String] = [:]
        try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { if let n = $0.text(0) { tables.append(n) } }
        func columns(_ t: String) throws -> [String] { var c: [String] = []; try db.query("PRAGMA table_info(\(t))") { if let n = $0.text(1) { c.append(n) } }; return c }
        let assets = tables.contains("ZASSET") ? "ZASSET" : "ZGENERICASSET"
        try db.query("SELECT Z_PK, ZUUID FROM \(assets)") { if let i = $0.int(0), let u = $0.text(1) { keys[i] = u } }
        if tables.contains("ZADDITIONALASSETATTRIBUTES"), try columns("ZADDITIONALASSETATTRIBUTES").contains("ZTITLE") {
            try db.query("SELECT ZASSET, ZTITLE FROM ZADDITIONALASSETATTRIBUTES WHERE ZTITLE <> ''") { if let k = $0.int(0).flatMap({ keys[$0] }) { titles[k] = $0.text(1) } }
        }
        guard tables.contains("ZGENERICALBUM") else { return ([], titles) }
        struct Node { var name: String; var kind: Int; var parent: Int? }
        var nodes: [Int: Node] = [:]
        try db.query("SELECT Z_PK, ZTITLE, ZKIND, ZPARENTFOLDER FROM ZGENERICALBUM WHERE ZTRASHEDSTATE = 0 AND ZKIND IN (2, 4000) AND ZTITLE IS NOT NULL") { r in
            if let i = r.int(0) { nodes[i] = Node(name: r.text(1)!, kind: r.int(2)!, parent: r.int(3)) }
        }
        // the join table's numbers change between versions: Z_<n>ASSETS (Z_<n>ALBUMS, Z_<m>ASSETS)
        var inside: [Int: [String]] = [:]
        for t in tables where t.range(of: "^Z_[0-9]+ASSETS$", options: .regularExpression) != nil {
            let c = try columns(t)
            guard let al = c.first(where: { $0.range(of: "^Z_[0-9]+ALBUMS$", options: .regularExpression) != nil }), let a = c.first(where: { $0.range(of: "^Z_[0-9]+ASSETS$", options: .regularExpression) != nil }) else { continue }
            try db.query("SELECT \(al), \(a) FROM \(t)") { if let x = $0.int(0), let k = $0.int(1).flatMap({ keys[$0] }) { inside[x, default: []].append(k) } }
        }
        return (nodes.filter { $0.value.kind == 2 }.sorted { $0.key < $1.key }.compactMap { i, n in
            var folders: [String] = [], up = n.parent, seen = Set<Int>()
            while let u = up, let f = nodes[u], f.kind == 4000, seen.insert(u).inserted { folders.insert(f.name, at: 0); up = f.parent }
            return inside[i].map { Album(name: n.name, folders: folders, photos: $0) }
        }, titles)
    }
}

extension API {
    /// The Lightroom catalog made from a Photos library, when there is one.
    func lightroomOf(_ library: String) -> Source? { cat.sources.values.filter { $0.library == library && $0.kind == .lightroom }.min { $0.added < $1.added } }

    /// Makes the Lightroom catalog of a Photos library in a folder chosen, or adds to the one made before what is new in the library. The library is only read.
    func libraryToLightroom(_ body: [String: Any]) throws -> String {
        guard !busy else { throw AppError("Wait until the running task ends.") }
        guard let sid = body["id"] as? String, let s = cat.sources[sid], s.kind == .library else { throw AppError("Unknown Photos library.") }
        guard Place.sourceHere(s) else { throw AppError("\(s.name) is on \(Place.label(s, nil)): do this where it is.") }
        func result(_ f: Lightroom.Filled) -> String {
            "\(f.added) photos added" + (f.already > 0 ? ", \(f.already) already there" : "") + (f.albums > 0 ? "; \(f.albums) collections from its albums" : "")
                + (f.cloud > 0 ? "; \(f.cloud) left out: their originals are only in iCloud" : "") + (f.other > 0 ? "; \(f.other) left out: Lightroom doesn't open them" : "")
        }
        // the library as it is now, then the catalog, then what PhotoCatalog knows of it
        func fill(_ path: String, _ job: Job) throws -> Lightroom.Filled {
            _ = try Library.importLibrary(s, cat: cat, task: job)
            try cat.updateSource(sid) { $0.imported = isoNow() }
            if job.isCancelled { throw AppError("Stopped: nothing was changed.") }
            let photos = (cat.photos[sid] ?? [:]).values.sorted { ($0.taken ?? "", $0.key) < ($1.taken ?? "", $1.key) }, x = try Library.albums(s.path)
            return try Lightroom.fill(path, base: s.path + "/originals/", photos, file: { p in p.file.map { s.path + "/" + $0 } }, titles: x.titles, albums: x.albums, job: job)
        }
        if let l = lightroomOf(sid) {
            guard Place.sourceHere(l), FileManager.default.fileExists(atPath: l.path) else { throw AppError("\(l.name) is not at \(l.path) now: connect its drive, or choose where it is on its page.") }
            try Lightroom.checkClosed(l.path)
            let backup = body["backup"] as? Bool ?? true
            return try start("Adding new photos to \(l.name)", commit: { "\(l.name), from \(s.name): \($0)" }) { [self] job in
                _ = try Lightroom.prepare(l.path, backup: backup, job: job)
                let f = try fill(l.path, job)
                job.say(try Lightroom.read(l, cat: cat, task: job)); try cat.updateSource(l.id) { $0.imported = isoNow() }
                return result(f)
            }
        }
        // its tables come from a catalog of the Lightroom used here
        let models = cat.sources.values.filter { $0.kind == .lightroom && !$0.isZip && Place.sourceHere($0) && FileManager.default.fileExists(atPath: $0.path) }
        func age(_ s: Source) -> Date { (try? FileManager.default.attributesOfItem(atPath: s.path)[.modificationDate] as? Date) ?? .distantPast }
        guard let model = models.max(by: { age($0) < age($1) }) else {
            throw AppError("Add a Lightroom catalog of this Mac first, even an empty one made in Lightroom (File → New Catalog): the new one is made of the same version.")
        }
        guard let dir = choose("Choose where to make the Lightroom catalog of \(s.name): it goes in a folder of its own there", "Make It Here", true, [], true) else { return #"{"cancelled":true}"# }
        guard !dir.path.contains(".photoslibrary") else { throw AppError("Choose a folder outside the Photos library.") }
        let stem = (s.path as NSString).lastPathComponent.replacingOccurrences(of: ".photoslibrary", with: "") + " Lightroom", home = dir.appendingPathComponent(stem)
        guard !FileManager.default.fileExists(atPath: home.path) else { throw AppError("There is already a “\(stem)” in \(dir.path): choose another folder.") }
        return try start("Making a Lightroom catalog of \(s.name)", commit: { "Lightroom catalog of \(s.name): \($0)" }) { [self] job in
            let fm = FileManager.default
            try fm.createDirectory(at: home, withIntermediateDirectories: false)
            let path = home.appendingPathComponent(stem + ".lrcat").path
            do {
                job.say("Same version as \(model.name)")
                try Lightroom.createEmpty(path, like: try SQLite.cachedCopy(model.path, folder: "lightroom", key: model.path))
                let f = try fill(path, job)
                guard f.added > 0 else { throw AppError("No photo to list: \(f.cloud) originals are only in iCloud" + (f.other > 0 ? ", \(f.other) are of types Lightroom doesn't open" : "") + ". In Photos, choose Settings → iCloud → Download Originals to this Mac, then try again.") }
                job.touch(path)
                var l = Source(id: "S" + String(UUID().uuidString.prefix(8)).lowercased(), kind: .lightroom, path: path, name: Lightroom.name(path), machine: Place.machine(for: path), user: Machine.user, added: isoNow())
                l.library = sid
                try cat.addSource(l)
                job.say(try Lightroom.read(l, cat: cat, task: job)); try cat.updateSource(l.id) { $0.imported = isoNow() }
                return result(f) + ". It is at \(path)"
            } catch {
                // only what was made here a moment ago
                if !cat.sources.values.contains(where: { $0.path == path }) { try? fm.removeItem(at: home) }
                throw error
            }
        }
    }
}
