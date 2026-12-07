import Foundation
import ImageIO
import CoreGraphics
import AVFoundation
import UniformTypeIdentifiers

/// Perceptual hash computed exactly as 1.x did with Python's imagehash.phash on a Pillow image, so the hashes
/// 1.x stored stay valid: grey as Pillow's convert("L") (L = R·0.299 + G·0.587 + B·0.114 in 16-bit fixed point),
/// a LANCZOS resize to (4n)² with Pillow's 8-bit fixed-point coefficients, the 2-D DCT, the n×n lowest frequencies,
/// one bit per coefficient above their median. n = 16 (256 bits) groups the same picture; n = 8 (64 bits) is
/// compared by Hamming distance for near matches. Decoders differ a little (Apple's HEIC decoder and libheif),
/// so the same file can come out a few bits apart: `Duplicates.sameDistance`.
enum PHash {
    private static var tables: [Int: [Double]] = [:]
    private static let tablesLock = NSLock()

    /// DCT-II matrix C[k][x] = cos(π k (2x+1) / 2N), row-major.
    private static func table(_ n: Int) -> [Double] {
        tablesLock.lock(); defer { tablesLock.unlock() }
        if let t = tables[n] { return t }
        var t = [Double](repeating: 0, count: n * n)
        for k in 0..<n { for x in 0..<n { t[k * n + x] = cos(Double.pi * Double(k) * Double(2 * x + 1) / Double(2 * n)) } }
        tables[n] = t
        return t
    }

    /// The picture's grey pixels as Pillow's convert("L") makes them (RGB read in the image's own colour space,
    /// without colour matching, as Pillow does; alpha ignored).
    static func grey(_ img: CGImage) -> (w: Int, h: Int, px: [UInt8])? {
        let w = img.width, h = img.height
        guard w > 0, h > 0 else { return nil }
        let space = (img.colorSpace?.model == .rgb ? img.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { b -> Bool in
            guard let ctx = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var g = [UInt8](repeating: 0, count: w * h)
        rgba.withUnsafeBufferPointer { s in g.withUnsafeMutableBufferPointer { d in
            for i in 0..<(w * h) {
                let r: Int = Int(s[i * 4]) * 19595, g: Int = Int(s[i * 4 + 1]) * 38470, b: Int = Int(s[i * 4 + 2]) * 7471
                d[i] = UInt8((r + g + b + 0x8000) >> 16)
            } } }
        return (w, h, g)
    }

    // Pillow's resampling (Resample.c): LANCZOS (a = 3), 8-bit coefficients with 22 bits of precision, horizontal pass first.
    private static let precision = 22

    private static func lanczos(_ x: Double) -> Double {
        func sinc(_ x: Double) -> Double { x == 0 ? 1 : sin(x * .pi) / (x * .pi) }
        return (-3.0 <= x && x < 3.0) ? sinc(x) * sinc(x / 3) : 0
    }

    private static func coefficients(_ inSize: Int, _ outSize: Int) -> (ksize: Int, bounds: [(Int, Int)], k: [Int]) {
        let scale = Double(inSize) / Double(outSize)
        let filterscale = max(scale, 1)
        let support = 3.0 * filterscale
        let ksize = Int(ceil(support)) * 2 + 1
        var kk = [Int](repeating: 0, count: outSize * ksize)
        var bounds: [(Int, Int)] = []
        var k = [Double](repeating: 0, count: ksize)
        for xx in 0..<outSize {
            let center = (Double(xx) + 0.5) * scale
            var ww = 0.0
            var xmin = Int(center - support + 0.5); if xmin < 0 { xmin = 0 }
            var xmax = Int(center + support + 0.5); if xmax > inSize { xmax = inSize }; xmax -= xmin
            for x in 0..<ksize { k[x] = 0 }
            for x in 0..<xmax { let w = lanczos((Double(x + xmin) - center + 0.5) / filterscale); k[x] = w; ww += w }
            if ww != 0 { for x in 0..<xmax { k[x] /= ww } }
            for x in 0..<ksize {
                let v = k[x] * Double(1 << precision)
                kk[xx * ksize + x] = v < 0 ? Int(-0.5 + v) : Int(0.5 + v)
            }
            bounds.append((xmin, xmax))
        }
        return (ksize, bounds, kk)
    }

    private static func clip8(_ v: Int) -> UInt8 { let s = v >> precision; return UInt8(s < 0 ? 0 : s > 255 ? 255 : s) }

    /// Pillow's Image.resize((n, n), LANCZOS) of an "L" image.
    static func resize(_ src: [UInt8], _ w: Int, _ h: Int, to n: Int) -> [UInt8] {
        let hc = coefficients(w, n), vc = coefficients(h, n)
        var tmp = [UInt8](repeating: 0, count: n * h)
        src.withUnsafeBufferPointer { s in hc.k.withUnsafeBufferPointer { k in
            for y in 0..<h { for xx in 0..<n {
                let (xmin, xmax) = hc.bounds[xx]; var ss = 1 << (precision - 1)
                let row = y * w + xmin, kr = xx * hc.ksize
                for x in 0..<xmax { ss += Int(s[row + x]) * k[kr + x] }
                tmp[y * n + xx] = clip8(ss) } } } }
        var out = [UInt8](repeating: 0, count: n * n)
        for yy in 0..<n { let (ymin, ymax) = vc.bounds[yy]; for x in 0..<n {
            var ss = 1 << (precision - 1)
            for y in 0..<ymax { ss += Int(tmp[(y + ymin) * n + x]) * vc.k[yy * vc.ksize + y] }
            out[yy * n + x] = clip8(ss) } }
        return out
    }

    /// imagehash.phash of grey pixels, as hex.
    static func hash(_ g: [UInt8], _ w: Int, _ h: Int, size n: Int) -> String {
        let N = n * 4
        let px = resize(g, w, h, to: N).map(Double.init)
        let c = table(N)
        var tmp = [Double](repeating: 0, count: N * n)
        for y in 0..<N { for k in 0..<n {
            var s = 0.0; for x in 0..<N { s += px[y * N + x] * c[k * N + x] }; tmp[y * n + k] = s } }
        var low = [Double](repeating: 0, count: n * n)
        for k in 0..<n { for j in 0..<n {
            var s = 0.0; for y in 0..<N { s += c[k * N + y] * tmp[y * n + j] }; low[k * n + j] = s } }
        let sorted = low.sorted()
        let med = (sorted[n * n / 2 - 1] + sorted[n * n / 2]) / 2
        var hex = ""; var nibble = 0
        for (i, v) in low.enumerated() {
            nibble = nibble << 1 | (v > med ? 1 : 0)
            if i % 4 == 3 { hex += String(nibble, radix: 16); nibble = 0 }
        }
        return hex
    }

    /// Both hashes of a picture: (256 bits, 64 bits).
    static func hashes(_ img: CGImage) -> (String, String)? {
        guard let g = grey(img) else { return nil }
        return (hash(g.px, g.w, g.h, size: 16), hash(g.px, g.w, g.h, size: 8))
    }

    static func bits(_ hex: String) -> Int { hex.reduce(0) { $0 + (Int(String($1), radix: 16) ?? 0).nonzeroBitCount } }

    /// Bits that differ between two hashes of the same length (Int.max if they can't be compared).
    static func distance(_ a: String, _ b: String) -> Int {
        guard a.count == b.count else { return .max }
        var d = 0
        for (x, y) in zip(a.utf8, b.utf8) {
            guard let p = Int(String(UnicodeScalar(x)), radix: 16), let q = Int(String(UnicodeScalar(y)), radix: 16) else { return .max }
            d += (p ^ q).nonzeroBitCount
        }
        return d
    }
}

enum Media {
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "tif", "tiff", "heic", "heif", "gif", "bmp", "webp",
        "cr2", "cr3", "nef", "arw", "dng", "orf", "rw2", "raf", "pef", "srw", "x3f", "3fr", "nrw", "srf", "sr2"]
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "avi", "mkv", "mpg", "mpeg", "3gp", "webm", "mts", "m2ts"]
    static let videoTypes: Set<String> = Set(videoExtensions.map { $0.uppercased() })

