import AppKit
import WebKit
import UniformTypeIdentifiers

/// Bridge: `window.webkit.messageHandlers.api.postMessage({method, path, body})` → Promise<JSON string>.
final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var app: AppDelegate?

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let msg = message.body as? [String: Any], let method = msg["method"] as? String,
              let path = msg["path"] as? String, let api = app?.api
        else { return replyHandler(nil, "Bad request") }
        var body: [String: Any] = [:]
        if let s = msg["body"] as? String, let d = s.data(using: .utf8),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { body = o }
        DispatchQueue.global(qos: .userInitiated).async {
            let result: (Any?, String?)
            do { result = (try api.handle(method: method, path: path, body: body), nil) }
            catch { result = (nil, error.localizedDescription) }
            DispatchQueue.main.async { replyHandler(result.0, result.1) }
        }
    }
}

/// Photo previews for the page: `photo://preview/<id, percent-encoded>`.
final class PreviewScheme: NSObject, WKURLSchemeHandler {
    weak var app: AppDelegate?
    private var stopped = Set<ObjectIdentifier>()
    private let lock = NSLock()

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let url = task.request.url
        let id = url.map { String($0.path.dropFirst()) }?.removingPercentEncoding ?? ""
        let api = app?.api
        DispatchQueue.global(qos: .userInitiated).async {
            let data = api?.preview(id)
            DispatchQueue.main.async {
                self.lock.lock(); let gone = self.stopped.remove(ObjectIdentifier(task)) != nil; self.lock.unlock()
                if gone { return }
                if let data, let url {
                    task.didReceive(URLResponse(url: url, mimeType: "image/jpeg", expectedContentLength: data.count, textEncodingName: nil))
                    task.didReceive(data); task.didFinish()
                } else { task.didFailWithError(AppError("No preview")) }
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        lock.lock(); stopped.insert(ObjectIdentifier(task)); lock.unlock()
    }
}

final class PageLog: NSObject, WKScriptMessageHandler {
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        NSLog("page: %@", String(describing: message.body))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    var api: API?
    let bridge = Bridge()
    let previews = PreviewScheme()
    let pageLog = PageLog()
    static let dataRootKey = "dataRoot"
    static let defaultData = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/PhotoCatalogs")

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        bridge.app = self; previews.app = self
        let ucc = WKUserContentController()
        ucc.addScriptMessageHandler(bridge, contentWorld: .page, name: "api")
        ucc.add(pageLog, name: "log")
        ucc.addUserScript(WKUserScript(source: """
            window.addEventListener("error", e => window.webkit.messageHandlers.log.postMessage(`${e.message} @${e.filename}:${e.lineno}`));
            window.addEventListener("unhandledrejection", e => window.webkit.messageHandlers.log.postMessage(`unhandled: ${e.reason}`));
            const _ce = console.error; console.error = (...a) => { window.webkit.messageHandlers.log.postMessage(a.join(" ")); _ce(...a); };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let conf = WKWebViewConfiguration()
        conf.userContentController = ucc
        conf.setURLSchemeHandler(previews, forURLScheme: "photo")
        webView = WKWebView(frame: .zero, configuration: conf)
        webView.setValue(false, forKey: "drawsBackground")
        webView.uiDelegate = self
        if #available(macOS 13.3, *) { webView.isInspectable = true }

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "PhotoCatalog"
        window.contentView = webView
        window.minSize = NSSize(width: 800, height: 520)
        window.setFrameAutosaveName("Main")
        if !window.setFrameUsingName("Main") { window.center() }
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--data"), i + 1 < args.count, open(dataRoot: URL(fileURLWithPath: args[i + 1]), remember: false) { return }
        if let saved = UserDefaults.standard.string(forKey: Self.dataRootKey), open(dataRoot: URL(fileURLWithPath: saved)) { return }
        if Git(root: Self.defaultData).isRepo, open(dataRoot: Self.defaultData) { return }
        chooseDataFolder(firstRun: true)
    }

    /// Backup Manager may have scanned meanwhile.
    func applicationDidBecomeActive(_ note: Notification) { api?.followSoon(); api?.sync.cameBack() }
    func applicationDidResignActive(_ note: Notification) { api?.sync.left() }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let api, api.sync.close({ app.reply(toApplicationShouldTerminate: true) }) else { return .terminateNow }
        return .terminateLater
    }
    func applicationWillTerminate(_ note: Notification) { if let api, !api.sync.closed { api.flush() } }

    // MARK: sync

    /// Whether the page would lose nothing if the catalog were read again now. Waits for the page: not on the main thread.
    func pageReady() -> Bool {
        let done = DispatchSemaphore(value: 0)
        var ok = false
        DispatchQueue.main.async { [self] in
            guard NSApp.modalWindow == nil, let webView else { done.signal(); return }
            webView.evaluateJavaScript("!!(window.canReload && window.canReload())") { r, _ in ok = r as? Bool ?? false; done.signal() }
        }
        return done.wait(timeout: .now() + 3) == .success && ok
    }

    func showSync() {
        guard let api, let s = try? api.json(api.sync.view()) else { return }
        DispatchQueue.main.async { [weak self] in self?.webView?.evaluateJavaScript("window.onSync && window.onSync(\(s))") }
    }

    @objc func setAutoSync(_ sender: NSMenuItem) {
        guard let m = (sender.representedObject as? String).flatMap(SyncMode.init) else { return }
        SyncMode.current = m
        showSyncMode(sender.menu)
        if m != .off { api?.sync.opened() }
        DispatchQueue.global().async { self.showSync() }
    }
    func showSyncMode(_ menu: NSMenu?) { for i in menu?.items ?? [] { i.state = i.representedObject as? String == SyncMode.current.rawValue ? .on : .off } }

    // MARK: page dialogs

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = NSAlert(); a.messageText = message; a.runModal(); completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let lines = message.components(separatedBy: "\n\n")
        let a = NSAlert()
        a.messageText = lines.first ?? message
        a.informativeText = lines.dropFirst().joined(separator: "\n\n")
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        completionHandler(a.runModal() == .alertFirstButtonReturn)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let a = NSAlert()
        a.messageText = prompt
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = defaultText ?? ""
        a.accessoryView = field
        a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        completionHandler(a.runModal() == .alertFirstButtonReturn ? field.stringValue : nil)
    }

    // MARK: data folder

    @discardableResult
    func open(dataRoot: URL, remember: Bool = true) -> Bool {
        guard FileManager.default.fileExists(atPath: dataRoot.path) else { return false }
        if Machine.chosenName == nil { askMachineName(firstRun: true) }
        // with a folder given on the command line, Backup Manager's data only when given too (--bm <folder>)
        let args = CommandLine.arguments
        let bm = args.firstIndex(of: "--bm").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1]) : nil } ?? (args.contains("--data") ? nil : BackupManager.dataFolder())
        let a = API(root: dataRoot, bm: bm)
        a.onChange = { [weak self] in DispatchQueue.main.async { self?.notifyPage() } }
        a.reveal = { u in DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
        a.choose = { message, prompt, folders, exts, create in
            var picked: URL?
            let pick = {
                let p = NSOpenPanel()
                p.canChooseDirectories = folders; p.canChooseFiles = !folders; p.canCreateDirectories = create
                p.treatsFilePackagesAsDirectories = false
                if !exts.isEmpty { p.allowedContentTypes = exts.compactMap { UTType(filenameExtension: $0) } }
                p.message = message; p.prompt = prompt
                if p.runModal() == .OK { picked = p.url }
            }
            if Thread.isMainThread { pick() } else { DispatchQueue.main.sync(execute: pick) }
            return picked
        }
        a.sync.ready = { [weak self] in self?.pageReady() ?? false }
        a.sync.onStatus = { [weak self] in self?.showSync() }
        api = a
        a.followSoon()
        a.sync.opened()
        if remember { UserDefaults.standard.set(dataRoot.path, forKey: Self.dataRootKey) }
        loadPage()
        return true
    }

    @objc func chooseDataFolderMenu(_ sender: Any?) { chooseDataFolder(firstRun: false) }

    func chooseDataFolder(firstRun: Bool) {
        let a = NSAlert()
        a.messageText = firstRun ? "Where is your photo catalog?" : "Change data folder"
        a.informativeText = "The catalog lives in a branch of your own private repository on GitHub. "
            + "Choose a folder where it is already checked out (e.g. PhotoCatalogs in Pictures), or clone it from GitHub."
        a.addButton(withTitle: "Clone from GitHub…")
        a.addButton(withTitle: "Choose Folder…")
        a.addButton(withTitle: firstRun ? "Quit" : "Cancel")
        switch a.runModal() {
        case .alertFirstButtonReturn: cloneDataRepo(firstRun: firstRun)
        case .alertSecondButtonReturn:
            let p = NSOpenPanel()
            p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
            p.message = "Choose your PhotoCatalogs folder"
            if p.runModal() == .OK, let url = p.url {
                if !open(dataRoot: url) { chooseDataFolder(firstRun: firstRun) }
            } else if firstRun { chooseDataFolder(firstRun: true) }
        default: if firstRun { NSApp.terminate(nil) }
        }
    }

    func cloneDataRepo(firstRun: Bool) {
        let a = NSAlert()
        a.messageText = "Clone the photo catalog"
        a.informativeText = "Your private data repository and the branch for PhotoCatalog."
        let (box, field, branchField) = repoFields(url: DataRepo.url, branch: DataRepo.branch)
        a.accessoryView = box
        a.addButton(withTitle: "Next…")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return chooseDataFolder(firstRun: firstRun) }
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.message = "Choose where to put the PhotoCatalogs folder (Pictures is usual)"
        p.prompt = "Clone Here"
        p.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
        guard p.runModal() == .OK, let parent = p.url else { return chooseDataFolder(firstRun: firstRun) }
        let dest = parent.appendingPathComponent("PhotoCatalogs")
        DataRepo.url = field.stringValue.trimmingCharacters(in: .whitespaces)
        DataRepo.branch = branchField.stringValue.trimmingCharacters(in: .whitespaces)
        do {
            try Git.clone(DataRepo.url, into: dest)
            open(dataRoot: dest)
        } catch {
            alert("Clone failed", error.localizedDescription
                  + "\n\nFor a private repository, sign in to GitHub first (for example with `gh auth login` in Terminal).")
            chooseDataFolder(firstRun: firstRun)
        }
    }

    func repoFields(url: String, branch: String) -> (NSView, NSTextField, NSTextField) {
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 56))
        let field = NSTextField(frame: NSRect(x: 0, y: 30, width: 420, height: 24))
        field.placeholderString = "https://github.com/you/your-data-repo.git"
        field.stringValue = url
        let branchField = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        branchField.placeholderString = "branch"
        branchField.stringValue = branch
        box.addSubview(field); box.addSubview(branchField)
        return (box, field, branchField)
    }

    @objc func editDataRepo(_ sender: Any?) {
        guard let root = api?.root else { return }
        let git = Git(root: root)
        let current = (try? git.run("remote", "get-url", "origin"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? DataRepo.url
        let branch = (try? git.run("rev-parse", "--abbrev-ref", "HEAD"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? DataRepo.branch
        let a = NSAlert()
        a.messageText = "Data repository"
        a.informativeText = "Where Sync pushes and pulls this data folder (\(root.path)). The branch is fixed for an existing folder."
        let (box, field, branchField) = repoFields(url: current, branch: branch)
        branchField.isEditable = false
        a.accessoryView = box
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let url = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return }
        do {
            if url != current { _ = try git.run("remote", "set-url", "origin", url) }
            DataRepo.url = url; DataRepo.branch = branch
        } catch { alert("Could not change the repository", error.localizedDescription) }
    }

    @objc func revealDataFolder(_ sender: Any?) {
        if let root = api?.root { NSWorkspace.shared.activateFileViewerSelecting([root]) }
    }

    // MARK: this Mac's name

    /// Shared with BackupManager and every account on this Mac (/Users/Shared/.machine-name).
    func askMachineName(firstRun: Bool) {
        let a = NSAlert()
        a.messageText = firstRun ? "Name this Mac" : "This Mac's name"
        a.informativeText = "The catalog is shared by all your Macs, and photos in folders, Lightroom catalogs and Photos libraries "
            + "are on one of them. Choose a name for this Mac; your other apps and accounts on this Mac use it too."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = Machine.name
        a.accessoryView = field
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: firstRun ? "Use “\(Machine.computerName)”" : "Cancel")
        a.window.initialFirstResponder = field
        let r = a.runModal()
        let old = Machine.name
        let new = r == .alertFirstButtonReturn ? field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) : (firstRun ? Machine.computerName : "")
        guard !new.isEmpty, new != Machine.chosenName else { return }
        if let cat = api?.cat, cat.sources.values.contains(where: { $0.machine == new }) {
            let w = NSAlert()
            w.messageText = "PhotoCatalog already has catalogs or folders on a Mac named “\(new)”"
            w.informativeText = "Use this name only if this Mac replaces that one: its folders and libraries will then count as on this Mac."
            w.addButton(withTitle: "Use the Name"); w.addButton(withTitle: "Cancel")
            guard w.runModal() == .alertFirstButtonReturn else { return firstRun ? askMachineName(firstRun: true) : () }
        }
        do { try Machine.setName(new) } catch { return alert("Could not save the name", error.localizedDescription) }
        // This Mac's sources follow a rename.
        if !firstRun, let api {
            let mine = api.cat.sources.values.filter { $0.machine == old }
            for s in mine { try? api.cat.updateSource(s.id) { $0.machine = new; if $0.kind == .photos { $0.name = "Photos (\(new), \($0.user))" } } }
            if !mine.isEmpty { api.git.commit("This Mac is now named “\(new)”") }
            notifyPage()
        }
    }

    @objc func editMachineName(_ sender: Any?) { askMachineName(firstRun: false) }

    // MARK: page

    var webDir: URL {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: r.appendingPathComponent("index.html").path) { return r }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../visualizer").standardizedFileURL
    }

    /// `--route "#/review"` opens a view at launch. PC_SNAPSHOT=<file.png> saves a picture of the window after
    /// PC_WAIT seconds (default 4) and quits: for checking layouts.
    func loadPage() {
        var url = webDir.appendingPathComponent("index.html")
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--route"), i + 1 < args.count, let u = URL(string: url.absoluteString + args[i + 1]) { url = u }
        webView.loadFileURL(url, allowingReadAccessTo: webDir)
        if let shot = ProcessInfo.processInfo.environment["PC_SNAPSHOT"] {
            let wait = Double(ProcessInfo.processInfo.environment["PC_WAIT"] ?? "4") ?? 4
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                let js = ProcessInfo.processInfo.environment["PC_EVAL"]
                if let js { self?.webView.evaluateJavaScript(js) { r, e in print("eval:", r ?? "nil", e.map { "\($0)" } ?? "") } }
                DispatchQueue.main.asyncAfter(deadline: .now() + (js == nil ? 0 : Double(ProcessInfo.processInfo.environment["PC_EVAL_WAIT"] ?? "2") ?? 2)) {
                    self?.webView.takeSnapshot(with: nil) { img, _ in
                        if let img, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                           let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: shot)) }
                        NSApp.terminate(nil)
                    }
                }
            }
        }
    }

    @objc func reload(_ sender: Any?) { if let api, !api.busy { api.cat.reload(); api.followSoon() }; loadPage() }
    func notifyPage() { webView?.evaluateJavaScript("window.onDataChanged && window.onDataChanged()") }

    @objc func go(_ sender: NSMenuItem) {
        if let route = sender.representedObject as? String { webView?.evaluateJavaScript("location.hash = '\(route)'") }
        window?.makeKeyAndOrderFront(nil)
    }
    @objc func toggleAssistant(_ sender: Any?) { webView?.evaluateJavaScript("window.chat && window.chat.toggle(); 1") }
    @objc func syncData(_ sender: Any?) { webView?.evaluateJavaScript("window.actions && window.actions.sync()") }

    func alert(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }

    func installUpdate(_ u: UpdateInfo) {
        DispatchQueue.global(qos: .userInitiated).async {
            do { Update.relaunch(try Update.install(u)) }
            catch {
                DispatchQueue.main.async {
                    let a = NSAlert(); a.messageText = "Could not install PhotoCatalog \(u.latest ?? "")"
                    a.informativeText = error.localizedDescription; a.runModal()
                }
            }
        }
    }

    @objc func checkForUpdates(_ sender: Any?) {
        DispatchQueue.global(qos: .userInitiated).async {
            let u = Update.check()
            DispatchQueue.main.async {
                let a = NSAlert()
                if u.newer, let latest = u.latest {
                    a.messageText = "PhotoCatalog \(latest) is available"
                    a.informativeText = "You have \(u.current).\n\n\(u.notes ?? "")"
                    a.addButton(withTitle: "Download & Install"); a.addButton(withTitle: "Later")
                    if a.runModal() == .alertFirstButtonReturn { self.installUpdate(u) }
                } else {
                    a.messageText = u.error != nil ? "Could not check for updates" : "PhotoCatalog is up to date"
                    a.informativeText = u.error ?? "Version \(u.current)\(u.latest.map { " (latest release: \($0))" } ?? "")."
                    a.runModal()
                }
            }
        }
    }


    // MARK: menu

    func buildMenu() {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let host = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            host.submenu = m
            main.addItem(host)
        }
        func item(_ t: String, _ a: Selector?, _ k: String = "", mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            return i
        }
        func route(_ t: String, _ r: String, _ k: String) -> NSMenuItem {
            let i = item(t, #selector(go(_:)), k); i.representedObject = r; return i
        }
        let auto = item("Automatic Sync", nil), modes = NSMenu(title: "Automatic Sync")
        for m in SyncMode.allCases { let i = item(m.title, #selector(setAutoSync(_:))); i.representedObject = m.rawValue; modes.addItem(i) }
        auto.submenu = modes; showSyncMode(modes)
        sub("PhotoCatalog", [
            item("About PhotoCatalog", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(checkForUpdates(_:))),
            .separator(),
            item("This Mac's Name…", #selector(editMachineName(_:))),
            item("Change Data Folder…", #selector(chooseDataFolderMenu(_:))),
            item("Data Repository…", #selector(editDataRepo(_:))),
            auto,
            item("Show Data Folder in Finder", #selector(revealDataFolder(_:))),
            .separator(),
            item("Hide PhotoCatalog", #selector(NSApplication.hide(_:)), "h"),
            item("Quit PhotoCatalog", #selector(NSApplication.terminate(_:)), "q"),
        ])
        sub("File", [item("Sync", #selector(syncData(_:)), "s")])
        sub("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", mods: [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        sub("View", [
            route("Catalogs", "#/", "1"), route("Explore", "#/explore", "f"), route("Find Duplicates", "#/find", "2"), route("Review", "#/review", "3"),
            route("Clean & Export", "#/clean", "4"), route("Help", "#/help", "?"),
            .separator(),
            item("Show or Hide the Assistant", #selector(toggleAssistant(_:)), "a", mods: [.command, .shift]),
            item("Reload", #selector(reload(_:)), "r"),
        ])
        sub("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        NSApp.mainMenu = main
    }
}

/// Headless use (data folder from the app's settings, or `--data <folder>`):
///   --api /api/...     what the page receives, on the catalog in --data <folder> (required) (add --post '<json>' to send a POST); long tasks run to the end
///   --hash <file>      the perceptual hashes of a picture (test aid)
func runCLI() -> Never {
    let args = CommandLine.arguments
    func opt(_ k: String) -> String? { args.firstIndex(of: k).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    if let f = opt("--hash") {
        guard let p = Media.read(path: f, key: f) else { print("unreadable"); exit(1) }
        print(try! JSON.string(p, pretty: true)); exit(0)
    }
    // a test aid: never on the catalog in use by accident (a --data that did not arrive whole once cleared real decisions)
    guard let root = opt("--data") else { FileHandle.standardError.write(Data("--api needs --data <folder>\n".utf8)); exit(2) }
    // --bm <folder>: Backup Manager's data (never the real one by accident: changes are reported to it)
    let api = API(root: URL(fileURLWithPath: (root as NSString).expandingTildeInPath), bm: opt("--bm").map { URL(fileURLWithPath: $0) }, now: true)
    // --choose <path>: what a folder/file picker would return (test aid)
    if let c = opt("--choose") { api.choose = { _, _, _, _, _ in URL(fileURLWithPath: c) } }
    do {
        if let path = opt("--api") {
            let post = opt("--post").flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            print(try api.handle(method: post == nil ? "GET" : "POST", path: path, body: post ?? [:]))
            // wait for a task it started, printing its progress
            var last = ""
            while api.busy {
                Thread.sleep(forTimeInterval: 0.5)
                if let j = api.jobView() { let s = "\(j.done)/\(j.total) \(j.detail)"; if s != last { FileHandle.standardError.write(Data((s + "\n").utf8)); last = s } }
            }
            if let j = api.jobView(), j.finished {
                for l in j.log { print("  " + l) }
                print(j.error.map { "Error: " + $0 } ?? j.result ?? "")
            }
            exit(0)
        }
    } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    print("Unknown option"); exit(2)
}

if ["--api", "--hash"].contains(where: CommandLine.arguments.contains) { runCLI() }
if let o = CommandLine.arguments.dropFirst().first(where: { $0.hasPrefix("--") && !["--route", "--data", "--bm"].contains($0) }) {
    print("Unknown option \(o)"); exit(2)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
