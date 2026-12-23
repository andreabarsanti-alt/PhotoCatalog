import Foundation
import JavaScriptCore

/// A rule written as a JavaScript expression, true for the photos to keep. Every field of the photo is a variable
/// (`name`, `orig`, `path`, `type`, `size` in MB, `w`, `h`, `dims` longer side, `taken`, `added`, `modified` as
/// "YYYY-MM-DDTHH:MM:SS", `make`, `model`, `lens`, `focal`, `fnum`, `iso`, `exposure`, `lat`, `lon`, `caption`,
/// `keywords` (array), `edited`, `favorite`, `live`, `burst`, `video`, `gray`, `rating`, `pick`, `color`, `wb`,
/// `source`, `kind`, `here`, `lightroom` and `catalogs`, arrays of names). About the photo's group (its photos still undecided): `count`, `min("field")`,
/// `max("field")`. A photo that lacks a field the formula reads, or for which it fails, is left undecided;
/// `has("field")` tests whether the photo has a value.
final class Formula {
    let expression: String
    private let ctx: JSContext
    private let fn: JSValue

    init(_ expression: String) throws {
        self.expression = expression
        guard let c = JSContext() else { throw AppError("JavaScript is not available.") }
        ctx = c
        let names = Formula.variables.map { "\"\($0)\"" }.joined(separator: ",")
        // The photo's fields are read through a proxy, to know whether the formula used one the photo does not have:
        // then the result is undefined (the photo is left undecided). The group: count, min, max; has() tests a value.
        let src = "(function() { const vars = new Set([\(names)]); return function(p, g) {"
            + " const count = g.length;"
            + " const vals = f => g.map(x => x[f]).filter(v => v !== undefined && v !== null);"
            + " const min = f => { const v = vals(f); return v.length ? v.reduce((a, b) => b < a ? b : a) : undefined; };"
            + " const max = f => { const v = vals(f); return v.length ? v.reduce((a, b) => b > a ? b : a) : undefined; };"
            + " const has = f => p[f] !== undefined && p[f] !== null;"
            + " let missing = false;"
            + " const scope = new Proxy({}, { has: (t, k) => vars.has(k), get: (t, k) => { if (typeof k !== 'string') return undefined;"
            + "   const v = p[k]; if (v === undefined || v === null) missing = true; return v; } });"
            + " let r; with (scope) { r = (\n\(expression)\n); }"
            + " return missing ? undefined : !!r; }; })()"
        var err: String?
        c.exceptionHandler = { _, e in err = e?.toString() }
        let f = c.evaluateScript(src)
        if let err { throw AppError("The formula does not read: \(Formula.clean(err))") }
        guard let f, !f.isUndefined else { throw AppError("The formula does not read.") }
        fn = f
    }

    static let variables = ["name", "orig", "path", "type", "size", "w", "h", "dims", "taken", "added", "modified", "make", "model",
                            "lens", "focal", "fnum", "iso", "exposure", "lat", "lon", "caption", "keywords", "edited", "favorite",
                            "live", "burst", "video", "gray", "rating", "pick", "color", "wb", "source", "kind", "here", "lightroom", "catalogs", "tags"]

    static func clean(_ s: String) -> String { s.replacingOccurrences(of: "SyntaxError: ", with: "") }

    /// The photo as the formula sees it (missing values left out, so they are undefined).
    static func object(_ s: Source, _ p: Photo) -> [String: Any] {
        var o: [String: Any] = ["source": s.name, "kind": s.kind.rawValue, "here": Place.here(s, p), "video": p.video ?? false]
        func put(_ k: String, _ v: Any?) { if let v { o[k] = v } }
        put("name", p.name); put("orig", p.orig); put("path", Place.file(s, p)); put("type", p.type)
        put("size", p.size.map { Double($0) / 1_000_000 }); put("w", p.w); put("h", p.h)
        put("dims", p.w.flatMap { w in p.h.map { max(w, $0) } })
        put("taken", p.taken); put("added", p.added); put("modified", p.modified)
        put("make", p.make); put("model", p.model); put("lens", p.lens); put("focal", p.focal); put("fnum", p.fnum)
        put("iso", p.iso); put("exposure", p.exposure); put("lat", p.lat); put("lon", p.lon); put("caption", p.caption)
        put("keywords", p.keywords); put("edited", p.edited); put("favorite", p.favorite); put("live", p.live)
        put("burst", p.burst); put("gray", p.gray); put("rating", p.rating); put("pick", p.pick); put("color", p.color); put("wb", p.wb)
        put("lightroom", p.lightroom); put("catalogs", p.catalogs); put("tags", p.tags)
        return o
    }

    /// Throws when the formula names something that does not exist (a misspelt field), tried on an empty photo.
    func probe() throws {
        var e: String?
        ctx.exceptionHandler = { _, x in e = x?.toString() }
        _ = fn.call(withArguments: [[String: Any](), [[String: Any]()]])
        if let e, e.hasPrefix("ReferenceError") || e.hasPrefix("SyntaxError") {
            throw AppError("The formula does not read: \(Formula.clean(e.replacingOccurrences(of: "ReferenceError: ", with: "")))")
        }
    }

    /// For each photo of a group: true (keep), false, or nil (the formula failed for it).
    func evaluate(_ group: [[String: Any]]) -> [Bool?] {
        guard let g = JSValue(object: group, in: ctx) else { return group.map { _ in nil } }
        return (0..<group.count).map { i in
            var failed = false
            ctx.exceptionHandler = { _, _ in failed = true }
            let r = fn.call(withArguments: [g.atIndex(i) as Any, g])
            guard !failed, let r, !r.isUndefined else { return nil }
            return r.toBool()
        }
    }
}
