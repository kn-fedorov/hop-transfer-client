import AppKit
import UniformTypeIdentifiers
import SwiftUI
import Testing
@testable import Hop

@MainActor
@Suite("Drag and drop")
struct DragTests {
    @Test func sidebarDropZonesAndPayloads() async throws {
        let folder = ServerItem.folder("Work")
        for (y, edge) in [(2.0, ServerLibrary.Placement.before), (15.0, .inside), (28.0, .after)] {
            #expect(SidebarDrop.resolve(on: folder, parent: "", y: y, draggingFolder: false).edge == edge)
        }
        #expect(SidebarDrop.resolve(on: folder, parent: "", y: 18, draggingFolder: true).edge == .after)
        #expect(SidebarDrop.resolve(on: .server("s"), parent: "Work", y: 2, draggingFolder: true)
                == SidebarDrop(item: folder, edge: .after))
        for (key, pinned, type, value) in [(folder, false, SidebarDrag.folder, "Work"),
                                          (.server("s"), false, SidebarDrag.server, "s"),
                                          (.server("s"), true, SidebarDrag.pin, "s")] {
            let provider = SidebarDrag.provider(key: key, pinned: pinned)
            let data: Data? = await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(for: type) { data, _ in continuation.resume(returning: data) }
            }
            #expect(data == Data(value.utf8))
            #expect(!provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))
        }
    }

    @Test func copyBetweenTwoServersUsesEachCredential() async {
        let a = server("source"), b = server("target")
        let t = TestApp(sites: [a, b])
        t.app.servers.save(a, secret: "left")
        let tab = await t.browser(on: b, secret: "right")
        tab.chooseLeft(a)
        await eventually("left server opened") { tab.local?.site.id == a.id }
        for reverse in [false, true] {
            let id = t.queue.next
            let item = file("/home/example")
            if reverse { tab.download([item]) } else { tab.upload([item]) }
            await eventually("download queued") { t.queue.next == id + 1 }
            #expect(t.queue.calls.last?.hasSuffix(reverse ? " right" : " left") == true)
            t.app.transfers.apply(transfer(id, .done, .download))
            await eventually("upload queued") { t.queue.next == id + 2 }
            #expect(t.queue.calls.last?.hasSuffix(reverse ? " left" : " right") == true)
            t.app.transfers.apply(transfer(id + 1, .done))
        }
    }

    @Test func twoLocalPanesAndFolderDisclosure() async throws {
        let t = TestApp(), tab = await t.browser()
        let dir = file("/home/folder", dir: true), item = file("/home/folder/note")
        let conn = try #require(t.connector.last(Site.thisMac.id))
        conn.folders = ["/home": [dir], dir.path: [item]]
        let pane = try #require(tab.local)
        pane.refresh()
        await eventually("folder listed") { pane.entries == [dir] }
        pane.toggleFolder(dir)
        await eventually("child listed inline") { pane.entries == [dir, item] }
        pane.selection = [item.path]
        pane.toggleFolder(dir)
        #expect(pane.entries == [dir] && pane.selection.isEmpty && pane.path == "/home")
        tab.connect(to: .thisMac, secret: nil)
        await eventually("right mac opened") { tab.remote?.isLocal == true }
        tab.upload([item])
        await eventually("copied locally") { t.workspace.calls.contains(#"copy ["/home/folder/note"] to /home"#) }
    }

    @Test func whatADropWouldDo() async {
        let t = TestApp(), here = await t.browser(), b = await t.browser(on: server("shop"))
        let mine = DroppedFiles.here(["/home/a", "/home/dir"], fromHop: true), finders = DroppedFiles.here(["/else/a"], fromHop: false)
        let theirs = DroppedFiles.onServer([file("/home/x")], b)
        #expect(b.effect(of: mine, on: .remote, into: "/srv", copying: false) == .copy)
        #expect(b.effect(of: finders, on: .remote, into: "/srv", copying: false) == .copy)
        #expect(here.effect(of: finders, on: .remote, into: "/srv", copying: false) == nil, "no server to drop on")
        #expect(b.effect(of: mine, on: .local, into: "/home/other", copying: false) == .move)
        #expect(b.effect(of: mine, on: .local, into: "/home/other", copying: true) == .copy)
        #expect(b.effect(of: finders, on: .local, into: "/home", copying: false) == .copy)
        for folder in ["/home", "/home/dir", "/home/dir/deeper"] {
            #expect(b.effect(of: mine, on: .local, into: folder, copying: false) == nil, "\(folder) can't take them")
        }
        #expect(b.effect(of: mine, on: .local, into: "/home/dir2", copying: false) == .move)
        #expect(b.effect(of: theirs, on: .local, into: "/home", copying: false) == .copy)
        #expect(b.effect(of: theirs, on: .remote, into: "/home", copying: false) == nil, "it is there already")
        #expect(b.effect(of: theirs, on: .remote, into: "/home/dir", copying: false) == .move)
        #expect(b.effect(of: theirs, on: .remote, into: "/home/dir", copying: true) == nil, "⌥ asks for a copy, so it doesn't move")
        #expect(b.effect(of: theirs, on: .remote, into: "/home/x/deeper", copying: false) == nil, "not into itself")
        let other = await t.browser(on: server("other"))
        #expect(other.effect(of: theirs, on: .remote, into: "/home", copying: false) == .copy)
        #expect(b.effect(of: .here([], fromHop: false), on: .remote, into: "/", copying: false) == nil)
    }

    @Test func droppingDoesIt() async {
        let t = TestApp(), b = await t.browser(on: server("shop"))
        b.drop(.here(["/a", "/b"], fromHop: false), on: .remote, into: "/srv/www", effect: .copy)
        #expect(t.queue.calls.last == #"upload ["/a", "/b"] to /srv/www pw"#)
        b.drop(.onServer([file("/home/x"), file("/home/d", dir: true)], b), on: .local, into: "/home/in", effect: .copy)
        #expect(t.queue.calls.last == #"download ["/home/x", "/home/d"] to /home/in pw"#)
        b.drop(.here(["/a"], fromHop: true), on: .local, into: "/home/in", effect: .move)
        await eventually("moved and refreshed") { t.workspace.calls.last == #"move ["/a"] to /home/in"# && b.local?.loading == false }
        t.workspace.trashError = HopError.Local(message: "in the way")
        b.drop(.here(["/a"], fromHop: false), on: .local, into: "/home/in", effect: .copy)
        await eventually("the reason shows") { b.local?.error == "in the way" }
    }

    /// Finder asks for a server file at an exact place and waits for it.
    @Test func handsAFileToFinder() async throws {
        let t = TestApp(), b = await t.browser(on: server("shop"))
        func ask(_ path: String, _ end: TransferState) async throws {
            let id = t.queue.next
            async let done: Void = b.download(file("/home/x.txt"), as: path)
            await eventually("asked") { t.queue.next > id }
            t.app.transfers.apply(transfer(id, .running, .download))
            t.app.transfers.apply(transfer(id, end, .download))
            try await done
        }
        try await ask("/Desk/x.txt", .done)
        #expect(t.queue.calls.contains(#"download ["/home/x.txt"] to /Desk pw"#))
        try await ask("/Desk/x 2.txt", .done)
        #expect(t.workspace.calls.last == "move /opened/x.txt to /Desk/x 2.txt")
        await #expect(throws: HopError.self) { try await ask("/Desk/x.txt", .failed(message: "gone")) }
        await #expect(throws: CancellationError.self) { try await ask("/Desk/x.txt", .cancelled) }
    }

    @Test func placesFilesWithoutReplacing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hop-place-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let into = root.appendingPathComponent("into")
        try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b"), taken = into.appendingPathComponent("b")
        for (url, text) in [(a, "a"), (b, "new"), (taken, "old")] { try text.write(to: url, atomically: true, encoding: .utf8) }
        let mac = MacWorkspace()
        await #expect(throws: HopError.self) { try await mac.place([a.path, b.path], in: into.path, moving: true) }
        #expect(try String(contentsOf: taken, encoding: .utf8) == "old")
        #expect(FileManager.default.fileExists(atPath: a.path), "nothing moved when one was in the way")
        try await mac.place([a.path], in: into.path, moving: false)
        #expect(FileManager.default.fileExists(atPath: a.path))
        try FileManager.default.removeItem(at: into.appendingPathComponent("a"))
        try await mac.place([a.path], in: into.path, moving: true)
        #expect(!FileManager.default.fileExists(atPath: a.path) && FileManager.default.fileExists(atPath: into.path + "/a"))
    }

    // MARK: The table itself

    private func table(_ b: BrowserModel, _ side: BrowserModel.Side) async throws -> (NSWindow, NSTableView, NSScrollView) {
        let pane = try #require(side == .local ? b.local : b.remote)
        let view = VStack(spacing: 0) {
            Color.clear.frame(height: 100)
            FileTable(pane: pane, browser: b, side: side, tags: [:], dropTargeted: .constant(false), open: { _ in }, rename: { _ in }, delete: { _ in },
                      menu: { _ in AnyView(Button("Open") {}) })
        }.frame(width: 500, height: 400).ignoresSafeArea()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.layoutIfNeeded()
        func find(_ v: NSView) -> NSTableView? { v as? NSTableView ?? v.subviews.lazy.compactMap(find).first }
        await eventually("a table") { window.contentView.flatMap(find) != nil }
        let table = try #require(window.contentView.flatMap(find))
        return (window, table, try #require(table.enclosingScrollView))
    }

    @Test func theTableDragsAndScrolls() async throws {
        let t = TestApp()
        t.connector.make = { FakeConnection($0, ["/home": (0..<200).map { file("/home/f\($0)") } + [file("/home/dir", dir: true)]]) }
        let b = await t.browser(on: server("shop"))
        let (w1, mine, scroll) = try await table(b, .local), (w2, theirs, _) = try await table(b, .remote)
        defer { w1.contentView = nil; w2.contentView = nil }
        #expect(mine.numberOfRows == 201)
        // The list and its scroller start right under the header, title bar or not.
        #expect(scroll.contentInsets.top == TableInset.top && scroll.contentView.bounds.minY == -TableInset.top)
        let bar = try #require(scroll.verticalScroller as? SlimScroller)
        #expect(bar.thumb.width <= 5 && bar.thumb.width > 0)
        #expect(bar.bounds.width > bar.thumb.width)
        #expect(bar.thumb.height == bar.rect(for: .knob).height)
        #expect(scroll.bounds.contains(scroll.convert(bar.bounds, from: bar)))
        #expect(mine.rect(ofRow: 0).height == 20)
        #expect(abs(scroll.convert(scroll.bounds, to: nil).height - 300) < 1)

        #expect(abs(mine.frame.width - scroll.contentView.bounds.width) < 1, "rows as wide as the list")

        b.local?.sizeWidth = 116
        b.local?.dateWidth = 158
        await eventually("column widths follow the header") {
            mine.tableColumns[1].width == 116 && mine.tableColumns[2].width == 158 + TableInset.value
        }

        let row = 5, entry = try #require(b.local?.entries[row])
        let url = mine.dataSource?.tableView?(mine, pasteboardWriterForRow: row) as? NSURL
        #expect(url?.path == entry.path)
        #expect(theirs.dataSource?.tableView?(theirs, pasteboardWriterForRow: row) is NSFilePromiseProvider)

        let coordinator = try #require(mine.delegate as? FileTable.Coordinator)
        let menu = try #require(coordinator.menu(forRow: row))
        menu.update()
        #expect(menu.items.map(\.title) == ["Open"] && mine.selectedRowIndexes == [row], "a right click picks the row under it")

        mine.selectRowIndexes([1, 2], byExtendingSelection: false)
        #expect(b.local?.selection.count == 2)
        b.local?.selection = [entry.id]
        await eventually("the table follows") { mine.selectedRowIndexes == [row] }
    }
}
