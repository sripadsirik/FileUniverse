// File Universe — a live wallpaper that turns your files into a multiverse.
// The folder you pick is you, at the top. Its folders are universes, theirs are galaxies, then star systems,
// then ringed giants, and every file is a planet.
// Click to fly somewhere, double-click to open it, right-click for everything else.
// Menu bar ✦ to search, refresh, pick a different folder, change what's shown, or quit.

import Cocoa
import WebKit
import Quartz
import QuickLookThumbnailing
import CoreServices
import IOKit.ps
import Darwin

// MARK: - What gets scanned

struct ScanOptions: Equatable {
    var showHidden = false
    var showLibrary = false
    var openBuildFolders = false
    var appsUniverse = true
    var places = true        // iCloud Drive and other drives, each its own universe
}

/// Somewhere outside the chosen folder that gets its own universe: iCloud Drive, or another disk.
struct Place {
    let url: URL
    let name: String
    let kind: String          // icloud, drive, removable, network
    let ejectable: Bool
    var local: Bool { kind != "network" }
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
    var place: Place?       // the top of a drive or iCloud Drive: what's inside can change, not the place itself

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
    let place: [Int]     // drives and iCloud Drive
    let placeKind: [String]
    let ejectable: [Int]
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
        loadPlaces()
    }

    // MARK: Drives and iCloud Drive

    nonisolated(unsafe) static var placesOverride: [Place]?   // tests use a scratch folder as a pretend drive
    nonisolated(unsafe) static var placeLook = 4_000           // loaded up front for each local drive

    /// iCloud Drive (when the whole home folder is shown) and every other disk that's mounted and not hidden.
    static func discoverPlaces(root: URL, isHome: Bool) -> [Place] {
        if let o = placesOverride { return o }
        var out: [Place] = []
        let fm = FileManager.default
        let cloud = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        if isHome, fm.fileExists(atPath: cloud.path) { out.append(Place(url: cloud, name: "iCloud Drive", kind: "icloud", ejectable: false)) }
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey, .volumeIsBrowsableKey]
        for v in fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [] {
            guard let r = try? v.resourceValues(forKeys: Set(keys)), r.volumeIsRootFileSystem != true, r.volumeIsBrowsable != false else { continue }
            let path = v.standardizedFileURL.path
            if path == "/" || root.path.hasPrefix(path + "/") || path.hasPrefix(root.path + "/") { continue }   // already part of the universe
            let kind = r.volumeIsLocal == false ? "network" : (r.volumeIsRemovable == true || r.volumeIsEjectable == true) ? "removable" : "drive"
            out.append(Place(url: v, name: r.volumeName ?? v.lastPathComponent, kind: kind, ejectable: r.volumeIsEjectable == true || r.volumeIsRemovable == true || kind == "network"))
        }
        return out
    }

    private(set) var places: [Node] = []

    func loadPlaces() {
        for p in places { forget(p) }
        guard options.places else { places = []; return }
        places = Self.discoverPlaces(root: root.url, isHome: isHome).map { p in
            let n = Node(url: p.url, name: p.name, depth: 1, isDir: true, size: 0, modified: 0)
            n.place = p
            folders[p.url.standardizedFileURL.path] = n
            return n
        }
        // Network drives can be slow, so they wait until you go there.
        for n in places where n.place?.local == true { fill([n], budget: Self.placeLook) }
    }

    /// Folders to watch besides the chosen one.
    var placePaths: [String] { places.filter { $0.place?.local == true }.map { $0.url.path } }

    /// Load every folder between the top and `url`, so something deep down that wasn't loaded yet can be shown.
    func reveal(_ url: URL) -> Bool {
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        var grew = false
        for top in [root] + places {
            let base = top.url.standardizedFileURL.path
            guard target == base || target.hasPrefix(base + "/") else { continue }
            var node = top
            for part in target.dropFirst(base.count).split(separator: "/").map(String.init) {
                if node.children == nil { if !node.system { fill([node], budget: 500); grew = true } else { break } }
                guard let next = node.children?.first(where: { $0.name == part }), next.isDir || next.url.path == target else { break }
                node = next
                if !node.isDir { break }
            }
            if node.isDir && node.children == nil { fill([node], budget: 500); grew = true }
            break
        }
        return grew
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
        var placeIds: [Int] = [], placeKind: [String] = [], ejectable: [Int] = []
        var queue: [(Node, Int)] = [(root, -1)], head = 0
        var shape = Hasher()
        while head < queue.count {
            let (n, p) = queue[head]; head += 1
            let id = nodes.count
            nodes.append(n); parent.append(p); dir.append(n.isDir ? 1 : 0); size.append(n.size); name.append(n.name); modified.append(n.modified)
            shape.combine(p); shape.combine(n.isDir); shape.combine(n.name)
            if n.system && (p < 0 || !nodes[p].system) { system.append(id) }
            if let pl = n.place { placeIds.append(id); placeKind.append(pl.kind); if pl.ejectable { ejectable.append(id) } }
            guard n.isDir else { continue }
            guard let kids = n.children else { partial.append(id); shape.combine(-1); continue }
            for k in kids { queue.append((k, id)) }
            if n === root {
                if let a = apps { queue.append((a, id)) }
                for pl in places { queue.append((pl, id)) }
            }
        }
        let payload = UniversePayload(rootKey: root.url.path, rootName: root.name, truncated: !partial.isEmpty, parent: parent, dir: dir,
                                      size: size, modified: modified, name: name, partial: partial, system: system,
                                      place: placeIds, placeKind: placeKind, ejectable: ejectable)
        let data = (try? JSONEncoder().encode(payload)) ?? Data("{\"name\":[],\"parent\":[],\"dir\":[],\"size\":[]}".utf8)
        return Snapshot(json: String(decoding: data, as: UTF8.self), nodes: nodes, shape: shape.finalize())
    }
}

