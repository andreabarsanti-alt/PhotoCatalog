import Foundation

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Run a command and return its exit status and combined output.
@discardableResult
func runCommand(_ executable: String, _ args: [String], cwd: URL? = nil) throws -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = cwd }
    var env = ProcessInfo.processInfo.environment
    env["GIT_TERMINAL_PROMPT"] = "0"   // never hang waiting for a password
    env["LC_ALL"] = "C"
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

func isoNow() -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: Date())
}

/// One JSON style for files RunLog writes besides activities: snake_case keys, sorted, pretty.
enum JSON {
    static func encoder(pretty: Bool = true) -> JSONEncoder {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return e
    }
    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }
    static func string<T: Encodable>(_ v: T, pretty: Bool = false) throws -> String {
        String(decoding: try encoder(pretty: pretty).encode(v), as: UTF8.self)
    }
}

/// A number as short text: at most `places` decimals, trailing zeros dropped ("12.5", "3", "-0.25").
func num(_ v: Double, _ places: Int) -> String {
    guard v.isFinite else { return "null" }
    var s = String(format: "%.\(places)f", v)
    if s.contains(".") {
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
    }
    return s == "-0" ? "0" : s
}

/// Atomic write: a temporary file next to the target, then a rename.
func writeAtomically(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let tmp = url.deletingPathExtension().appendingPathExtension("tmp")
    try Data(text.utf8).write(to: tmp)
    _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
}

/// This Mac's name: chosen by the user and shared by every app and account on the Mac (BackupManager uses the
/// same file), never synced: /Users/Shared/.machine-name, one line. Until one is chosen, the computer name.
enum Machine {
    static let nameFile = URL(fileURLWithPath: "/Users/Shared/.machine-name")
    static var computerName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }
    static var chosenName: String? {
        let s = (try? String(contentsOf: nameFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }
    static var name: String { chosenName ?? computerName }
    static func setName(_ n: String) throws {
        let s = n.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw AppError("The name can't be empty.") }
        try (s + "\n").write(to: nameFile, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: nameFile.path)
    }
    static var user: String { NSUserName() }
}
