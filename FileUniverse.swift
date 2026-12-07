// File Universe — a live wallpaper that turns your files into a multiverse.
// The folder you pick is you, at the top. Its folders are universes, theirs are galaxies, then star systems,
// then ringed giants, and every file is a planet.
// Click to fly somewhere, double-click to open it, right-click to show it in Finder.
// Menu bar ✦ to refresh, pick a different folder, or quit.

import Cocoa
import WebKit

// MARK: - Scanning

/// Column-per-field so huge folders stay small to send to the page.
struct UniversePayload: Encodable {
    let rootKey: String
    let modified: [Int64]
    let rootName: String
    let truncated: Bool
    let parent: [Int]
    let dir: [UInt8]
    let size: [Int64]
    let name: [String]
}

struct ScanResult {
    let json: String
    let paths: [URL]
}

enum Scanner {
    static let maxNodes = 150_000
    static let maxDepth = 16

    /// Folders that hold thousands of machine-made files. They show up as one planet instead.
    static let collapse: Set<String> = [
        "node_modules", "Pods", "DerivedData", "__pycache__", "site-packages", "venv", "env",
        "bower_components", "vendor", ".build", "build", "dist", "target", "Carthage", "Caches"
    ]
    /// Skipped completely when they sit directly inside your home folder.
    static let skipAtHome: Set<String> = ["Library", "Applications"]

    static func scan(_ root: URL) -> ScanResult {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let keySet = Set(keys)
        let rootName = fm.displayName(atPath: root.path)
        let isHome = root.standardizedFileURL.path == fm.homeDirectoryForCurrentUser.standardizedFileURL.path

        var parent: [Int] = [-1]
        var dir: [UInt8] = [1]
        var size: [Int64] = [0]
        var name: [String] = [rootName]
        var modified: [Int64] = [0]
        var paths: [URL] = [root]
        var truncated = false

        // Breadth-first, so if there are too many files we keep the ones nearest the top.
        var queue: [(url: URL, id: Int, depth: Int)] = [(root, 0, 0)]
        var head = 0
        scanning: while head < queue.count {
            let current = queue[head]
            head += 1
            guard let items = try? fm.contentsOfDirectory(at: current.url,
                                                          includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles]) else { continue }
            let sorted = items.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            for item in sorted {
                let itemName = item.lastPathComponent
                if isHome && current.depth == 0 && skipAtHome.contains(itemName) { continue }
                if name.count >= maxNodes { truncated = true; break scanning }
                let values = try? item.resourceValues(forKeys: keySet)
                if values?.isSymbolicLink == true { continue }
                // Apps, Photos libraries and machine-made folders become a single planet.
                let isDir = (values?.isDirectory ?? false)
                    && !(values?.isPackage ?? false)
                    && !collapse.contains(itemName)
                let id = name.count
                parent.append(current.id)
                dir.append(isDir ? 1 : 0)
                size.append(Int64(values?.fileSize ?? 0))
                name.append(itemName)
                modified.append(Int64(values?.contentModificationDate?.timeIntervalSince1970 ?? 0))
                paths.append(item)
                if isDir && current.depth + 1 < maxDepth {
                    queue.append((item, id, current.depth + 1))
                }
            }
        }

        let payload = UniversePayload(rootKey: root.path, modified: modified, rootName: rootName, truncated: truncated,
                                      parent: parent, dir: dir, size: size, name: name)
        let data = (try? JSONEncoder().encode(payload)) ?? Data("{\"name\":[],\"parent\":[],\"dir\":[],\"size\":[]}".utf8)
        return ScanResult(json: String(decoding: data, as: UTF8.self), paths: paths)
    }
}

// MARK: - Window that lives on the desktop

final class DesktopWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class UniverseWebView: WKWebView {
    // React to the very first click, even when another app is in front.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private var window: DesktopWindow!
    private var webView: UniverseWebView!
    private var statusItem: NSStatusItem!
    private var lowPowerItem: NSMenuItem!

    private var paths: [URL] = []
    private var latestJSON: String?
    private var pushedJSON: String?
    private var resetOnNextPush = false
    private var pageReady = false
    private var refreshTimer: Timer?

    private let defaults = UserDefaults.standard

    private var rootURL: URL {
        get {
            if let saved = defaults.string(forKey: "rootPath") { return URL(fileURLWithPath: saved) }
            return FileManager.default.homeDirectoryForCurrentUser   // your whole home folder
        }
        set { defaults.set(newValue.path, forKey: "rootPath") }
    }