// MARK: - Watching for changes

/// macOS tells us which folders changed, within about a second.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: ([(path: String, deep: Bool)]) -> Void

    convenience init(path: String, exclude: [String], onChange: @escaping ([(path: String, deep: Bool)]) -> Void) {
        self.init(paths: [path], exclude: exclude, onChange: onChange)
    }

    init(paths: [String], exclude: [String], onChange: @escaping ([(path: String, deep: Bool)]) -> Void) {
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
        stream = FSEventStreamCreate(nil, callback, &ctx, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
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
    case tagged([(url: URL, tags: [String])])   // undo: put the old tags back
}

/// Used on the main thread, except compress and extract, which run in the background and leave the undo list alone.
final class FileOps: @unchecked Sendable {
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
        case .tagged(let olds):
            for o in olds {
                do { try Self.writeTags(o.tags, to: o.url) } catch { failed = error.localizedDescription }
            }
        }
        return Result(message: failed ?? "Undone", touched: touched)
    }

    func record(_ step: UndoStep?) { if let step { undoStack.append(step) } }

    // MARK: Tags

    static func tags(of url: URL) -> [String] {
        ((try? url.resourceValues(forKeys: [.tagNamesKey]))?.tagNames) ?? []
    }
    static func writeTags(_ tags: [String], to url: URL) throws {
        try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
    }

    /// Add or remove one tag on every item, like Finder's colour dots.
    func setTag(_ tag: String, on: Bool, for urls: [URL]) -> Result {
        let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 64 else { return Result(message: "Enter a tag name.") }
        var old: [(url: URL, tags: [String])] = [], failed: String?
        for u in urls {
            let now = Self.tags(of: u)
            let next = on ? (now.contains(clean) ? now : now + [clean]) : now.filter { $0 != clean }
            if next == now { continue }
            do { try Self.writeTags(next, to: u); old.append((u, now)) } catch { failed = error.localizedDescription }
        }
        if !old.isEmpty { undoStack.append(.tagged(old)) }
        let what = urls.count == 1 ? urls[0].lastPathComponent : plural(urls.count)
        return Result(message: failed ?? (old.isEmpty ? nil : "\(on ? "Tagged" : "Untagged") \(what) \(on ? "with" : "from") \(clean) · ⌘Z to undo"), touched: parents(urls))
    }

    // MARK: Compress and uncompress (these can take a while, so they don't touch the undo list: call record afterwards)

    /// Runs a command-line tool and says what went wrong, if anything.
    static func run(_ tool: String, _ args: [String], in dir: URL? = nil) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if let dir { p.currentDirectoryURL = dir }
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { return error.localizedDescription }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus != 0 else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "\(URL(fileURLWithPath: tool).lastPathComponent) failed." : text
    }

    /// Like Finder: one item becomes "name.zip", several become "Archive.zip", next to them.
    func compress(_ urls: [URL]) -> (Result, UndoStep?) {
        guard let first = urls.first else { return (Result(), nil) }
        let folder = first.deletingLastPathComponent()
        guard urls.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path }) else {
            return (Result(message: "Pick items from one folder to compress them together."), nil)
        }
        let to = freeURL(in: folder, name: (urls.count == 1 ? first.lastPathComponent : "Archive") + ".zip", copy: false)
        let failed: String?
        if urls.count == 1 {
            failed = Self.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", first.path, to.path])
        } else {
            failed = Self.run("/usr/bin/zip", ["-r", "-y", "-q", to.path] + urls.map { "./" + $0.lastPathComponent }, in: folder)   // "./" so a name can't pass for an option
        }
        if let failed { try? fm.removeItem(at: to); return (Result(message: failed, touched: [folder]), nil) }
        return (Result(message: "Made \(to.lastPathComponent) · ⌘Z to undo", touched: [folder], made: to), .created([to]))
    }

    static let archiveExts: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz", "7z", "cpgz"]
    static func isArchive(_ url: URL) -> Bool { archiveExts.contains(url.pathExtension.lowercased()) }

    /// Like Archive Utility: if there's one thing inside it lands next to the archive, otherwise a folder named after it.
    func extract(_ url: URL) -> (Result, UndoStep?) {
        let folder = url.deletingLastPathComponent()
        let work = folder.appendingPathComponent(".file-universe-unpacking-\(UUID().uuidString)")
        do { try fm.createDirectory(at: work, withIntermediateDirectories: false) } catch { return (Result(message: error.localizedDescription), nil) }
        defer { try? fm.removeItem(at: work) }
        let failed = url.pathExtension.lowercased() == "zip"
            ? Self.run("/usr/bin/ditto", ["-x", "-k", url.path, work.path])
            : Self.run("/usr/bin/tar", ["-xf", url.path, "-C", work.path])
        if let failed { return (Result(message: failed, touched: [folder]), nil) }
        let inside = ((try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent != "__MACOSX" }
        guard !inside.isEmpty else { return (Result(message: "\(url.lastPathComponent) is empty."), nil) }
        let to: URL
        do {
            // a lone hidden item (.zshrc, .ssh…) goes into a folder, so an archive can't quietly drop a dotfile beside itself
            if inside.count == 1, !inside[0].lastPathComponent.hasPrefix(".") {
                to = freeURL(in: folder, name: inside[0].lastPathComponent, copy: false)
                try fm.moveItem(at: inside[0], to: to)
            } else {
                var stem = url.lastPathComponent
                for ext in ["tar.gz", "tar.bz2", "tar.xz"] where stem.lowercased().hasSuffix("." + ext) { stem = String(stem.dropLast(ext.count + 1)) }
                if stem == url.lastPathComponent { stem = (stem as NSString).deletingPathExtension }
                while stem.hasPrefix(".") { stem.removeFirst() }
                if stem.isEmpty { stem = "Unpacked" }
                to = freeURL(in: folder, name: stem, copy: false)
                try fm.createDirectory(at: to, withIntermediateDirectories: false)
                for item in inside { try fm.moveItem(at: item, to: to.appendingPathComponent(item.lastPathComponent)) }
            }
        } catch { return (Result(message: error.localizedDescription, touched: [folder]), nil) }
        return (Result(message: "Unpacked \(to.lastPathComponent) · ⌘Z to undo", touched: [folder], made: to), .created([to]))
    }
}

