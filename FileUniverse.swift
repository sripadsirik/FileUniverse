// File Universe — a live wallpaper that turns your files into a multiverse.
// The folder you pick is you, at the top. Its folders are universes, theirs are galaxies, then star systems,
// then ringed giants, and every file is a planet.
// Click to fly somewhere, double-click to open it, right-click for everything else.
// Menu bar ✦ to search, refresh, pick a different folder, change what's shown, or quit.

import Cocoa
import WebKit
import Quartz
import IOKit.ps
import Darwin

// MARK: - What gets scanned

struct ScanOptions: Equatable {
    var showHidden = false
    var showLibrary = false
    var openBuildFolders = false
    var appsUniverse = true
}

/// One file or folder. Folders keep their contents so a change on disk only re-reads that one folder.
final class Node: @unchecked Sendable {   // only touched on FileTree.queue, apart from its fixed url
    let url: URL
    let name: String
    let depth: Int
    var isDir: Bool
    var size: Int64
    var modified: Int64
    var children: [Node]?   // nil: a folder we haven't looked inside yet (it loads when you fly to it)
    var system = false      // the Applications universe: shown and opened, never changed

    init(url: URL, name: String, depth: Int, isDir: Bool, size: Int64, modified: Int64) {
        self.url = url; self.name = name; self.depth = depth
        self.isDir = isDir; self.size = size; self.modified = modified
    }
}

/// Column-per-field so huge folders stay small to send to the page.
struct UniversePayload: Encodable {
    let rootKey: String
    let rootName: String
    let truncated: Bool
    let parent: [Int]
    let dir: [UInt8]
    let size: [Int64]
    let modified: [Int64]
    let name: [String]
    let partial: [Int]   // folders not loaded yet
    let system: [Int]    // the Applications universe
}

struct Snapshot {
    let json: String
    let nodes: [Node]
    let shape: Int       // changes only when something is added, removed or renamed
}

/// Your files, kept in memory. Only touched on `FileTree.queue`.
final class FileTree: @unchecked Sendable {
    static let queue = DispatchQueue(label: "file-universe.tree", qos: .utility)

    nonisolated(unsafe) static var firstLook = 150_000    // loaded up front, nearest the top first
    nonisolated(unsafe) static var lookInside = 25_000    // added when you fly to a folder that isn't loaded yet
    nonisolated(unsafe) static var freshFolder = 5_000    // read straight away when a new folder appears