    static func type(ofExtension e: String) -> String {
        switch e.lowercased() { case "jpg", "jpeg": return "JPEG"; case "tif", "tiff": return "TIFF"; default: return e.uppercased() }
    }

    static func type(ofUTI uti: String?, name: String?) -> String? {
        if let n = name, !(n as NSString).pathExtension.isEmpty { return type(ofExtension: (n as NSString).pathExtension) }
        if let u = uti, let e = UTType(u)?.preferredFilenameExtension { return type(ofExtension: e) }
        return nil
    }

    /// Local time without zone, as EXIF writes dates: "YYYY-MM-DDTHH:MM:SS".
    static func local(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.string(from: d)
    }

    /// "2021:03:04 10:11:12" → "2021-03-04T10:11:12".
    static func exifDate(_ s: String?) -> String? {
        guard let s, s.count >= 10, !s.hasPrefix("0000") else { return nil }
        let parts = s.split(separator: " ", maxSplits: 1)
        let d = parts[0].replacingOccurrences(of: ":", with: "-")
        return parts.count > 1 ? d + "T" + parts[1].trimmingCharacters(in: .whitespaces) : d
    }

    /// What `read` records, by version: 2 = date added is when the file arrived (its creation date), videos' capture
    /// date from their QuickTime metadata. Files read by an older version get their details read again on import.
    static let detailsVersion = 2

