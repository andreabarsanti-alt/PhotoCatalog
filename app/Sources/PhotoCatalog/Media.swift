import Foundation
import ImageIO
import CoreGraphics
import AVFoundation
import UniformTypeIdentifiers

/// Perceptual hash (pHash, as in Python's imagehash): the picture in grey at (4·n)², its 2-D DCT, the n×n lowest
/// frequencies, one bit per coefficient above their median. n = 16 (256 bits) groups the same picture; n = 8 (64
/// bits) is compared by Hamming distance for near matches.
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

    /// Grey pixels of the image squeezed to side × side.
    static func grey(_ img: CGImage, side: Int) -> [Double]? {
        var px = [UInt8](repeating: 0, count: side * side)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return ok ? px.map(Double.init) : nil
    }

    static func hash(_ img: CGImage, size n: Int) -> String? {
        let N = n * 4
        guard let g = grey(img, side: N) else { return nil }
        let c = table(N)
        // rows: tmp = g · Cᵀ (only the first n columns are needed), then low = C[0..<n] · tmp
        var tmp = [Double](repeating: 0, count: N * n)
        for y in 0..<N { for k in 0..<n {
            var s = 0.0; for x in 0..<N { s += g[y * N + x] * c[k * N + x] }; tmp[y * n + k] = s } }
        var low = [Double](repeating: 0, count: n * n)
        for k in 0..<n { for j in 0..<n {
            var s = 0.0; for y in 0..<N { s += c[k * N + y] * tmp[y * n + j] }; low[k * n + j] = s } }
        let sorted = low.sorted()
        let med = n * n % 2 == 0 ? (sorted[n * n / 2 - 1] + sorted[n * n / 2]) / 2 : sorted[n * n / 2]
        var hex = ""; var nibble = 0
        for (i, v) in low.enumerated() {
            nibble = nibble << 1 | (v > med ? 1 : 0)
            if i % 4 == 3 { hex += String(nibble, radix: 16); nibble = 0 }
        }
        return hex
    }

    static func bits(_ hex: String) -> Int { hex.reduce(0) { $0 + (Int(String($1), radix: 16) ?? 0).nonzeroBitCount } }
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
        if videoExtensions.contains(ext) {
            p.video = true
            let asset = AVURLAsset(url: url)
            if let t = asset.tracks(withMediaType: .video).first {
                let s = t.naturalSize.applying(t.preferredTransform)
                p.w = Int(abs(s.width)); p.h = Int(abs(s.height))
            }
            if let d = asset.creationDate?.dateValue { p.taken = local(d) }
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
            p.added = exifDate(exif[kCGImagePropertyExifDateTimeDigitized] as? String) ?? exifDate(tiff[kCGImagePropertyTIFFDateTime] as? String)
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
        if hashing, let img = thumbnail(src, max: 256) { addHashes(&p, img) }
        return p
    }

    static func addHashes(_ p: inout Photo, _ img: CGImage) {
        p.hash = PHash.hash(img, size: 16)
        p.hash8 = PHash.hash(img, size: 8)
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
