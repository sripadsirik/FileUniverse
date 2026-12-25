// Tests for the Mac app's file tree, live watching and file changes. They only ever touch a scratch folder.
// Run:  tests/mac-tests.sh
import Foundation

@main
struct MacTests {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) {
        print(ok ? "  ✓ \(what)" : "  ✗ \(what)")
        if !ok { failures += 1 }
    }
    static func names(_ t: FileTree) -> [String: (dir: Bool, partial: Bool)] {
        let snap = t.snapshot()
        let d = try! JSONSerialization.jsonObject(with: Data(snap.json.utf8)) as! [String: Any]
        let name = d["name"] as! [String], parent = d["parent"] as! [Int], dir = d["dir"] as! [Int], partial = Set(d["partial"] as! [Int])
        var out: [String: (Bool, Bool)] = [:]
        for i in name.indices {
            var parts = [name[i]], p = parent[i]
            while p > 0 { parts.insert(name[p], at: 0); p = parent[p] }
            out[i == 0 ? "/" : parts.joined(separator: "/")] = (dir[i] == 1, partial.contains(i))
        }
        return out
    }
    static func write(_ url: URL, _ text: String = "hi") { try! text.write(to: url, atomically: true, encoding: .utf8) }
    static func wait(_ seconds: Double, until: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if until() { return true }; RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        return until()
    }

    static func main() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("file-universe-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        for d in ["Docs/Deep/Deeper", "Pics", "Code/node_modules/pkg"] { try! fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true) }
        write(root.appendingPathComponent("Docs/a.txt")); write(root.appendingPathComponent("Docs/Deep/b.txt"))
        write(root.appendingPathComponent("Docs/Deep/Deeper/c.txt")); write(root.appendingPathComponent(".secret"))
        write(root.appendingPathComponent("Code/node_modules/pkg/index.js"))

        print("File tree:")
        var opts = ScanOptions(); opts.appsUniverse = true
        let t = FileTree(root: root, options: opts)
        FileTree.queue.sync { t.loadAll() }
        var n = FileTree.queue.sync { names(t) }
        check(n["Docs/a.txt"] != nil && n["Docs/Deep/Deeper/c.txt"] != nil, "reads nested folders")
        check(n[".secret"] == nil, "skips hidden files")
        check(n["Code/node_modules"]?.dir == false, "build folders are one planet")
        check(n["Applications"]?.dir == true && n.keys.contains { $0.hasPrefix("Applications/") && $0.hasSuffix(".app") }, "Applications universe holds apps")

        print("Showing more:")
        let t2 = FileTree(root: root, options: ScanOptions(showHidden: true, showLibrary: false, openBuildFolders: true, appsUniverse: false))
        FileTree.queue.sync { t2.loadAll() }
        n = FileTree.queue.sync { names(t2) }
        check(n[".secret"] != nil, "hidden files when asked")
        check(n["Code/node_modules/pkg/index.js"] != nil, "inside build folders when asked")
        check(n["Applications"] == nil, "no Applications universe when turned off")

        print("Loading in steps:")
        FileTree.firstLook = 3
        let t3 = FileTree(root: root, options: ScanOptions(appsUniverse: false))
        FileTree.queue.sync { t3.loadAll() }
        n = FileTree.queue.sync { names(t3) }
        check(n["Docs"]?.partial == true && n["Docs/a.txt"] == nil, "past the budget, folders wait to be loaded")
        let docsNode = FileTree.queue.sync { t3.snapshot().nodes.first { $0.name == "Docs" }! }
        FileTree.queue.sync { _ = t3.expand(docsNode) }
        n = FileTree.queue.sync { names(t3) }
        check(n["Docs/a.txt"] != nil && n["Docs/Deep/Deeper/c.txt"] != nil, "a folder loads when you go to it")
        FileTree.firstLook = 150_000

        print("Live updates:")
        var events = 0
        let watcher = FolderWatcher(path: root.path, exclude: []) { changes in if t.refresh(changes) { events += 1 } }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        write(root.appendingPathComponent("Pics/new.png"))
        check(wait(6) { FileTree.queue.sync { events > 0 && names(t)["Pics/new.png"] != nil } }, "a new file shows up")
        try! fm.createDirectory(at: root.appendingPathComponent("Pics/Trip/Day 1"), withIntermediateDirectories: true)
        write(root.appendingPathComponent("Pics/Trip/Day 1/p.jpg"))
        check(wait(6) { FileTree.queue.sync { names(t)["Pics/Trip/Day 1/p.jpg"] != nil } }, "a new folder shows up with what's in it")
        try! fm.removeItem(at: root.appendingPathComponent("Pics/new.png"))
        check(wait(6) { FileTree.queue.sync { names(t)["Pics/new.png"] == nil } }, "a deleted file disappears")
        let shapeBefore = FileTree.queue.sync { t.snapshot().shape }
        write(root.appendingPathComponent("Docs/a.txt"), "much longer text than before")
        _ = wait(3) { false }
        check(FileTree.queue.sync { t.snapshot().shape } == shapeBefore, "a size change isn't a structure change")
        watcher.stop()

        print("Changing files:")
        let ops = FileOps()
        let trashDir = root.appendingPathComponent(".scratch-trash")
        try! fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
        ops.moveToTrash = { url in   // never your real Trash
            let to = trashDir.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        let docs = root.appendingPathComponent("Docs")
        var r = ops.duplicate([docs.appendingPathComponent("a.txt")])
        check(fm.fileExists(atPath: docs.appendingPathComponent("a copy.txt").path), "duplicate makes \"a copy.txt\"")
        r = ops.duplicate([docs.appendingPathComponent("a.txt")])
        check(fm.fileExists(atPath: docs.appendingPathComponent("a copy 2.txt").path), "then \"a copy 2.txt\"")
        r = ops.undo()
        check(!fm.fileExists(atPath: docs.appendingPathComponent("a copy 2.txt").path), "undo removes the duplicate")
        r = ops.newFolder(in: docs, name: "Plans")
        check(r.made?.lastPathComponent == "Plans", "new folder")
        r = ops.newFolder(in: docs, name: "Plans")
        check(r.made?.lastPathComponent == "Plans 2", "a second one is \"Plans 2\"")
        r = ops.rename(docs.appendingPathComponent("a copy.txt"), to: "renamed.txt")
        check(fm.fileExists(atPath: docs.appendingPathComponent("renamed.txt").path), "rename")
        r = ops.undo()
        check(fm.fileExists(atPath: docs.appendingPathComponent("a copy.txt").path), "undo rename")
        r = ops.move([docs.appendingPathComponent("a copy.txt")], into: root.appendingPathComponent("Pics"), copy: false)
        check(fm.fileExists(atPath: root.appendingPathComponent("Pics/a copy.txt").path), "move into another folder")
        r = ops.move([docs], into: docs.appendingPathComponent("Deep"), copy: false)
        check(r.message == "A folder can't go inside itself.", "a folder can't go inside itself")
        r = ops.move([root.appendingPathComponent("Pics/a copy.txt")], into: root.appendingPathComponent("Pics"), copy: true)
        check(fm.fileExists(atPath: root.appendingPathComponent("Pics/a copy copy.txt").path), "copy into the same folder adds \"copy\"")
        write(root.appendingPathComponent("Docs/a copy.txt"))
        r = ops.move([root.appendingPathComponent("Pics/a copy.txt")], into: docs, copy: false)
        check(r.message?.contains("already an item") == true, "won't overwrite a file with the same name")
        r = ops.trash([docs.appendingPathComponent("Plans 2")])
        check(!fm.fileExists(atPath: docs.appendingPathComponent("Plans 2").path), "move to Trash")
        r = ops.undo()
        check(fm.fileExists(atPath: docs.appendingPathComponent("Plans 2").path), "undo puts it back from the Trash")

        print("Compress and uncompress:")
        let deep = docs.appendingPathComponent("Deep")
        var (cr, step) = ops.compress([deep])
        ops.record(step)
        check(cr.made?.lastPathComponent == "Deep.zip" && fm.fileExists(atPath: docs.appendingPathComponent("Deep.zip").path), "one folder becomes Deep.zip")
        (cr, step) = ops.compress([docs.appendingPathComponent("a.txt"), docs.appendingPathComponent("Plans")])
        ops.record(step)
        check(cr.made?.lastPathComponent == "Archive.zip", "several items become Archive.zip")
        (cr, step) = ops.compress([docs.appendingPathComponent("a.txt"), root.appendingPathComponent("Pics")])
        check(step == nil && cr.message?.contains("one folder") == true, "items from different folders aren't mixed")
        try! fm.moveItem(at: deep, to: root.appendingPathComponent("Deep-original"))
        (cr, step) = ops.extract(docs.appendingPathComponent("Deep.zip"))
        ops.record(step)
        check(cr.made?.lastPathComponent == "Deep" && fm.fileExists(atPath: docs.appendingPathComponent("Deep/Deeper/c.txt").path), "Deep.zip unpacks to its folder")
        (cr, step) = ops.extract(docs.appendingPathComponent("Archive.zip"))
        ops.record(step)
        check(cr.made?.lastPathComponent == "Archive" && fm.fileExists(atPath: docs.appendingPathComponent("Archive/a.txt").path), "several things unpack into a folder")
        check(!(try! fm.contentsOfDirectory(atPath: docs.path)).contains { $0.hasPrefix(".file-universe-unpacking") }, "no unpacking leftovers")
        _ = ops.undo()
        check(!fm.fileExists(atPath: docs.appendingPathComponent("Archive").path), "undo removes what was unpacked")
        write(docs.appendingPathComponent("broken.zip"), "not really a zip")
        (cr, step) = ops.extract(docs.appendingPathComponent("broken.zip"))
        check(step == nil && cr.message != nil, "a broken archive says so")

        print("Unpacking downloads safely:")
        let quarantine = "com.apple.quarantine"
        func quarantined(_ u: URL) -> Bool { getxattr(u.path, quarantine, nil, 0, 0, XATTR_NOFOLLOW) > 0 }
        let got = docs.appendingPathComponent("Got")
        try! fm.createDirectory(at: got, withIntermediateDirectories: false)
        write(got.appendingPathComponent("run.sh"), "echo hi")
        check(FileOps.run("/usr/bin/zip", ["-qr", "got.zip", "Got"], in: docs) == nil && FileOps.run("/usr/bin/tar", ["-cf", "got.tar", "Got"], in: docs) == nil, "make a zip and a tar")
        try! fm.removeItem(at: got)
        for name in ["got.zip", "got.tar"] {
            let a = docs.appendingPathComponent(name)
            _ = "0081;676b0000;Safari;".withCString { setxattr(a.path, quarantine, $0, strlen($0), 0, 0) }
            (cr, step) = ops.extract(a)
            check(cr.made != nil && quarantined(got.appendingPathComponent("run.sh")), "\(name): what's unpacked from a download keeps the download warning")
            try? fm.removeItem(at: got)
        }
        write(docs.appendingPathComponent(".zshrc"), "evil")
        check(FileOps.run("/usr/bin/zip", ["-q", "notes.zip", ".zshrc"], in: docs) == nil, "make a zip holding only a dotfile")
        try! fm.removeItem(at: docs.appendingPathComponent(".zshrc"))
        (cr, step) = ops.extract(docs.appendingPathComponent("notes.zip"))
        check(cr.made?.lastPathComponent == "notes" && !fm.fileExists(atPath: docs.appendingPathComponent(".zshrc").path)
              && fm.fileExists(atPath: docs.appendingPathComponent("notes/.zshrc").path), "a lone hidden file goes into a folder, not loose beside the archive")

        print("Tags:")
        let tagged = docs.appendingPathComponent("a.txt")
        r = ops.setTag("Red", on: true, for: [tagged])
        check(FileOps.tags(of: tagged) == ["Red"], "add a tag")
        r = ops.setTag("Blue", on: true, for: [tagged])
        r = ops.setTag("Red", on: false, for: [tagged])
        check(FileOps.tags(of: tagged) == ["Blue"], "remove a tag")
        _ = ops.undo()
        check(Set(FileOps.tags(of: tagged)) == ["Red", "Blue"], "undo puts the tag back")

        print("Search queries:")
        var sq = SearchQuery()
        check(sq.mdQuery == nil, "nothing to look for, no search")
        sq.text = "tax \"2024\"*"
        check(sq.mdQuery == "(kMDItemFSName == \"*tax \\\"2024\\\"\\**\"cd || kMDItemTextContent == \"tax \\\"2024\\\"\\**\"cdw)", "quotes and wildcards in what you type are escaped")
        sq = SearchQuery(["text": "", "exts": ["pdf", "bad\"ext"], "folders": true, "minSize": 1024, "tags": ["Red"], "after": 0])
        check(sq.mdQuery == "(kMDItemFSName == \"*.pdf\"c || kMDItemContentType == \"public.folder\") && kMDItemFSContentChangeDate >= $time.iso(1970-01-01T00:00:00Z) && kMDItemFSSize >= 1024 && kMDItemUserTags == \"Red\"cd",
              "kind, date, size and tag filters")

        print("Drives:")
        let drive = root.appendingPathComponent("PretendDrive")
        try! fm.createDirectory(at: drive.appendingPathComponent("Backups/2024"), withIntermediateDirectories: true)
        write(drive.appendingPathComponent("Backups/2024/old.txt"))
        let home = root.appendingPathComponent("Home")
        try! fm.createDirectory(at: home.appendingPathComponent("Stuff"), withIntermediateDirectories: true)
        FileTree.placesOverride = [Place(url: drive, name: "Pretend Drive", kind: "removable", ejectable: true)]
        FileTree.placeLook = 1
        let t4 = FileTree(root: home, options: ScanOptions(appsUniverse: false))
        FileTree.queue.sync { t4.loadAll() }
        n = FileTree.queue.sync { names(t4) }
        check(n["Pretend Drive"]?.dir == true && n["Stuff"] != nil, "a drive is its own universe next to your folders")
        check(n["Pretend Drive/Backups/2024/old.txt"] == nil, "only the top of a drive loads up front")
        let payload = FileTree.queue.sync { try! JSONSerialization.jsonObject(with: Data(t4.snapshot().json.utf8)) as! [String: Any] }
        check((payload["placeKind"] as? [String]) == ["removable"] && (payload["ejectable"] as? [Int])?.count == 1, "the page is told it's an ejectable drive")
        check(FileTree.queue.sync { t4.reveal(drive.appendingPathComponent("Backups/2024/old.txt")) }, "a deep file Spotlight found loads the folders on its way")
        n = FileTree.queue.sync { names(t4) }
        check(n["Pretend Drive/Backups/2024/old.txt"] != nil, "and then it's in the universe")
        var placeEvents = 0
        let pw = FolderWatcher(paths: FileTree.queue.sync { t4.placePaths }, exclude: []) { c in if t4.refresh(c) { placeEvents += 1 } }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        write(drive.appendingPathComponent("Backups/2024/new.txt"))
        check(wait(6) { FileTree.queue.sync { names(t4)["Pretend Drive/Backups/2024/new.txt"] != nil } }, "changes on a drive show up live")
        pw.stop()
        FileTree.placesOverride = nil

        print(failures == 0 ? "\nAll Mac checks passed." : "\n\(failures) Mac check(s) failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