    private var lowPower: Bool {
        get { defaults.bool(forKey: "lowPower") }
        set { defaults.set(newValue, forKey: "lowPower") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // no Dock icon, lives in the menu bar
        buildWindow()
        buildMenu()
        rescan()

        refreshTimer = Timer.scheduledTimer(timeInterval: 300, target: self,
                                            selector: #selector(rescan), userInfo: nil, repeats: true)

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)

        // Stop completely while the display is asleep; slow down while you're using other apps.
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(activeChanged),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(activeChanged),
                                               name: NSApplication.didResignActiveNotification, object: nil)
    }

    // MARK: Window

    private func buildWindow() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        window = DesktopWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrame(screen.frame, display: false)
        // Just above the desktop icons, below every normal window.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "universe")
        webView = UniverseWebView(frame: NSRect(origin: .zero, size: screen.frame.size), configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        window.contentView = webView

        guard let webDir = Bundle.main.resourceURL?.appendingPathComponent("web") else { return }
        webView.loadFileURL(webDir.appendingPathComponent("universe.html"), allowingReadAccessTo: webDir)
        window.orderFront(nil)
    }

    // If macOS ever stops the page in the background, bring it straight back.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        pageReady = false
        pushedJSON = nil
        webView.reload()
    }

    @objc private func screensChanged() {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        window.setFrame(screen.frame, display: true)
    }

    private var screensAsleep = false

    @objc private func occlusionChanged() { updatePaused() }
    @objc private func screensSlept() { screensAsleep = true; updatePaused() }
    @objc private func screensWoke() { screensAsleep = false; updatePaused() }

    private func updatePaused() {
        // Stop drawing while the display sleeps or apps cover the whole desktop.
        let paused = screensAsleep || !window.occlusionState.contains(.visible)
        runJS("window.setPaused && window.setPaused(\(paused))")
    }

    @objc private func activeChanged() {
        runJS("window.setFocused && window.setFocused(\(NSApp.isActive))")
    }

    // MARK: Menu bar

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "✦"
        statusItem.button?.toolTip = "File Universe"

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Search…", action: #selector(openSearch), keyEquivalent: "f"))
        menu.addItem(NSMenuItem(title: "New Wormhole…", action: #selector(newWormhole), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Refresh Universe", action: #selector(refreshNow), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "Choose Folder…", action: #selector(chooseFolder), keyEquivalent: "o"))
        lowPowerItem = NSMenuItem(title: "Low Power Mode", action: #selector(toggleLowPower), keyEquivalent: "")
        lowPowerItem.state = lowPower ? .on : .off
        menu.addItem(lowPowerItem)
        let clock = NSMenuItem(title: "Show Clock and Greeting", action: #selector(toggleClock(_:)), keyEquivalent: "")
        clock.state = showClock ? .on : .off
        menu.addItem(clock)
        menu.addItem(NSMenuItem(title: "Clock Appearance…", action: #selector(clockAppearance), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Back to Beginning", action: #selector(backToBeginning), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit File Universe", action: #selector(quit), keyEquivalent: "q"))
        for item in menu.items where !item.isSeparatorItem { item.target = self }
        statusItem.menu = menu
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = rootURL
        panel.prompt = "Show This Folder"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            rootURL = url
            resetOnNextPush = true
            rescan()
        }
    }

    @objc private func toggleLowPower() {
        lowPower.toggle()
        lowPowerItem.state = lowPower ? .on : .off
        runJS("window.setLowPower && window.setLowPower(\(lowPower))")
    }

    @objc private func newWormhole() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(webView)
        runJS("window.newWormhole && window.newWormhole()")
    }

    @objc private func openSearch() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(webView)
        runJS("window.focusSearch && window.focusSearch()")
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Data

    private var revision = 0
    private var applications: [String: URL] = [:]
    private var showClock: Bool { defaults.object(forKey: "showClock") as? Bool ?? true }

    private func sendDesktop() {
        let fm = FileManager.default
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        let apps = folders.flatMap { (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: $0), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] }.filter { $0.pathExtension.lowercased() == "app" }
        applications.removeAll()
        let catalog = apps.map { url -> [String: String] in
            let key = "app:" + url.path
            applications[key] = url
            return ["name":url.deletingPathExtension().lastPathComponent, "key":key]
        }
        let config: [String: Any] = ["name": NSFullUserName().components(separatedBy: " ").first ?? NSUserName(), "apps":catalog, "clock":showClock, "wormStyles":defaults.dictionary(forKey:"wormStyles") ?? [:]]
        if let data = try? JSONSerialization.data(withJSONObject: config), let json = String(data: data, encoding: .utf8) {
            runJS("window.setDesktop(" + json + ")")
        }
    }

    @objc private func clockAppearance() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(webView)
        runJS("window.clockAppearance?.()")
    }
    @objc private func backToBeginning() { runJS("window.backToBeginning?.()") }

    @objc private func toggleClock(_ item: NSMenuItem) {
        defaults.set(!showClock, forKey: "showClock")
        item.state = showClock ? .on : .off
        sendDesktop()
    }

    private func report(_ message: String) {
        guard let data = try? JSONEncoder().encode(message), let json = String(data:data, encoding:.utf8) else { return }
        runJS("window.actionMessage(" + json + ")")
    }

    private var isScanning = false
    private var scanAgain = false
    private var manualRefresh = false

    @objc private func refreshNow() {
        manualRefresh = true
        runJS("window.scanStatus && window.scanStatus('scanning')")
        rescan()
    }

    @objc private func rescan() {
        // A big home folder can take a few seconds. Never run two scans at once.
        if isScanning { scanAgain = true; return }
        isScanning = true
        let root = rootURL
        Task.detached(priority: .utility) {
            let result = Scanner.scan(root)
            await MainActor.run { self.finishScan(result) }
        }
    }

    private func finishScan(_ result: ScanResult) {
        isScanning = false
        if scanAgain { scanAgain = false; rescan(); return }   // the folder changed while scanning
        apply(result)
    }

    private func apply(_ result: ScanResult) {
        paths = result.paths
        latestJSON = result.json
        push()
    }

    private func push() {
        guard pageReady, let json = latestJSON else { return }
        let manual = manualRefresh
        manualRefresh = false
        if json == pushedJSON && !resetOnNextPush {   // nothing changed
            if manual { runJS("window.scanStatus && window.scanStatus('same')") }
            return
        }
        revision += 1
        pushedJSON = json
        let reset = resetOnNextPush
        resetOnNextPush = false
        runJS("window.loadUniverse(\(json), \(reset), \(revision))")
        if manual { runJS("window.scanStatus && window.scanStatus('updated')") }
    }

    private func runJS(_ script: String) {
        webView?.evaluateJavaScript(script) { _, error in
            if let error { NSLog("File Universe JS error: %@", error.localizedDescription) }
        }
    }

    // MARK: Messages from the page

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }

        if action == "ready" {
            pageReady = true
            pushedJSON = nil   // a freshly loaded page always needs the data
            if lowPower { runJS("window.setLowPower(true)") }
            if let list = defaults.stringArray(forKey: "wormholes"), let data = try? JSONSerialization.data(withJSONObject: list),
               let json = String(data: data, encoding: .utf8) {
                runJS("window.setWormholes && window.setWormholes(\(json))")
            }
            sendDesktop()
            activeChanged()
            push()
            return
        }

        if action == "wormholes" {   // your shortcuts, kept by the app so they survive restarts
            if let styles = body["styles"] as? [String: [String: String]] { defaults.set(styles, forKey: "wormStyles") }
            if let list = body["list"] as? [String] { defaults.set(Array(list.prefix(9)), forKey: "wormholes") }
            return
        }

        if action == "launchApp", let key = body["key"] as? String, let app = applications[key] {
            _ = NSWorkspace.shared.open(app)
            return
        }

        // The page only ever sends an id; we look up the real path ourselves.
        guard let id = (body["id"] as? NSNumber)?.intValue, id >= 0, id < paths.count else { return }
        let url = paths[id]
        switch action {
        case "rename", "move":
            guard id > 0, (body["revision"] as? Int) == revision else { report("The folder changed. Select the item again."); return }
            let destination: URL
            if action == "rename" {
                guard let name = body["name"] as? String, !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else { report("Enter a valid file name."); return }
                destination = url.deletingLastPathComponent().appendingPathComponent(name)
            } else {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.prompt = "Move Here"
                panel.message = "Move " + url.lastPathComponent
                NSApp.activate(ignoringOtherApps: true)
                guard panel.runModal() == .OK, let folder = panel.url else { return }
                destination = folder.appendingPathComponent(url.lastPathComponent)
            }
            if destination.path == url.path { return }
            do {
                try FileManager.default.moveItem(at: url, to: destination)
                report(action == "rename" ? "Item renamed" : "Item moved")
                rescan()
            } catch { report(error.localizedDescription) }
        case "open":
            _ = NSWorkspace.shared.open(url)          // files open in their usual app, folders in Finder
        case "reveal":
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case "copy":
            NSPasteboard.general.clearContents()
            _ = NSPasteboard.general.setString(url.path, forType: .string)
        default:
            break
        }
    }
}

// MARK: - Start

@main
struct FileUniverseMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
