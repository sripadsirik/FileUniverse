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

        print(failures == 0 ? "\nAll Mac checks passed." : "\n\(failures) Mac check(s) failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