    /// Folders that hold thousands of machine-made files. They show up as one planet instead.
    static let collapse: Set<String> = [
        "node_modules", "Pods", "DerivedData", "__pycache__", "site-packages", "venv", "env",
        "bower_components", "vendor", ".build", "build", "dist", "target", "Carthage", "Caches", ".git"
    ]
    static let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .isSymbolicLinkKey, .contentModificationDateKey]
    static let appFolders = ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities",
                             FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]

    let root: Node
    let options: ScanOptions
    let isHome: Bool
    private var folders: [String: Node] = [:]   // folder path → node, so a change notice finds its folder fast
    private var apps: Node?

    init(root url: URL, options: ScanOptions) {
        let u = url.standardizedFileURL.resolvingSymlinksInPath()
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.resolvingSymlinksInPath()
        root = Node(url: u, name: FileManager.default.displayName(atPath: u.path), depth: 0, isDir: true, size: 0, modified: 0)
        isHome = u.path == home.path
        self.options = options
    }

    func loadAll() {
        root.children = nil
        folders = [root.url.path: root]
        fill([root], budget: Self.firstLook)
        loadApps()
    }

    private func list(_ dir: Node) -> [Node]? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir.url, includingPropertiesForKeys: Self.keys,
                                                      options: options.showHidden ? [] : [.skipsHiddenFiles]) else { return nil }
        let keySet = Set(Self.keys)
        var out: [Node] = []
        out.reserveCapacity(items.count)
        for item in items {
            let name = item.lastPathComponent
            if name == ".DS_Store" || name == ".localized" { continue }
            if dir === root && isHome && (name == "Applications" || (name == "Library" && !options.showLibrary)) { continue }
            guard let v = try? item.resourceValues(forKeys: keySet), v.isSymbolicLink != true else { continue }
            // Apps, Photos libraries and machine-made folders become a single planet.
            let isDir = (v.isDirectory ?? false) && !(v.isPackage ?? false)
                && (options.openBuildFolders || !Self.collapse.contains(name))
            out.append(Node(url: item, name: name, depth: dir.depth + 1, isDir: isDir, size: Int64(v.fileSize ?? 0),
                            modified: Int64(v.contentModificationDate?.timeIntervalSince1970 ?? 0)))
        }
        out.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return out
    }

    /// Breadth-first, so when there's a lot we keep what's nearest the top. Folders past the budget stay unloaded.
    private func fill(_ start: [Node], budget: Int) {
        var queue = start, head = 0, added = 0
        while head < queue.count && added < budget {
            let dir = queue[head]; head += 1
            guard dir.isDir, dir.children == nil else { continue }
            let kids = list(dir) ?? []
            dir.children = kids
            added += kids.count
            for k in kids where k.isDir { folders[k.url.path] = k; queue.append(k) }
        }
    }

    private func forget(_ n: Node) {
        guard n.isDir else { return }
        folders.removeValue(forKey: n.url.path)
        for k in n.children ?? [] { forget(k) }
    }

    /// Re-read folders that changed on disk. Returns true if anything at all differs.
    func refresh(_ changes: [(path: String, deep: Bool)]) -> Bool {
        var changed = false
        for c in changes {
            var p = c.path
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            if let dir = folders[p] { changed = relist(dir, deep: c.deep) || changed }
        }
        return changed
    }

    private func relist(_ dir: Node, deep: Bool) -> Bool {
        guard dir.isDir, let old = dir.children else { return false }   // never looked inside: nothing to update
        guard let fresh = list(dir) else { return false }               // it's gone: its parent's notice removes it
        var byName: [String: Node] = [:]
        for k in old { byName[k.name] = k }
        var changed = fresh.count != old.count
        var merged: [Node] = [], born: [Node] = []
        merged.reserveCapacity(fresh.count)
        for (i, f) in fresh.enumerated() {
            if let o = byName.removeValue(forKey: f.name) {
                if o.isDir == f.isDir {
                    if o.size != f.size || o.modified != f.modified { o.size = f.size; o.modified = f.modified; changed = true }
                    if i >= old.count || old[i] !== o { changed = true }
                    merged.append(o)
                    continue
                }
                forget(o)
            }
            changed = true
            merged.append(f)
            if f.isDir { folders[f.url.path] = f; born.append(f) }
        }
        for gone in byName.values { forget(gone) }
        dir.children = merged
        if !born.isEmpty { fill(born, budget: Self.freshFolder) }
        if deep { for k in merged where k.isDir && !born.contains(where: { $0 === k }) { changed = relist(k, deep: true) || changed } }
        return changed
    }

    /// Load a folder that wasn't loaded yet, because you went to it.
    func expand(_ n: Node) -> Bool {
        guard n.isDir, n.children == nil, !n.system else { return false }
        fill([n], budget: Self.lookInside)
        return true
    }

    func loadApps() {
        guard options.appsUniverse else { apps = nil; return }
        let fm = FileManager.default
        var seen = Set<String>(), kids: [Node] = []
        for folder in Self.appFolders {
            for url in (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles])) ?? [] where url.pathExtension.lowercased() == "app" {
                let name = url.lastPathComponent
                if !seen.insert(name).inserted { continue }
                let n = Node(url: url, name: name, depth: 2, isDir: false, size: 0, modified: 0)
                n.system = true
                kids.append(n)
            }
        }
        kids.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let node = Node(url: URL(fileURLWithPath: "/Applications"), name: "Applications", depth: 1, isDir: true, size: 0, modified: 0)
        node.children = kids
        node.system = true
        apps = node
    }

    func snapshot() -> Snapshot {
        var parent: [Int] = [], dir: [UInt8] = [], size: [Int64] = [], name: [String] = [], modified: [Int64] = []
        var nodes: [Node] = [], partial: [Int] = [], system: [Int] = []
        var queue: [(Node, Int)] = [(root, -1)], head = 0
        var shape = Hasher()
        while head < queue.count {
            let (n, p) = queue[head]; head += 1
            let id = nodes.count
            nodes.append(n); parent.append(p); dir.append(n.isDir ? 1 : 0); size.append(n.size); name.append(n.name); modified.append(n.modified)
            shape.combine(p); shape.combine(n.isDir); shape.combine(n.name)
            if n.system && (p < 0 || !nodes[p].system) { system.append(id) }
            guard n.isDir else { continue }
            guard let kids = n.children else { partial.append(id); shape.combine(-1); continue }
            for k in kids { queue.append((k, id)) }
            if n === root, let a = apps { queue.append((a, id)) }
        }
        let payload = UniversePayload(rootKey: root.url.path, rootName: root.name, truncated: !partial.isEmpty, parent: parent, dir: dir,
                                      size: size, modified: modified, name: name, partial: partial, system: system)
        let data = (try? JSONEncoder().encode(payload)) ?? Data("{\"name\":[],\"parent\":[],\"dir\":[],\"size\":[]}".utf8)
        return Snapshot(json: String(decoding: data, as: UTF8.self), nodes: nodes, shape: shape.finalize())
    }
}