    /// Reads a file: its metadata and (for pictures) its hashes.
    static func read(path: String, key: String, hashing: Bool = true) -> Photo? {
        let url = URL(fileURLWithPath: path)
        guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let ext = url.pathExtension.lowercased()
        var p = Photo(key: key)
        p.name = url.lastPathComponent
        p.type = type(ofExtension: ext)
        p.size = (a[.size] as? NSNumber)?.int64Value
        if let m = a[.modificationDate] as? Date { p.mtime = Int64(m.timeIntervalSince1970); p.modified = local(m) }
        if let c = a[.creationDate] as? Date { p.added = local(c) }      // when the file arrived where it is
        p.v = detailsVersion
        if videoExtensions.contains(ext) {
            p.video = true
            let asset = AVURLAsset(url: url)
            if let t = asset.tracks(withMediaType: .video).first {
                let s = t.naturalSize.applying(t.preferredTransform)
                p.w = Int(abs(s.width)); p.h = Int(abs(s.height))
            }
            if let d = asset.creationDate?.dateValue { p.taken = local(d) }
            else if let i = AVMetadataItem.metadataItems(from: asset.metadata, filteredByIdentifier: .quickTimeMetadataCreationDate).first,
                    let d = i.dateValue ?? (i.stringValue.flatMap { ISO8601DateFormatter().date(from: $0) }) { p.taken = local(d) }
            return p
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return p }
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            p.w = props[kCGImagePropertyPixelWidth] as? Int
            p.h = props[kCGImagePropertyPixelHeight] as? Int
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
            let aux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
            p.taken = exifDate(exif[kCGImagePropertyExifDateTimeOriginal] as? String) ?? exifDate(exif[kCGImagePropertyExifDateTimeDigitized] as? String)
            if p.taken == nil { p.taken = exifDate(tiff[kCGImagePropertyTIFFDateTime] as? String) }
            p.make = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespaces)
            p.model = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces)
            p.lens = (exif[kCGImagePropertyExifLensModel] as? String) ?? (aux[kCGImagePropertyExifAuxLensModel] as? String)
            p.focal = exif[kCGImagePropertyExifFocalLength] as? Double
            p.fnum = exif[kCGImagePropertyExifFNumber] as? Double
            p.iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
            p.exposure = exif[kCGImagePropertyExifExposureTime] as? Double
            if let la = gps[kCGImagePropertyGPSLatitude] as? Double, let lo = gps[kCGImagePropertyGPSLongitude] as? Double {
                p.lat = (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -la : la
                p.lon = (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -lo : lo
            }
            if let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
                p.caption = iptc[kCGImagePropertyIPTCCaptionAbstract] as? String
                p.keywords = iptc[kCGImagePropertyIPTCKeywords] as? [String]
            }
        }
        if hashing, let img = hashImage(src, ext: ext) { addHashes(&p, img) }
        return p
    }

    static func addHashes(_ p: inout Photo, _ img: CGImage) {
        if let (h, h8) = PHash.hashes(img) { p.hash = h; p.hash8 = h8 }
    }

    /// Formats Pillow (with pillow-heif) opened in 1.x: hashed from the full picture, as stored (Pillow does not
    /// apply EXIF orientation; pillow-heif turns HEIC upright). Others (camera raw) from an upright 1024-px rendering.
    static let pillowExtensions: Set<String> = ["jpg", "jpeg", "png", "tif", "tiff", "gif", "bmp", "webp", "heic", "heif"]

    /// The picture to hash, as 1.x saw it.
    static func hashImage(_ src: CGImageSource, ext: String) -> CGImage? {
        guard pillowExtensions.contains(ext) else { return thumbnail(src, max: 1024) }
        guard let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        if ext == "heic" || ext == "heif" {
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
            let o = props[kCGImagePropertyOrientation] as? Int ?? 1
            return o > 1 ? (upright(img, o) ?? img) : img
        }
        return img
    }

    /// The picture turned as its EXIF orientation (1–8) says.
    static func upright(_ img: CGImage, _ o: Int) -> CGImage? {
        let w = img.width, h = img.height, swap = o >= 5
        let space = (img.colorSpace?.model == .rgb ? img.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: swap ? h : w, height: swap ? w : h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let W = CGFloat(w), H = CGFloat(h)
        let t: CGAffineTransform
        switch o {
        case 2: t = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: W, ty: 0)
        case 3: t = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: W, ty: H)
        case 4: t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: H)
        case 5: t = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: H, ty: W)
        case 6: t = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: W)
        case 7: t = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 8: t = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: H, ty: 0)
        default: return img
        }
        ctx.concatenate(t)
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        return ctx.makeImage()
    }

    /// The picture made small (upright; from the full image, not an embedded preview that may have borders).
    static func thumbnail(_ src: CGImageSource, max: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max,
            kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// A JPEG preview of a file (a frame for a video).
    static func preview(path: String, max: Int = 480) -> Data? {
        let url = URL(fileURLWithPath: path)
        var img: CGImage?
        if videoExtensions.contains(url.pathExtension.lowercased()) {
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            g.appliesPreferredTrackTransform = true
            g.maximumSize = CGSize(width: max, height: max)
            img = (try? g.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil))
                ?? (try? g.copyCGImage(at: .zero, actualTime: nil))
        } else if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            img = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max] as CFDictionary)
        }
        return img.flatMap(jpeg)
    }

    static func jpeg(_ img: CGImage) -> Data? {
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? d as Data : nil
    }
}
