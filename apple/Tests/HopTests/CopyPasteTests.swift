import AppKit
import SwiftUI
import Testing
@testable import Hop

private func link(_ path: String) -> FileEntry {
    FileEntry(name: FilePath.leaf(of: path), path: path, isDir: false, isSymlink: true, size: 1, modified: nil, permissions: nil)
}

@MainActor
@Suite("Copy and paste")
struct CopyPasteTests {
    let t = TestApp()

    init() {
        t.connector.make = {
            FakeConnection($0, ["/home": [file("/home/a"), file("/home/d", dir: true), file("/home/to", dir: true)], "/home/to": [], "/home/d": [file("/home/d/x")]])
        }
    }

    private func said(_ title: String) -> Toast? { t.app.toasts.all.last { $0.title == title } }

    // MARK: Copying

    @Test func onlyAMarkOfServerFilesLeavesHop() async throws {
        let shop = server("shop"), b = await t.browser(on: shop, secret: "hunter2")
        b.copy([file("/home/d", dir: true), file("/home/d/x"), file("/home/a")], on: .remote)
        let mark = try #require(t.clipboard.text)
        #expect(UUID(uuidString: mark) != nil && t.clipboard.files.isEmpty, "no name, address or password")
        guard case .onServer(let files) = t.app.copied.content() else { Issue.record("should be known"); return }
        #expect(files.items.map(\.path) == ["/home/d", "/home/a"], "what is in a folder comes with it")
        b.copy([file("/home/a")], on: .local)
        #expect(t.clipboard.files == ["/home/a"] && t.clipboard.text == nil)
    }