// MARK: - Watching for changes

/// macOS tells us which folders changed, within about a second.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: ([(path: String, deep: Bool)]) -> Void

    init(path: String, exclude: [String], onChange: @escaping ([(path: String, deep: Bool)]) -> Void) {
        self.onChange = onChange
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let me = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = (Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray) as? [String] ?? []
            let deepFlags = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
            var out: [(path: String, deep: Bool)] = []
            for i in 0..<min(count, list.count) { out.append((list[i], flags[i] & deepFlags != 0)) }
            me.onChange(out)
        }
        stream = FSEventStreamCreate(nil, callback, &ctx, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot))
        guard let stream else { return }
        if !exclude.isEmpty { FSEventStreamSetExclusionPaths(stream, exclude as CFArray) }
        FSEventStreamSetDispatchQueue(stream, FileTree.queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
        stream = nil
    }
    deinit { stop() }
}

// MARK: - Changing files (everything here can be undone)

/// Something you can undo with ⌘Z.
enum UndoStep {
    case moved([(from: URL, to: URL)])     // undo: move back
    case trashed([(from: URL, to: URL)])   // undo: put back from the Trash
    case created([URL])                    // undo: move to the Trash
}

final class FileOps {
    struct Result {
        var message: String?
        var touched: [URL] = []   // folders to re-read
        var made: URL?
    }

    private(set) var undoStack: [UndoStep] = []
    private let fm = FileManager.default
    /// Moves an item to the Trash and says where it went (tests swap in a scratch folder).
    var moveToTrash: (URL) throws -> URL? = { url in
        var out: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &out)
        return out as URL?
    }

    private func plural(_ n: Int) -> String { n == 1 ? "1 item" : "\(n) items" }
    private func parents(_ urls: [URL]) -> [URL] { urls.map { $0.deletingLastPathComponent() } }

    /// The next free name in a folder: "name", then "name copy", "name copy 2"… (or "name 2" for new folders)
    func freeURL(in folder: URL, name: String, copy: Bool) -> URL {
        var candidate = folder.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let ns = name as NSString, ext = ns.pathExtension, stem = ext.isEmpty ? name : ns.deletingPathExtension
        var n = 1
        repeat {
            let suffix = copy ? (n == 1 ? " copy" : " copy \(n)") : " \(n + 1)"
            candidate = folder.appendingPathComponent(stem + suffix + (ext.isEmpty ? "" : "." + ext))
            n += 1
        } while fm.fileExists(atPath: candidate.path)
        return candidate
    }

    func trash(_ urls: [URL]) -> Result {
        var done: [(from: URL, to: URL)] = [], failed: String?
        for u in urls {
            do { if let out = try moveToTrash(u) { done.append((u, out)) } }
            catch { failed = error.localizedDescription }
        }
        if !done.isEmpty { undoStack.append(.trashed(done)) }
        return Result(message: failed ?? "Moved \(plural(done.count)) to the Trash · ⌘Z to undo", touched: parents(urls))
    }

    func duplicate(_ urls: [URL]) -> Result {
        var made: [URL] = [], failed: String?
        for u in urls {
            let to = freeURL(in: u.deletingLastPathComponent(), name: u.lastPathComponent, copy: true)
            do { try fm.copyItem(at: u, to: to); made.append(to) } catch { failed = error.localizedDescription }
        }
        if !made.isEmpty { undoStack.append(.created(made)) }
        return Result(message: failed ?? "Duplicated \(plural(made.count)) · ⌘Z to undo", touched: parents(urls))
    }

    func move(_ urls: [URL], into folder: URL, copy: Bool) -> Result {
        let dest = folder.standardizedFileURL
        var moved: [(from: URL, to: URL)] = [], made: [URL] = [], failed: String?
        for url in urls {
            let src = url.standardizedFileURL
            if dest.path == src.path || dest.path.hasPrefix(src.path + "/") { failed = "A folder can't go inside itself."; continue }
            if !copy && src.deletingLastPathComponent().path == dest.path { continue }   // already there
            let to = copy ? freeURL(in: dest, name: src.lastPathComponent, copy: src.deletingLastPathComponent().path == dest.path || fm.fileExists(atPath: dest.appendingPathComponent(src.lastPathComponent).path))
                          : dest.appendingPathComponent(src.lastPathComponent)
            if !copy && fm.fileExists(atPath: to.path) { failed = "There's already an item named \"\(src.lastPathComponent)\" there."; continue }
            do {
                if copy { try fm.copyItem(at: src, to: to); made.append(to) } else { try fm.moveItem(at: src, to: to); moved.append((src, to)) }
            } catch { failed = error.localizedDescription }
        }
        if !moved.isEmpty { undoStack.append(.moved(moved)) }
        if !made.isEmpty { undoStack.append(.created(made)) }
        let count = moved.count + made.count
        let message = failed ?? (count == 0 ? nil : "\(copy ? "Copied" : "Moved") \(plural(count)) to \(dest.lastPathComponent) · ⌘Z to undo")
        return Result(message: message, touched: [dest] + parents(urls))
    }

    func newFolder(in parent: URL, name: String) -> Result {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return Result(message: "Enter a valid folder name.") }
        let to = freeURL(in: parent, name: name, copy: false)
        do {
            try fm.createDirectory(at: to, withIntermediateDirectories: false)
            undoStack.append(.created([to]))
            return Result(message: "Made \(to.lastPathComponent) · ⌘Z to undo", touched: [parent], made: to)
        } catch { return Result(message: error.localizedDescription, touched: [parent]) }
    }

    func rename(_ url: URL, to name: String) -> Result {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else { return Result(message: "Enter a valid file name.") }
        let to = url.deletingLastPathComponent().appendingPathComponent(name)
        if to.path == url.path { return Result() }
        do {
            try fm.moveItem(at: url, to: to)
            undoStack.append(.moved([(url, to)]))
            return Result(message: "Renamed to \(name) · ⌘Z to undo", touched: parents([url]))
        } catch { return Result(message: error.localizedDescription, touched: parents([url])) }
    }

    func undo() -> Result {
        guard let step = undoStack.popLast() else { return Result(message: "Nothing to undo") }
        var touched: [URL] = [], failed: String?
        switch step {
        case .moved(let pairs), .trashed(let pairs):
            for p in pairs.reversed() {
                do { try fm.moveItem(at: p.to, to: p.from); touched += parents([p.from, p.to]) }
                catch { failed = error.localizedDescription }
            }
        case .created(let urls):
            for u in urls {
                do { _ = try moveToTrash(u); touched += parents([u]) }
                catch { failed = error.localizedDescription }
            }
        }
        return Result(message: failed ?? "Undone", touched: touched)
    }
}