// MARK: - Spotlight: search by name, by what's inside, by kind, date, size and tag

struct SearchQuery {
    var text = ""
    var exts: [String] = []     // kind:pdf and friends, as the file extensions the universe uses for that kind
    var folders = false         // kind:folder
    var after: Double?          // modified since (seconds since 1970)
    var before: Double?
    var minSize: Int64?
    var maxSize: Int64?
    var tags: [String] = []
    var content = true          // look inside files too

    init() {}
    init(_ d: [String: Any]) {
        text = (d["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        exts = (d["exts"] as? [String] ?? []).filter { !$0.isEmpty && $0.count <= 12 && $0.allSatisfy { $0.isLetter || $0.isNumber } }
        folders = d["folders"] as? Bool ?? false
        after = (d["after"] as? NSNumber)?.doubleValue
        before = (d["before"] as? NSNumber)?.doubleValue
        minSize = (d["minSize"] as? NSNumber)?.int64Value
        maxSize = (d["maxSize"] as? NSNumber)?.int64Value
        tags = (d["tags"] as? [String] ?? []).filter { !$0.isEmpty }
        content = d["content"] as? Bool ?? true
    }

    /// A value safe to put between quotes in a Spotlight query.
    static func quote(_ s: String) -> String {
        var out = ""
        for c in s { if c == "\\" || c == "\"" || c == "*" || c == "?" || c == "'" { out.append("\\") }; out.append(c) }
        return out
    }
    private static func iso(_ t: Double) -> String {
        let f = ISO8601DateFormatter()
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    /// Spotlight's own query language. nil when there's nothing to look for.
    var mdQuery: String? {
        var parts: [String] = []
        if !text.isEmpty {
            let q = Self.quote(text)
            parts.append(content ? "(kMDItemFSName == \"*\(q)*\"cd || kMDItemTextContent == \"\(q)*\"cdw)" : "kMDItemFSName == \"*\(q)*\"cd")
        }
        var kinds = exts.map { "kMDItemFSName == \"*.\(Self.quote($0))\"c" }
        if folders { kinds.append("kMDItemContentType == \"public.folder\"") }
        if !kinds.isEmpty { parts.append("(" + kinds.joined(separator: " || ") + ")") }
        if let after { parts.append("kMDItemFSContentChangeDate >= $time.iso(\(Self.iso(after)))") }
        if let before { parts.append("kMDItemFSContentChangeDate < $time.iso(\(Self.iso(before)))") }
        if let minSize { parts.append("kMDItemFSSize >= \(minSize)") }
        if let maxSize { parts.append("kMDItemFSSize <= \(maxSize)") }
        for t in tags { parts.append("kMDItemUserTags == \"\(Self.quote(t))\"cd") }
        return parts.isEmpty ? nil : parts.joined(separator: " && ")
    }
}

enum Spotlight {
    /// Runs one search and waits for it (call it off the main thread). Results are standardized file URLs.
    static func search(_ query: SearchQuery, in scopes: [URL], limit: Int = 200) -> [URL] {
        guard let text = query.mdQuery, let q = MDQueryCreate(kCFAllocatorDefault, text as CFString, nil, nil) else { return [] }
        MDQuerySetSearchScope(q, scopes.map { $0.path } as CFArray, 0)
        MDQuerySetMaxCount(q, limit)
        guard MDQueryExecute(q, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        var out: [URL] = []
        for i in 0..<MDQueryGetResultCount(q) {
            guard let raw = MDQueryGetResultAtIndex(q, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            if let path = MDItemCopyAttribute(item, kMDItemPath) as? String { out.append(URL(fileURLWithPath: path).standardizedFileURL) }
        }
        return out
    }
}

// MARK: - Get Info and previews

enum Inspector {
    private static func seconds(_ d: Date?) -> Double? { d.map { $0.timeIntervalSince1970 } }

    /// Everything Finder's Get Info shows that's worth showing. Dates are seconds since 1970.
    static func info(_ url: URL) -> [String: Any] {
        var out: [String: Any] = ["name": FileManager.default.displayName(atPath: url.path), "path": (url.path as NSString).abbreviatingWithTildeInPath]
        let keys: Set<URLResourceKey> = [.localizedTypeDescriptionKey, .fileSizeKey, .totalFileAllocatedSizeKey, .creationDateKey, .contentModificationDateKey,
                                         .isDirectoryKey, .isPackageKey, .tagNamesKey, .isWritableKey, .isVolumeKey,
                                         .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
        if let v = try? url.resourceValues(forKeys: keys) {
            out["kind"] = v.localizedTypeDescription ?? ""
            out["created"] = seconds(v.creationDate)
            out["modified"] = seconds(v.contentModificationDate)
            out["tags"] = v.tagNames ?? []
            out["writable"] = v.isWritable ?? false
            let folder = (v.isDirectory ?? false) && !(v.isPackage ?? false)
            out["dir"] = folder
            if !folder { out["size"] = v.fileSize ?? 0 }
            if v.isVolume == true, let total = v.volumeTotalCapacity {
                out["capacity"] = total
                out["available"] = v.volumeAvailableCapacityForImportantUsage ?? 0
            }
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
            out["owner"] = attrs[.ownerAccountName] as? String ?? ""
            if let p = attrs[.posixPermissions] as? NSNumber { out["mode"] = String(p.intValue & 0o777, radix: 8) }
        }
        if let md = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) {
            func attr(_ k: CFString) -> Any? { MDItemCopyAttribute(md, k) }
            if let d = attr(kMDItemLastUsedDate) as? Date { out["opened"] = d.timeIntervalSince1970 }
            if let w = attr(kMDItemWhereFroms) as? [String], let first = w.first { out["from"] = first }
            if let x = attr(kMDItemPixelWidth) as? NSNumber, let y = attr(kMDItemPixelHeight) as? NSNumber { out["pixels"] = "\(x.intValue) × \(y.intValue)" }
            if let s = attr(kMDItemDurationSeconds) as? NSNumber { out["duration"] = s.doubleValue }
            if let n = attr(kMDItemNumberOfPages) as? NSNumber { out["pages"] = n.intValue }
        }
        return out
    }

    /// The real size of a folder: everything inside it, added up. Gives up after a few seconds on huge ones.
    static func folderSize(_ url: URL, budget: TimeInterval = 6) -> (bytes: Int64, items: Int, complete: Bool) {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileSizeKey]
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) else { return (0, 0, true) }
        let end = Date().addingTimeInterval(budget)
        var bytes: Int64 = 0, items = 0
        for case let u as URL in e {
            let v = try? u.resourceValues(forKeys: Set(keys))
            bytes += Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0); items += 1
            if items % 2000 == 0 && Date() > end { return (bytes, items, false) }
        }
        return (bytes, items, true)
    }

    /// A small picture of what's inside (photos, PDFs, documents, video frames), as a data: URL. nil for plain icons.
    static func thumbnail(_ url: URL, size: CGFloat, done: @escaping (String?) -> Void) {
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: size, height: size), scale: 2, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            guard let cg = rep?.cgImage, let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return done(nil) }
            done("data:image/png;base64," + data.base64EncodedString())
        }
    }

    /// The apps that can open this, its usual one first.
    static func openWith(_ url: URL) -> [URL] {
        let ws = NSWorkspace.shared
        var apps = ws.urlsForApplications(toOpen: url)
        if let main = ws.urlForApplication(toOpen: url) { apps.removeAll { $0.standardizedFileURL == main.standardizedFileURL }; apps.insert(main, at: 0) }
        var seen = Set<String>()
        return apps.filter { seen.insert(FileManager.default.displayName(atPath: $0.path)).inserted }.prefix(24).map { $0 }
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
    private var placeWatcher: FolderWatcher?   // drives and iCloud Drive (iCloud lives in ~/Library, which the main watcher skips)
    private let searchQueue = DispatchQueue(label: "file-universe.search", qos: .userInitiated)
    private var searchToken = 0
    private var found: [URL] = []              // the latest Spotlight results; the page refers to them by number
    private var openWithApps: [URL] = []
    private var openWithItems: [URL] = []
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
                    openBuildFolders: flag("openBuildFolders"), appsUniverse: flag("appsUniverse", true), places: flag("places", true))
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
        // A drive plugged in or ejected: its universe appears or goes.
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            ws.addObserver(self, selector: #selector(volumesChanged), name: n, object: nil)
        }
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

    private var volumesTimer: Timer?
    @objc private func volumesChanged() {
        guard flag("places", true) else { return }
        volumesTimer?.invalidate()   // several notices often arrive together
        volumesTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.startTree(reset: false) }
        }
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
        show.addItem(item("Drives and iCloud Drive", #selector(toggleScanOption(_:)), flag: "places", fallback: true))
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
        let name = sender.representedObject as? String
        toggle(sender, fallback: name == "appsUniverse" || name == "places")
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
                                     "clock": flag("showClock", true), "wormStyles": defaults.dictionary(forKey: "wormStyles") ?? [:],
                                     // what this app can do beyond the basics, so the page offers only what works
                                     "caps": ["spotlight", "info", "thumb", "openWith", "compress", "share", "airdrop", "tags", "eject"]]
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
        placeWatcher?.stop()
        placeWatcher = nil
        if reset { resetOnNextPush = true }
        let t = FileTree(root: rootURL, options: options)
        tree = t
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let exclude = t.options.showLibrary ? [] : [home + "/Library"]
        let onChange: ([(path: String, deep: Bool)]) -> Void = { [weak self] changes in
            // already on the tree's queue
            guard t.refresh(changes) else { return }
            let snap = t.snapshot()
            DispatchQueue.main.async { self?.gotSnapshot(snap, from: t, urgent: false) }
        }
        FileTree.queue.async {
            t.loadAll()
            let snap = t.snapshot()
            let extra = t.placePaths
            DispatchQueue.main.async {
                self.gotSnapshot(snap, from: t, urgent: true)
                if t === self.tree && !extra.isEmpty { self.placeWatcher = FolderWatcher(paths: extra, exclude: [], onChange: onChange) }
            }
        }
        watcher = FolderWatcher(path: t.root.url.path, exclude: exclude, onChange: onChange)
    }

    /// The universe's own name for a path (the same "Home/Documents/a.pdf" the page uses), or nil if it's outside.
    private func rel(_ url: URL, in t: FileTree) -> String? {
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path
        for top in t.places {
            let base = top.url.standardizedFileURL.path
            if p == base { return t.root.name + "/" + top.name }
            if p.hasPrefix(base + "/") { return t.root.name + "/" + top.name + String(p.dropFirst(base.count)) }
        }
        let base = t.root.url.path
        if p == base { return t.root.name }
        return p.hasPrefix(base + "/") ? t.root.name + String(p.dropFirst(base.count)) : nil
    }

    /// What Spotlight found, minus what the universe deliberately leaves out (hidden files, your Library).
    private func shown(_ url: URL, in t: FileTree) -> Bool {
        let p = url.path, home = FileManager.default.homeDirectoryForCurrentUser.path
        if t.places.contains(where: { p.hasPrefix($0.url.path + "/") }) { return t.options.showHidden || !p.contains("/.") }
        if !t.options.showLibrary && p.hasPrefix(home + "/Library/") { return false }
        if !t.options.showHidden && p.dropFirst(t.root.url.path.count).contains("/.") { return false }
        return true
    }

    private func json(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(v), let d = try? JSONSerialization.data(withJSONObject: v), let s = String(data: d, encoding: .utf8) else { return "null" }
        return s
    }

    // MARK: Spotlight

    private func spotlight(_ body: [String: Any]) {
        guard let t = tree else { return }
        searchToken += 1
        let token = searchToken, page = (body["token"] as? NSNumber)?.intValue ?? 0
        let query = SearchQuery(body["query"] as? [String: Any] ?? [:])
        let scopes = [t.root.url] + t.places.map { $0.url }
        searchQueue.async {
            let urls = Spotlight.search(query, in: scopes)
            DispatchQueue.main.async {
                guard token == self.searchToken, t === self.tree else { return }   // you've typed more since
                let keep = urls.filter { self.shown($0, in: t) }.prefix(120)
                self.found = Array(keep)
                var rows: [[String: Any]] = []
                for (i, u) in keep.enumerated() {
                    let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey])
                    rows.append(["i": i, "rel": self.rel(u, in: t) ?? "", "name": u.lastPathComponent,
                                 "dir": (v?.isDirectory ?? false) && !(v?.isPackage ?? false), "size": v?.fileSize ?? 0,
                                 "modified": v?.contentModificationDate?.timeIntervalSince1970 ?? 0,
                                 "where": (u.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath])
                }
                self.runJS("window.spotlightResults && window.spotlightResults(\(page), \(self.json(rows)))")
            }
        }
    }

    /// Something Spotlight found: open it, show it in Finder, or load the folders on the way and fly there.
    private func foundAction(_ body: [String: Any]) {
        guard let i = (body["i"] as? NSNumber)?.intValue, i >= 0, i < found.count, let t = tree else { return }
        let url = found[i]
        switch body["how"] as? String {
        case "open": _ = NSWorkspace.shared.open(url)
        case "reveal": NSWorkspace.shared.activateFileViewerSelecting([url])
        case "quicklook":
            previewItems = [url]; bringForward()
            if let panel = QLPreviewPanel.shared() { if panel.isVisible { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) } }
        default:
            guard let r = rel(url, in: t) else { return }
            FileTree.queue.async {
                let grew = t.reveal(url)
                let snap = grew ? t.snapshot() : nil
                DispatchQueue.main.async {
                    if let snap { self.gotSnapshot(snap, from: t, urgent: true) }
                    self.runJS("window.revealRel && window.revealRel(\(self.jsString(r)), \((body["open"] as? Bool) == true))")
                }
            }
        }
    }

    // MARK: Get Info, previews, Open With, sharing

    private func sendInfo(_ n: Node, rel r: String) {
        var info = Inspector.info(n.url)
        info["rel"] = r
        info["place"] = n.place?.kind
        info["archive"] = !n.isDir && FileOps.isArchive(n.url)
        runJS("window.showInfo && window.showInfo(\(json(info)))")
        guard n.isDir else { return }
        let url = n.url
        DispatchQueue.global(qos: .utility).async {
            let s = Inspector.folderSize(url)
            DispatchQueue.main.async {
                self.runJS("window.infoSize && window.infoSize(\(self.jsString(r)), \(s.bytes), \(s.items), \(s.complete))")
            }
        }
    }

    private func thumbnail(_ n: Node, key: String) {
        Inspector.thumbnail(n.url, size: 168) { data in
            DispatchQueue.main.async { self.runJS("window.thumbResult && window.thumbResult(\(self.jsString(key)), \(data.map { self.jsString($0) } ?? "null"))") }
        }
    }

    private func listOpenWith(_ list: [Node], x: Int, y: Int) {
        openWithItems = list.map { $0.url }
        openWithApps = Inspector.openWith(list[0].url)
        let names = openWithApps.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
        runJS("window.openWithMenu && window.openWithMenu(\(json(names)), \(x), \(y))")
    }

    private func openWith(_ i: Int) {
        guard i >= 0, i < openWithApps.count, !openWithItems.isEmpty else { return }
        NSWorkspace.shared.open(openWithItems, withApplicationAt: openWithApps[i], configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { DispatchQueue.main.async { self.report(error.localizedDescription) } }
        }
    }

    private func share(_ list: [Node], x: Int, y: Int) {
        bringForward()
        let picker = NSSharingServicePicker(items: list.map { $0.url as NSURL })
        let yy = webView.isFlipped ? CGFloat(y) : webView.bounds.height - CGFloat(y)
        picker.show(relativeTo: NSRect(x: CGFloat(x), y: yy, width: 1, height: 1), of: webView, preferredEdge: .minY)
    }

    private func airDrop(_ list: [Node]) {
        guard let s = NSSharingService(named: .sendViaAirDrop), s.canPerform(withItems: list.map { $0.url }) else {
            report("AirDrop isn't available right now. Turn on Wi-Fi and Bluetooth.")
            return
        }
        bringForward()
        s.perform(withItems: list.map { $0.url })
    }

    /// Compress and uncompress run in the background (a big folder can take a while), then show up like any change.
    private func background(_ work: @escaping @Sendable () -> (FileOps.Result, UndoStep?)) {
        DispatchQueue.global(qos: .userInitiated).async {
            let (r, step) = work()
            DispatchQueue.main.async {
                self.ops.record(step)
                if let made = r.made { self.runJS("window.expectItem && window.expectItem(\(self.jsString(made.lastPathComponent)))") }
                self.finish(r)
            }
        }
    }

    private func eject(_ n: Node) {
        guard let p = n.place, p.ejectable else { report("\(n.name) can't be ejected."); return }
        report("Ejecting \(n.name)…")
        let url = p.url
        DispatchQueue.global(qos: .userInitiated).async {
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: url) }
            catch { DispatchQueue.main.async { self.report(error.localizedDescription) } }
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
        if let p = list.first(where: { $0.place != nil }) { report("\(p.name) is a whole drive. Change what's inside it instead."); return false }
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
        case "spotlight":
            spotlight(body)
            return
        case "found":
            foundAction(body)
            return
        case "openWith":
            openWith((body["app"] as? NSNumber)?.intValue ?? -1)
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
        case "info":
            if let r = body["rel"] as? String { sendInfo(list[0], rel: r) }
        case "thumb":
            if let key = body["key"] as? String, !list[0].isDir { thumbnail(list[0], key: key) }
        case "openWithList":
            listOpenWith(list, x: (body["x"] as? NSNumber)?.intValue ?? 200, y: (body["y"] as? NSNumber)?.intValue ?? 200)
        case "share":
            share(list, x: (body["x"] as? NSNumber)?.intValue ?? 200, y: (body["y"] as? NSNumber)?.intValue ?? 200)
        case "airdrop":
            airDrop(list)
        case "tag":
            guard changeable(list), let tag = body["tag"] as? String else { return }
            finish(ops.setTag(tag, on: (body["on"] as? Bool) ?? true, for: list.map { $0.url }))
        case "compress":
            guard changeable(list) else { return }
            let urls = list.map { $0.url }, ops = self.ops
            report(list.count == 1 ? "Compressing \(list[0].name)…" : "Compressing \(list.count) items…")
            background { ops.compress(urls) }
        case "extract":
            guard !list[0].system, !list[0].isDir, FileOps.isArchive(list[0].url) else { report("That isn't an archive."); return }
            let url = list[0].url, ops = self.ops
            report("Unpacking \(list[0].name)…")
            background { ops.extract(url) }
        case "eject":
            eject(list[0])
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