    @Test func theRealClipboardWorksWithFinder() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = MacClipboard(board: board)
        #expect(!clipboard.hasFiles() && clipboard.paths().isEmpty && clipboard.mark() == nil)
        clipboard.copy(["/tmp/a b", "/tmp/ü"])
        #expect(clipboard.hasFiles() && clipboard.paths() == ["/tmp/a b", "/tmp/ü"] && clipboard.mark() == nil)
        #expect(board.availableType(from: [.fileURL]) != nil, "what Finder looks for")
        clipboard.copy(mark: "m")
        #expect(clipboard.hasFiles() && clipboard.paths().isEmpty && clipboard.mark() == "m")
        #expect(board.string(forType: .string) == nil)
        board.clearContents()
        board.setString("/tmp/a", forType: .string)
        #expect(!clipboard.hasFiles(), "text isn't files")
    }

    // MARK: Pasting copies

    @Test func filesOnThisMac() async {
        let b = await t.browser(on: server("shop"))
        t.clipboard.copy(["/other/x"])
        await b.paste(on: .remote)
        #expect(t.queue.calls.last == #"upload ["/other/x"] to /home pw"#)
        await b.paste(on: .local)
        #expect(t.workspace.calls.last == #"copy ["/other/x"] to /home"#)
        // Where they are already, they get a second copy.
        t.clipboard.copy(["/home/a", "/home/d"])
        await b.paste(on: .local)
        #expect(t.connector.opened.first?.connection?.calls.contains("duplicate a") == true)
        #expect(t.queue.calls.last == "duplicate /home/d -")
        #expect(b.undo.steps.isEmpty)
    }

    @Test func filesOnAServer() async {
        let b = await t.browser(on: server("shop"))
        b.copy([file("/home/a")], on: .remote)
        await b.paste(on: .local)
        #expect(t.queue.calls.last == #"download ["/home/a"] to /home pw"#)
        await b.paste(on: .remote)
        #expect(t.connector.last("shop")?.calls.contains("duplicate a") == true)
        b.remote?.navigate(to: "/home/to")
        await b.paste(on: .remote)
        #expect(t.queue.calls.last == "copy /home/a into /home/to pw")
        let id = t.queue.next - 1
        t.app.transfers.apply(transfer(id, .running, .duplicate, name: "a"))
        t.app.transfers.apply(transfer(id, .done, .duplicate, name: "a"))
        #expect(said("Copy complete")?.detail == "“a” in www on h.test")
        // Not into itself.
        b.copy([file("/home/to", dir: true)], on: .remote)
        let calls = t.queue.calls
        await b.paste(on: .remote)
        #expect(t.queue.calls == calls && said("Couldn’t paste")?.detail == "A folder can’t be copied into itself.")
    }

    @Test func toAnotherServerInAnotherTab() async {
        let from = await t.browser(on: server("one"), secret: "first"), to = await t.browser(on: server("two"), secret: "second")
        from.copy([file("/home/a")], on: .remote)
        await to.paste(on: .remote)
        await eventually("down first") { t.queue.calls.last == #"download ["/home/a"] to /opened first"# }
        t.app.transfers.apply(transfer(t.queue.next - 1, .done, .download))
        await eventually("then up") { t.queue.calls.last == #"upload ["/opened/a"] to /home second"# }
        t.app.transfers.apply(transfer(t.queue.next - 1, .done))
    }

    @Test func onlyFromTheSameServer() async {
        let one = await t.browser(on: server("one")), two = await t.browser(on: server("two"))
        one.copy([file("/home/a")], on: .remote)
        let calls = t.queue.calls
        one.connect(to: server("three"), secret: "pw")
        await eventually("another server") { one.remote?.site.id == "three" && one.remote?.loading == false }
        for tab in [one, two] {
            for side in [BrowserModel.Side.local, .remote] {
                t.app.toasts.dismissAll()
                await tab.paste(on: side)
                #expect(said("Couldn’t paste")?.detail == "“one” isn’t connected any more. Connect to it and copy the files again.")
            }
        }
        #expect(t.queue.calls == calls)
        // Another tab on the same server is as good.
        let again = await t.browser(on: server("one"), secret: "new")
        again.remote?.navigate(to: "/home/to")
        await again.paste(on: .remote)
        #expect(t.queue.calls.last == "copy /home/a into /home/to new")
        // The same name and host for someone else isn't.
        let other = Site(id: "one", name: "one", protocol: .sftp, host: "one.test", port: 22, username: "root", auth: .password, remotePath: "", localPath: "", folder: "", region: "")
        let root = await t.browser(on: other)
        root.remote?.navigate(to: "/home/to")
        await root.paste(on: .remote)
        #expect(t.queue.calls.last == "copy /home/a into /home/to new")
    }

    @Test func aMarkNobodyKnowsAndALockedHopPasteNothing() async {
        let b = await t.browser(on: server("shop"))
        #expect(!b.canPaste(on: .local), "nothing copied")
        t.clipboard.copy(mark: "from before")
        await b.paste(on: .local)
        #expect(said("Couldn’t paste")?.detail == "Hop no longer has these files. Copy them again.")

        let locked = TestApp(passcode: "1234")
        let tab = await locked.browser()
        locked.clipboard.copy(["/other/x"])
        #expect(locked.app.lock.isLocked && !tab.canPaste(on: .local))
        await tab.paste(on: .local)
        tab.copy([file("/home/a")], on: .local)
        #expect(locked.clipboard.files == ["/other/x"] && !locked.workspace.calls.contains { $0.hasPrefix("copy") })
    }

    // MARK: Moving

    @Test func movesWithinAPlace() async {
        let b = await t.browser(on: server("shop"))
        t.clipboard.copy(["/other/x"])
        await b.paste(on: .local, moving: true)
        #expect(t.workspace.calls.last == #"move ["/other/x"] to /home"#)
        t.clipboard.copy(["/home/a"])
        await b.paste(on: .local, moving: true)
        #expect(said("Couldn’t move")?.detail == "It is in this folder already.")
        b.copy([file("/home/a")], on: .remote)
        b.remote?.navigate(to: "/home/to")
        await b.paste(on: .remote, moving: true)
        #expect(t.connector.last("shop")?.calls.contains("move /home/a to /home/to") == true)
        t.app.toasts.dismissAll()
        await b.paste(on: .local)
        #expect(said("Couldn’t paste") != nil, "they aren't there any more")
    }

    /// Starts a move of /home/a and lets its only transfer end like this.
    private func moved(up: Bool, _ end: TransferState = .done, whole: Bool = true, there: UInt64 = 1, then: [[FileEntry]] = []) async throws -> (mac: [String], server: [String]) {
        let b = await t.browser(on: server("shop"))
        let mac = try #require(t.connector.opened.first?.connection), shop = try #require(t.connector.last("shop"))
        let (origin, target) = up ? (mac, shop) : (shop, mac)
        origin.inItems["/home/a"] = [[file("/home/a")]] + then
        target.inItems["/home/a"] = [[file("/home/a", size: there)]]
        b.copy([file("/home/a")], on: up ? .local : .remote)
        let move = Task { await b.paste(on: up ? .remote : .local, moving: true) }
        await eventually("on its way") { t.queue.next == 2 }
        #expect(!t.workspace.calls.contains { $0.hasPrefix("trash") } && !shop.calls.contains { $0.hasPrefix("delete") })
        t.app.transfers.apply(transfer(1, .running, up ? .upload : .download))
        t.app.transfers.apply(transfer(1, end, up ? .upload : .download, whole: whole))
        await move.value
        return (t.workspace.calls.filter { $0.hasPrefix("trash") }, shop.calls.filter { $0.hasPrefix("delete") })
    }

    @Test func upAndThenTheOriginalGoesToTheTrash() async throws {
        let gone = try await moved(up: true)
        #expect(gone.mac == ["trash /home/a"] && gone.server.isEmpty)
        #expect(said("Moved 1 item")?.detail == "To home on shop")
    }

    @Test func downAndThenTheOriginalIsDeleted() async throws {
        let gone = try await moved(up: false)
        #expect(gone.mac.isEmpty && gone.server == [#"delete ["/home/a"]"#])
        #expect(said("Moved 1 item")?.detail == "To home on this Mac")
    }

    @Test(arguments: [true, false])
    func anyDoubtKeepsTheOriginal(up: Bool) async throws {
        for (end, whole, there, then, why) in [
            (.done, false, 1, [], "Something was left out"),
            (.done, true, 2, [], "The copy isn’t complete."),
            (.done, true, 1, [[file("/home/a", size: 5)]], "It was changed while it was copied."),
            (.failed(message: "disk full"), true, 1, [], "disk full"),
        ] as [(TransferState, Bool, UInt64, [[FileEntry]], String)] {
            let one = CopyPasteTests()
            let gone = try await one.moved(up: up, end, whole: whole, there: there, then: then)
            #expect(gone.mac.isEmpty && gone.server.isEmpty, "\(why)")
            let detail = try #require(one.said("Couldn’t move")?.detail)
            #expect(detail.hasPrefix("“a” is still where it was. ") && detail.contains(why), "\(detail)")
            #expect(one.said("Moved 1 item") == nil)
        }
        let stopped = CopyPasteTests()
        let gone = try await stopped.moved(up: up, .cancelled)
        #expect(gone.mac.isEmpty && gone.server.isEmpty && stopped.said("Stopped moving “a”") != nil)
    }

    @Test func linksArentMovedBetweenPlaces() async throws {
        let b = await t.browser(on: server("shop"))
        t.connector.opened.first?.connection?.inItems["/home/d"] = [[file("/home/d", dir: true), link("/home/d/l")]]
        b.copy([file("/home/d", dir: true)], on: .local)
        await b.paste(on: .remote, moving: true)
        #expect(said("Couldn’t move")?.detail.contains("links") == true && t.queue.next == 1)
    }

    @Test func comparesWhatArrived() {
        let original = [file("/a/d", dir: true), file("/a/d/.DS_Store"), file("/a/d/e\u{301}", size: 3), file("/a/d/s", dir: true)]
        let copy = [file("/b/d", dir: true), file("/b/d/extra"), file("/b/d/\u{e9}", size: 3), file("/b/d/s", dir: true)]
        #expect(copy.holdAll(of: original))
        #expect(!copy.dropLast().holds(original), "an empty folder is missing")
        #expect(![file("/b/d", dir: true), file("/b/d/\u{e9}", size: 4), file("/b/d/s", dir: true)].holdAll(of: original), "another size")
        #expect(![file("/b/d", dir: true), file("/b/d/\u{e9}", size: 3), file("/b/d/s")].holdAll(of: original), "a file, not a folder")
        #expect(![].holdAll(of: original) && !copy.holdAll(of: []))
    }
}

private extension ArraySlice<FileEntry> {
    func holds(_ original: [FileEntry]) -> Bool { Array(self).holdAll(of: original) }
}

@MainActor
@Suite("Undo")
struct UndoTests {
    let t = TestApp()

    init() {
        // Everything these tests make or move is found where it goes.
        t.connector.make = {
            let names = ["a", "b", "x", "new", "note"]
            return FakeConnection($0, ["/home": names.map { file("/home/\($0)") } + [file("/home/to", dir: true)],
                                       "/home/to": names.map { file("/home/to/\($0)") }, "/trash": names.map { file("/trash/\($0)") }])
        }
    }

    private func said(_ title: String) -> Toast? { t.app.toasts.all.last { $0.title == title } }

    @Test func takesBackEachKindOfStep() async throws {
        let b = await t.browser(on: server("shop"))
        let mac = try #require(b.local), shop = try #require(b.remote), c = try #require(t.connector.last("shop"))
        await shop.rename(file("/home/a"), to: "x")
        await shop.renameMany([(file("/home/a"), "x"), (file("/home/b"), "a")])
        await shop.move([file("/home/a"), file("/home/b")], into: "/home/to")
        await shop.createFolder(named: "new")
        await shop.createFile(named: "note")
        await mac.delete([file("/home/a")])
        #expect(b.undo.steps.map(\.name) == ["Rename", "Rename", "Move", "New Folder", "New File", "Move to Trash"])

        await b.undoLast()
        #expect(t.connector.opened.first?.connection?.calls.contains(#"back ["/trash/a to /home/a"]"#) == true)
        #expect(said("Move to Trash undone")?.detail == "“a” is back in “home”")
        for _ in 0..<5 { await b.undoLast() }
        #expect(c.calls.filter { $0.hasPrefix("back") || $0.hasPrefix("remove") } == [
            "remove /home/note", "remove /home/new",
            #"back ["/home/to/b to /home/b", "/home/to/a to /home/a"]"#,
            #"back ["/home/a to /home/b", "/home/x to /home/a"]"#,
            #"back ["/home/x to /home/a"]"#,
        ], "the latest first")
        #expect(b.undo.next == nil)
        await b.undoLast()
    }

    @Test func movesOnThisMac() async {
        let b = await t.browser()
        t.clipboard.copy(["/other/x"])
        await b.paste(on: .local, moving: true)
        #expect(b.undo.next?.name == "Move")
        b.drop(.here(["/home/to/a"], fromHop: true), on: .local, into: "/home", effect: .move)
        await eventually("dragging counts too") { b.undo.steps.count == 2 }
        // From another disk it would have to be copied back.
        t.workspace.oneDisk = false
        await b.paste(on: .local, moving: true)
        #expect(b.undo.steps.isEmpty)
    }

    @Test func refusesAndSaysWhy() async throws {
        let b = await t.browser(on: server("shop"))
        let shop = try #require(b.remote), c = try #require(t.connector.last("shop"))
        await shop.rename(file("/home/a"), to: "x")
        c.error = .Remote(message: "“x” was changed since.")
        await b.undoLast()
        #expect(said("Couldn’t undo Rename")?.detail == "“x” was changed since.")
        #expect(b.undo.steps.isEmpty, "it won't get better")
    }

    @Test func waitsForALostServerAndForgetsOneThatWasLeft() async throws {
        let b = await t.browser(on: server("shop"))
        await b.local?.createFolder(named: "new")
        await b.remote?.rename(file("/home/a"), to: "x")
        let c = try #require(t.connector.last("shop"))
        c.error = .Connection(message: "gone")
        await b.undoLast()
        #expect(b.lost != nil && b.undo.next?.name == "Rename")
        t.app.toasts.dismissAll()
        await b.undoLast()
        #expect(said("Couldn’t undo Rename")?.detail == "The server isn’t connected right now.")
        b.reconnectNow()
        await eventually("reconnected") { b.lost == nil && b.remote?.loading == false }
        await b.undoLast()
        #expect(t.connector.last("shop")?.calls.contains(#"back ["/home/x to /home/a"]"#) == true)
        await b.remote?.rename(file("/home/a"), to: "x")
        b.disconnect()
        #expect(b.undo.steps.map(\.name) == ["New Folder"])
    }

    @Test func neverReachesPastWhatCantBeUndone() async throws {
        let b = await t.browser(on: server("shop"))
        let shop = try #require(b.remote), c = try #require(t.connector.last("shop"))
        func rename() async { await shop.rename(file("/home/a"), to: "x"); #expect(b.undo.next != nil) }
        await rename()
        await shop.delete([file("/home/b")])
        #expect(b.undo.next == nil, "deleted for good")
        await rename()
        c.slow = ["/home/b"]
        await shop.rename(file("/home/b"), to: "x")
        #expect(b.undo.next == nil, "the server has to copy it")
        await rename()
        await shop.move([file("/home/a"), file("/home/b")], into: "/home/to")
        #expect(b.undo.next == nil, "not half of a move")
        await rename()
        await shop.rename(file("/home/a"), to: "nobody knows")
        #expect(b.undo.next == nil, "what is there now isn't known")
        t.workspace.trashFolder = nil
        await b.local?.createFolder(named: "new")
        await b.local?.delete([file("/home/a")])
        #expect(b.undo.next == nil, "nor where it is in the Trash")
    }

    @Test func remembersWhatWentBeforeAFailure() async throws {
        let b = await t.browser()
        await b.local?.delete([file("/home/a"), file("/home/b")])
        guard case .putBack(let items) = b.undo.next?.work else { Issue.record("should be known"); return }
        #expect(items.map(\.to) == ["/home/b", "/home/a"])
        for n in 0..<60 { b.undo.add(UndoStep(name: "\(n)", work: .remove(file("/x")), address: "")) }
        #expect(b.undo.steps.count == 50 && b.undo.next?.name == "59")
    }

    /// With the real engine and the real Trash, and one small file of its own.
    @Test func theRealTrashGivesItBack() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hop-undo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("a").path
        try Data("mine".utf8).write(to: URL(fileURLWithPath: path))
        let c = try await Hop.connect(site: .thisMac, secret: nil, verifier: HostKeyBridge { _ in false })
        let place = try #require(try MacWorkspace().trash(path))
        #expect(!FileManager.default.fileExists(atPath: path))
        try await c.putBack(items: [PutBack(left: try await c.stat(path: place), to: path)])
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "mine" && !FileManager.default.fileExists(atPath: place))
    }

    // MARK: The keyboard

    @Test func theListAnswersTheEditMenuAndTextFieldsKeepTheirOwn() async throws {
        let b = await t.browser(on: server("shop"))
        let table = FileTable.Table()
        let list = FileTable(pane: try #require(b.remote), browser: b, side: .remote, tags: [:], dropTargeted: .constant(false),
                             open: { _ in }, rename: { _ in }, delete: { _ in }, menu: { _ in AnyView(EmptyView()) })
        let coordinator = list.makeCoordinator()
        table.coordinator = coordinator
        func item(_ action: String) -> NSMenuItem { NSMenuItem(title: "Undo", action: Selector((action)), keyEquivalent: "") }
        for action in ["copy:", "paste:", "moveItemsHere:", "undo:"] {
            #expect(table.responds(to: Selector((action))) && !table.validateUserInterfaceItem(item(action)), "\(action): nothing to do")
        }
        t.clipboard.copy(["/other/x"])
        await b.remote?.rename(file("/home/a"), to: "x")
        let undo = item("undo:")
        #expect(table.validateUserInterfaceItem(undo) && undo.title == "Undo Rename")
        #expect(table.validateUserInterfaceItem(item("paste:")) && table.validateUserInterfaceItem(item("moveItemsHere:")))
        table.paste(nil)
        await eventually("pasted") { t.queue.calls.last == #"upload ["/other/x"] to /home pw"# }
        table.undo(nil)
        await eventually("undone") { b.undo.steps.isEmpty && !b.undo.busy }
        #expect(!table.validateUserInterfaceItem(undo) && undo.title == "Undo")
        // A text field has the keyboard first, and never passes these on.
        #expect(NSTextView().responds(to: #selector(NSText.copy(_:))) && NSTextView().responds(to: #selector(NSText.paste(_:))))
        #expect(!NSTextView().responds(to: #selector(FileTable.Table.moveItemsHere(_:))))
    }
}