// MARK: - Window that lives on the desktop

final class DesktopWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class UniverseWebView: WKWebView {
    weak var host: AppDelegate?

    // React to the very first click, even when another app is in front.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Quick Look (Space)
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = host; panel.delegate = host }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil; panel.delegate = nil }

    // Files dragged in from Finder or other apps land on whatever's under the pointer.
    // Drags that start inside the page (rows from the side panel) are left to the page.
    private func files(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    private func fromOutside(_ info: NSDraggingInfo) -> Bool { info.draggingSource == nil && !files(info).isEmpty }
    private func point(_ info: NSDraggingInfo) -> CGPoint {
        let p = convert(info.draggingLocation, from: nil)
        return CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
    }
    private func operation(_ info: NSDraggingInfo) -> NSDragOperation {
        host?.dropHover(point(info))
        return NSEvent.modifierFlags.contains(.option) ? .copy : .move
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fromOutside(sender) ? operation(sender) : super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fromOutside(sender) ? operation(sender) : super.draggingUpdated(sender)
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        if let s = sender, fromOutside(s) { host?.dropHover(nil); return }
        super.draggingExited(sender)
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        fromOutside(sender) ? true : super.prepareForDragOperation(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard fromOutside(sender) else { return super.performDragOperation(sender) }
        host?.dropFiles(files(sender), at: point(sender), copy: NSEvent.modifierFlags.contains(.option))
        return true
    }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let s = sender, fromOutside(s) { return }
        super.concludeDragOperation(sender)
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate,
                         QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var window: DesktopWindow!
    private var webView: UniverseWebView!
    private var statusItem: NSStatusItem!
    private var menuItems: [String: NSMenuItem] = [:]

    private var tree: FileTree?
    private var watcher: FolderWatcher?
    private var latest: Snapshot?
    private var pushedJSON: String?
    private var pushedShape: Int?
    private var revisionNodes: [Int: [Node]] = [:]
    private var resetOnNextPush = false
    private var pageReady = false
    private var pushTimer: Timer?
    private var lastPush = Date.distantPast
    private var minGap: TimeInterval = 4   // grows if rebuilding the scene is slow, so live updates never hog the Mac
    private let ops = FileOps()
    private var previewItems: [URL] = []

    private let defaults = UserDefaults.standard

    private var rootURL: URL {
        get {
            if let saved = defaults.string(forKey: "rootPath") { return URL(fileURLWithPath: saved) }
            return FileManager.default.homeDirectoryForCurrentUser   // your whole home folder
        }
        set { defaults.set(newValue.path, forKey: "rootPath") }
    }

    private func flag(_ key: String, _ fallback: Bool = false) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }

    private var options: ScanOptions {
        ScanOptions(showHidden: flag("showHidden"), showLibrary: flag("showLibrary"),
                    openBuildFolders: flag("openBuildFolders"), appsUniverse: flag("appsUniverse", true))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // no Dock icon, lives in the menu bar
        buildWindow()
        buildMenu()
        startTree(reset: false)

        // Live updates come from the watcher; this just folds in size changes and keeps the app list fresh.
        Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.periodicRefresh() }
        }
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updatePower() }
        }
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updatePrivacy() }
        }

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(powerChanged),
                                               name: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil)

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
        webView.host = self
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

    private func bringForward() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(webView)
    }

    // MARK: Battery

    private var sentLowPower: Bool?
    private var sentBattery: Bool?

    @objc private nonisolated func powerChanged() { Task { @MainActor in self.updatePower() } }

    private func onBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPSBatteryPowerValue
    }

    /// Low Power: always if you turned it on, and automatically while unplugged or in macOS Low Power Mode.
    private func updatePower() {
        let battery = onBattery()
        let low = flag("lowPower") || (flag("autoBattery", true) && (battery || ProcessInfo.processInfo.isLowPowerModeEnabled))
        if low != sentLowPower { sentLowPower = low; runJS("window.setLowPower && window.setLowPower(\(low))") }
        if battery != sentBattery { sentBattery = battery; runJS("window.setPower && window.setPower({battery: \(battery)})") }
    }

    // MARK: Privacy

    /// Apps and tools that mean someone else can see your screen right now. macOS has no public way to ask,
    /// so this is a best guess: Zoom sharing, OBS, Loom, the screenshot and recording tool, and someone screen-sharing into this Mac.
    private static let sharingProcesses: Set<String> = ["CptHost", "screencaptureui", "obs", "OBS", "Loom", "screensharingd"]
    private var sentPrivacy: Bool?

    private func screenIsShared() -> Bool {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return false }
        var pids = [pid_t](repeating: 0, count: Int(n) + 32)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        var name = [CChar](repeating: 0, count: 256)
        for pid in pids.prefix(Int(max(0, got))) where pid > 0 {
            if proc_name(pid, &name, UInt32(name.count)) > 0, Self.sharingProcesses.contains(String(cString: name)) { return true }
        }
        return false
    }

    private func updatePrivacy() {
        let on = flag("privacy") || (flag("autoPrivacy", true) && screenIsShared())
        if on != sentPrivacy { sentPrivacy = on; runJS("window.setPrivacy && window.setPrivacy(\(on))") }
    }

    // MARK: Menu bar

    private func item(_ title: String, _ action: Selector, key: String = "", flag name: String? = nil, fallback: Bool = false) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        if let name { i.representedObject = name; i.state = flag(name, fallback) ? .on : .off; menuItems[name] = i }
        return i
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "✦"
        statusItem.button?.toolTip = "File Universe"

        let menu = NSMenu()
        menu.addItem(item("Search…", #selector(openSearch), key: "f"))
        menu.addItem(item("New Wormhole…", #selector(newWormhole)))
        menu.addItem(item("Refresh Universe", #selector(refreshNow), key: "r"))
        menu.addItem(item("Choose Folder…", #selector(chooseFolder), key: "o"))
        menu.addItem(.separator())

        let show = NSMenu()
        show.addItem(item("Hidden Files", #selector(toggleScanOption(_:)), flag: "showHidden"))
        show.addItem(item("Library Folder", #selector(toggleScanOption(_:)), flag: "showLibrary"))
        show.addItem(item("Inside Build Folders", #selector(toggleScanOption(_:)), flag: "openBuildFolders"))
        show.addItem(item("Applications Universe", #selector(toggleScanOption(_:)), flag: "appsUniverse", fallback: true))
        let showItem = NSMenuItem(title: "Show", action: nil, keyEquivalent: "")
        showItem.submenu = show
        menu.addItem(showItem)
        menu.addItem(item("Privacy Mode", #selector(togglePrivacy(_:)), flag: "privacy"))
        menu.addItem(item("Hide Names While Sharing Screen", #selector(togglePrivacy(_:)), flag: "autoPrivacy", fallback: true))
        menu.addItem(.separator())
        menu.addItem(item("Low Power Mode", #selector(togglePower(_:)), flag: "lowPower"))
        menu.addItem(item("Save Battery When Unplugged", #selector(togglePower(_:)), flag: "autoBattery", fallback: true))
        menu.addItem(.separator())
        menu.addItem(item("Show Clock and Greeting", #selector(toggleClock(_:)), flag: "showClock", fallback: true))
        menu.addItem(item("Clock Appearance…", #selector(clockAppearance)))
        menu.addItem(item("Back to Beginning", #selector(backToBeginning)))
        menu.addItem(.separator())
        menu.addItem(item("Quit File Universe", #selector(quit), key: "q"))
        statusItem.menu = menu
    }

    private func toggle(_ sender: NSMenuItem, fallback: Bool = false) {
        guard let name = sender.representedObject as? String else { return }
        defaults.set(!flag(name, fallback), forKey: name)
        sender.state = flag(name, fallback) ? .on : .off
    }

    @objc private func toggleScanOption(_ sender: NSMenuItem) {
        toggle(sender, fallback: (sender.representedObject as? String) == "appsUniverse")
        startTree(reset: false)
    }
    @objc private func togglePrivacy(_ sender: NSMenuItem) {
        toggle(sender, fallback: (sender.representedObject as? String) == "autoPrivacy")
        updatePrivacy()
    }
    @objc private func togglePower(_ sender: NSMenuItem) {
        toggle(sender, fallback: (sender.representedObject as? String) == "autoBattery")
        updatePower()
    }
    @objc private func toggleClock(_ sender: NSMenuItem) {
        toggle(sender, fallback: true)
        sendDesktop()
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
            startTree(reset: true)
        }
    }

    @objc private func newWormhole() { bringForward(); runJS("window.newWormhole && window.newWormhole()") }
    @objc private func openSearch() { bringForward(); runJS("window.focusSearch && window.focusSearch()") }
    @objc private func clockAppearance() { bringForward(); runJS("window.clockAppearance?.()") }
    @objc private func backToBeginning() { runJS("window.backToBeginning?.()") }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Data

    private var revision = 0
    private var applications: [String: URL] = [:]

    private func sendDesktop() {
        let fm = FileManager.default
        let apps = FileTree.appFolders.flatMap { (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: $0), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] }.filter { $0.pathExtension.lowercased() == "app" }
        applications.removeAll()
        let catalog = apps.map { url -> [String: String] in
            let key = "app:" + url.path
            applications[key] = url
            return ["name": url.deletingPathExtension().lastPathComponent, "key": key]
        }
        let config: [String: Any] = ["name": NSFullUserName().components(separatedBy: " ").first ?? NSUserName(), "apps": catalog,
                                     "clock": flag("showClock", true), "wormStyles": defaults.dictionary(forKey: "wormStyles") ?? [:]]
        if let data = try? JSONSerialization.data(withJSONObject: config), let json = String(data: data, encoding: .utf8) {
            runJS("window.setDesktop(" + json + ")")
        }
    }

    private func report(_ message: String) {
        guard let data = try? JSONEncoder().encode(message), let json = String(data: data, encoding: .utf8) else { return }
        runJS("window.actionMessage(" + json + ")")
    }

    /// A fresh scan of the chosen folder, and a watcher that keeps it up to date from then on.
    private func startTree(reset: Bool) {
        watcher?.stop()
        watcher = nil
        if reset { resetOnNextPush = true }
        let t = FileTree(root: rootURL, options: options)
        tree = t
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let exclude = t.options.showLibrary ? [] : [home + "/Library"]
        FileTree.queue.async {
            t.loadAll()
            let snap = t.snapshot()
            DispatchQueue.main.async { self.gotSnapshot(snap, from: t, urgent: true) }
        }
        watcher = FolderWatcher(path: t.root.url.path, exclude: exclude) { [weak self] changes in
            // already on the tree's queue
            guard t.refresh(changes) else { return }
            let snap = t.snapshot()
            DispatchQueue.main.async { self?.gotSnapshot(snap, from: t, urgent: false) }
        }
    }

    /// Re-read some folders right now (after you changed something here) and show the result straight away.
    private func refresh(folders: [URL]) {
        guard let t = tree else { return }
        let paths = Array(Set(folders.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }))
        FileTree.queue.async {
            guard t.refresh(paths.map { ($0, false) }) else { return }
            let snap = t.snapshot()
            DispatchQueue.main.async { self.gotSnapshot(snap, from: t, urgent: true) }
        }
    }

    private func periodicRefresh() {
        guard let t = tree else { return }
        FileTree.queue.async {
            t.loadApps()
            let snap = t.snapshot()
            DispatchQueue.main.async { self.gotSnapshot(snap, from: t, urgent: true) }
        }
    }

    private var manualRefresh = false
    @objc private func refreshNow() {
        manualRefresh = true
        runJS("window.scanStatus && window.scanStatus('scanning')")
        startTree(reset: false)
    }

    private func gotSnapshot(_ snap: Snapshot, from t: FileTree, urgent: Bool) {
        guard t === tree else { return }   // an older folder or older settings
        latest = snap
        if urgent || resetOnNextPush { pushTimer?.invalidate(); pushTimer = nil; push(); return }
        // Something was added, removed or renamed: show it within a couple of seconds, without rebuilding
        // more than every few seconds while files are pouring in. Size changes alone wait for the next refresh.
        guard snap.shape != pushedShape, pushTimer == nil else { return }
        let wait = max(1.5, minGap - Date().timeIntervalSince(lastPush))
        pushTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.pushTimer = nil; self?.push() }
        }
    }

    private func push() {
        guard pageReady, let snap = latest else { return }
        let manual = manualRefresh
        manualRefresh = false
        if snap.json == pushedJSON && !resetOnNextPush {   // nothing changed
            if manual { runJS("window.scanStatus && window.scanStatus('same')") }
            return
        }
        revision += 1
        revisionNodes[revision] = snap.nodes
        revisionNodes = revisionNodes.filter { $0.key > revision - 6 }   // the page may still be acting on a slightly older one
        pushedJSON = snap.json
        pushedShape = snap.shape
        lastPush = Date()
        let reset = resetOnNextPush
        resetOnNextPush = false
        runJS("window.loadUniverse(\(snap.json), \(reset), \(revision))")
        if manual { runJS("window.scanStatus && window.scanStatus('updated')") }
    }

    private func runJS(_ script: String, done: ((Any?) -> Void)? = nil) {
        webView?.evaluateJavaScript(script) { result, error in
            if let error { NSLog("File Universe JS error: %@", error.localizedDescription) }
            done?(result)
        }
    }

    // MARK: Changing files

    private func nodes(_ body: [String: Any]) -> [Node]? {
        let rev = (body["revision"] as? NSNumber)?.intValue ?? revision
        guard let list = revisionNodes[rev] else { return nil }
        var ids = (body["ids"] as? [NSNumber])?.map { $0.intValue } ?? []
        if let id = (body["id"] as? NSNumber)?.intValue { ids.append(id) }
        let out = ids.compactMap { $0 >= 0 && $0 < list.count ? list[$0] : nil }
        return out.count == ids.count && !out.isEmpty ? out : nil
    }

    private func folder(_ body: [String: Any]) -> Node? {
        let rev = (body["revision"] as? NSNumber)?.intValue ?? revision
        guard let list = revisionNodes[rev], let id = (body["to"] as? NSNumber)?.intValue, id >= 0, id < list.count else { return nil }
        let n = list[id]
        return n.isDir && !n.system ? n : nil
    }

    private func changeable(_ list: [Node]) -> Bool {
        if list.contains(where: { $0.system }) { report("Apps can be opened from here, not changed."); return false }
        if list.contains(where: { $0 === tree?.root || $0.depth == 0 }) { report("That's the folder the whole universe is made of."); return false }
        return true
    }

    /// Show what happened and re-read the folders it touched straight away.
    private func finish(_ r: FileOps.Result) {
        if let m = r.message { report(m) }
        refresh(folders: r.touched)
    }

    private func trash(_ list: [Node]) { if changeable(list) { finish(ops.trash(list.map { $0.url })) } }
    private func duplicate(_ list: [Node]) { if changeable(list) { finish(ops.duplicate(list.map { $0.url })) } }
    private func move(_ urls: [URL], into folder: URL, copy: Bool) { finish(ops.move(urls, into: folder, copy: copy)) }
    private func undo() { finish(ops.undo()) }
    private func rename(_ n: Node, to name: String) { if changeable([n]) { finish(ops.rename(n.url, to: name)) } }

    private func newFolder(in parent: Node, name: String) {
        guard !parent.system, parent.isDir else { return }
        let r = ops.newFolder(in: parent.url, name: name)
        if let made = r.made { runJS("window.expectItem && window.expectItem(\(jsString(made.lastPathComponent)))") }
        finish(r)
    }

    private func jsString(_ s: String) -> String {
        guard let d = try? JSONEncoder().encode(s), let j = String(data: d, encoding: .utf8) else { return "\"\"" }
        return j
    }

    private func copyToPasteboard(_ list: [Node]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(list.map { $0.url as NSURL })
        report(list.count == 1 ? "Copied 1 item · paste it here or in Finder" : "Copied \(list.count) items · paste them here or in Finder")
    }

    private func paste(into parent: Node) {
        guard !parent.system, parent.isDir else { return }
        let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if urls.isEmpty { report("Nothing to paste. Copy some files first."); return }
        move(urls, into: parent.url, copy: true)
    }

    private func chooseAndMove(_ list: [Node]) {
        guard changeable(list) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Move Here"
        panel.message = list.count == 1 ? "Move " + list[0].name : "Move \(list.count) items"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        move(list.map { $0.url }, into: folder, copy: false)
    }

    private func quickLook(_ list: [Node]) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible && previewItems == list.map({ $0.url }) { panel.orderOut(nil); return }
        previewItems = list.map { $0.url }
        bringForward()
        if panel.isVisible { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewItems.count }
    }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewItems[index] as NSURL }
    }

    // MARK: Drops from other apps

    func dropHover(_ p: CGPoint?) {
        if let p { runJS("window.dropHover && window.dropHover(\(Int(p.x)), \(Int(p.y)))") }
        else { runJS("window.dropHover && window.dropHover(-1, -1)") }
    }

    func dropFiles(_ urls: [URL], at p: CGPoint, copy: Bool) {
        runJS("window.dropTargetAt ? window.dropTargetAt(\(Int(p.x)), \(Int(p.y))) : null") { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                guard let r = result as? [String: Any],
                      let target = self.folder(["to": r["id"] ?? -1, "revision": r["revision"] ?? -1]) else {
                    self.report("Drop files on a folder: a universe, galaxy, star or ringed giant.")
                    return
                }
                // Like Finder: move within the same disk, copy from another one, ⌥ always copies.
                let volume = { (u: URL) in (try? u.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier) as? NSObject }
                let sameDisk = urls.allSatisfy { volume($0) == volume(target.url) }
                self.move(urls, into: target.url, copy: copy || !sameDisk)
            }
        }
    }

    // MARK: Messages from the page

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }

        switch action {
        case "ready":
            pageReady = true
            pushedJSON = nil   // a freshly loaded page always needs the data
            sentLowPower = nil; sentBattery = nil; sentPrivacy = nil
            if let list = defaults.stringArray(forKey: "wormholes"), let data = try? JSONSerialization.data(withJSONObject: list),
               let json = String(data: data, encoding: .utf8) {
                runJS("window.setWormholes && window.setWormholes(\(json))")
            }
            sendDesktop()
            activeChanged()
            updatePower()
            updatePrivacy()
            push()
            return
        case "wormholes":   // your shortcuts, kept by the app so they survive restarts
            if let styles = body["styles"] as? [String: [String: String]] { defaults.set(styles, forKey: "wormStyles") }
            if let list = body["list"] as? [String] { defaults.set(Array(list.prefix(9)), forKey: "wormholes") }
            return
        case "launchApp":
            if let key = body["key"] as? String, let app = applications[key] { _ = NSWorkspace.shared.open(app) }
            return
        case "undo":
            undo()
            return
        case "built":
            if let ms = (body["ms"] as? NSNumber)?.doubleValue { minGap = min(60, max(4, ms / 1000 * 20)) }
            return
        case "keyboard":
            if (body["on"] as? Bool) == true { bringForward() }
            return
        default:
            break
        }

        // The page only ever sends ids; we look up the real paths ourselves.
        if action == "newFolder" || action == "paste" || action == "drop" {
            guard let target = folder(body) else { report("The folder changed. Try again."); return }
            switch action {
            case "newFolder": newFolder(in: target, name: (body["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "untitled folder")
            case "paste": paste(into: target)
            default:
                guard let list = nodes(body), changeable(list) else { return }
                move(list.map { $0.url }, into: target.url, copy: (body["copy"] as? Bool) == true)
            }
            return
        }

        guard let list = nodes(body) else { report("The folder changed. Select the item again."); return }
        switch action {
        case "open":
            for n in list { _ = NSWorkspace.shared.open(n.url) }   // files open in their usual app, folders in Finder
        case "reveal":
            NSWorkspace.shared.activateFileViewerSelecting(list.map { $0.url })
        case "copy":
            NSPasteboard.general.clearContents()
            _ = NSPasteboard.general.setString(list.map { $0.url.path }.joined(separator: "\n"), forType: .string)
        case "copyFiles": copyToPasteboard(list)
        case "trash": trash(list)
        case "duplicate": duplicate(list)
        case "quicklook": quickLook(list)
        case "move": chooseAndMove(list)
        case "rename":
            if let name = body["name"] as? String { rename(list[0], to: name) }
        case "expand":
            guard let t = tree else { return }
            FileTree.queue.async {
                var grew = false
                for n in list { grew = t.expand(n) || grew }
                guard grew else { return }
                let snap = t.snapshot()
                DispatchQueue.main.async { self.gotSnapshot(snap, from: t, urgent: true) }
            }
        default:
            break
        }
    }
}

// MARK: - Start

#if !TESTING
@main
struct FileUniverseMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
#endif
