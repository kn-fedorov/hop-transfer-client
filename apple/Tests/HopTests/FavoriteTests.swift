import AppKit
import SwiftUI
import Testing
@testable import Hop

@MainActor
@Suite("Favorite folders", .serialized)
struct FavoriteTests {
    static func filled() -> (TestApp, WindowModel) {
        let studio = server("Studio"), archive = server("Photo archive", protocol: .s3, port: 443), shop = server("Shop", folder: "Work")
        let t = TestApp(sites: [studio, archive, shop])
        t.connector.make = {
            FakeConnection($0, ["/home": [file("/home/Brochure", dir: true), file("/home/Website", dir: true), file("/home/index.html", size: 8_200)],
                                "/home/Website": [file("/home/Website/index.html", size: 8_200)], "/srv/www": [file("/srv/www/images", dir: true)]])
        }
        t.app.servers.addFavorite("/home/Website", on: .thisMac)
        t.app.servers.addFavorite("/srv/www", on: studio)
        t.app.servers.addFavorite("/raw/2026/Harbour in the morning light", on: archive)
        return (t, WindowModel(app: t.app))
    }

    @Test func pictures() async throws {
        let (t, w) = Self.filled()
        await eventually("this Mac") { w.browser.local?.loading == false }
        w.browser.connect(to: try #require(t.app.servers.sites.first), secret: "pw")
        await eventually("server") { w.browser.remote?.loading == false }
        t.app.toasts.dismissAll()
        try await ScreenTests.draw("favorites-window", MainWindow(window: w).environment(w), t, width: 1376, height: 836)
        func section(_ targeted: Bool, _ hovered: String?) -> some View {
            FavoriteSection(library: t.app.servers, open: { _ in }, openInNewTab: { _ in }, targeted: targeted, hovered: hovered)
                .frame(width: DS.serverSidebarWidth).padding(.top, 8).background(DS.side)
        }
        try await ScreenTests.draw("favorites-hover", section(false, t.app.servers.favorites[1].id), t)
        try await ScreenTests.draw("favorites-drop", section(true, nil), t)
        try await ScreenTests.draw("favorites-rename", NameSheet(title: "Rename favorite", message: "The folder keeps its own name.", symbol: "pencil",
                                                                 initial: "Website", action: "Rename", fileName: false) { _ in }, t)
    }

    private func said(_ t: TestApp, _ title: String) -> Toast? { t.app.toasts.all.last { $0.title == title } }

    // MARK: The list

    @Test func addsRenamesReordersAndRemoves() throws {
        let studio = server("Studio"), t = TestApp(sites: [studio]), library = t.app.servers
        #expect(library.addFavorite("/home/Website/", on: .thisMac) == .saved && library.addFavorite("/srv/www", on: studio) == .saved)
        #expect(library.addFavorite("/", on: studio) == .saved)
        #expect(library.favorites.map(\.name) == ["Website", "www", "Studio"] && library.favorites.map(\.path) == ["/home/Website", "/srv/www", "/"])
        #expect(library.favorites.map(\.serverID) == [nil, "Studio", "Studio"])
        #expect(library.addFavorite("/srv/www/", on: studio) == .failed("“www” is a favorite already."))
        #expect(library.addFavorite("/srv/www", on: .thisMac) == .saved, "the same path elsewhere is another folder")
        guard case .failed = library.addFavorite("/x", on: server("unsaved")) else { Issue.record("nobody could connect to it"); return }

        let ids = library.favorites.map(\.id)
        #expect(library.renameFavorite(ids[1], to: "  Live site ") == .saved && library.favorites[1].name == "Live site" && library.favorites[1].path == "/srv/www")
        guard case .failed = library.renameFavorite(ids[1], to: "  ") else { Issue.record("needs a name"); return }
        #expect(library.placeFavorite(ids[0], relativeTo: ids[2], after: true) == .saved)
        #expect(library.favorites.map(\.id) == [ids[1], ids[2], ids[0], ids[3]])
        library.placeFavorite(ids[3], relativeTo: ids[1], after: false)
        #expect(library.favorites.map(\.id) == [ids[3], ids[1], ids[2], ids[0]])
        library.removeFavorite(ids[3])
        #expect(library.favorites.map(\.id) == [ids[1], ids[2], ids[0]] && t.workspace.calls.isEmpty, "no folder is touched")
        library.delete(studio)
        #expect(library.favorites.map(\.id) == [ids[0]], "they go with their server")

        t.store.sidebarError = .Local(message: "disk full")
        #expect(library.removeFavorite(ids[0]) == .failed("disk full") && library.favorites.count == 1)
    }

    @Test func savesNoSecretsAndReadsOlderSettings() throws {
        let studio = server("Studio"), t = TestApp()
        t.app.servers.save(studio, secret: "hunter2")
        t.app.servers.addFavorite("/srv/www", on: studio)
        let saved = try JSONEncoder().encode(t.store.data), text = String(decoding: saved, as: UTF8.self)
        #expect(text.contains("www") && !text.contains("hunter2") && !text.contains("Studio.test") && !text.contains("\"me\""))
        #expect(try JSONDecoder().decode(ServerSidebarData.self, from: saved) == t.store.data)
        let old = try JSONDecoder().decode(ServerSidebarData.self, from: Data(#"{"folders":["Work"],"pins":["a"]}"#.utf8))
        #expect(old.folders == ["Work"] && old.favorites == nil)
    }

    @Test func menusToggleTheRightFolder() async throws {
        let (t, w) = Self.filled()
        await eventually("this Mac") { w.browser.local?.loading == false }
        let pane = try #require(w.browser.local)
        #expect(pane.folderForFavorites == "/home")
        pane.selection = ["/home/index.html"]
        #expect(pane.folderForFavorites == "/home", "a file can't be one")
        pane.selection = ["/home/Brochure"]
        pane.toggleFavorite(pane.folderForFavorites)
        #expect(t.app.servers.favorite("/home/Brochure", on: .thisMac) != nil)
        pane.toggleFavorite(pane.folderForFavorites)
        #expect(t.app.servers.favorite("/home/Brochure", on: .thisMac) == nil)
    }

    // MARK: Opening

    @Test func opensOnThisMac() async throws {
        let (t, w) = Self.filled()
        let website = t.app.servers.favorites[0]
        // Even before this Mac's pane is there.
        w.openFavorite(website)
        await eventually("opened") { w.browser.local?.path == "/home/Website" }
        w.openFavorite(website, inNewTab: true)
        await eventually("opened in a new tab") { w.tabs.count == 2 && w.browser.local?.path == "/home/Website" }
        // With servers on both sides there is no pane for it.
        w.browser.chooseLeft(server("Shop"), secret: "pw")
        w.browser.connect(to: server("Studio"), secret: "pw")
        await eventually("two servers") { w.browser.local?.loading == false && w.browser.remote?.loading == false }
        w.openFavorite(website)
        await eventually("a tab with this Mac") { w.tabs.count == 3 && w.browser.local?.path == "/home/Website" }
    }

    @Test func connectsFirstAndUsesTheTabThatIsThere() async throws {
        let (t, w) = Self.filled()
        t.secrets.kept["Studio"] = "pw"
        let www = t.app.servers.favorites[1]
        w.openFavorite(www)
        await eventually("connected and there") { w.browser.remote?.path == "/srv/www" && w.browser.remote?.loading == false }
        #expect(w.tabs.count == 1 && w.browser.activeSide == .remote && t.connector.last("Studio")?.calls.contains("list /srv/www") == true)
        w.browser.remote?.navigate(to: "/home")
        let connections = t.connector.opened.count
        w.newTab()
        await eventually("this Mac") { w.browser.local?.loading == false }
        w.openFavorite(www)
        await eventually("back in the first tab") { w.selectedTab == w.tabs[0].id && w.browser.remote?.path == "/srv/www" }
        #expect(t.connector.opened.count == connections + 1, "only the new tab's Mac")
    }

    @Test func waitsForAPasswordAndForgetsWhenAnotherServerIsChosen() async throws {
        let (t, w) = Self.filled()
        let www = t.app.servers.favorites[1]
        w.openFavorite(www)
        #expect(w.browser.passwordRequest?.id == "Studio")
        w.browser.connect(to: try #require(w.browser.passwordRequest), secret: "typed")
        await eventually("there") { w.browser.remote?.path == "/srv/www" }
        w.browser.disconnect()
        w.openFavorite(www)
        w.browser.connect(to: server("Shop"), secret: "pw")
        await eventually("elsewhere") { w.browser.remote?.site.id == "Shop" && w.browser.remote?.loading == false }
        w.browser.connect(to: server("Studio"), secret: "pw")
        await eventually("a plain connection") { w.browser.remote?.site.id == "Studio" && w.browser.remote?.loading == false }
        #expect(w.browser.remote?.path == "/home")
    }

    @Test func aLostServerIsConnectedAgainFirst() async throws {
        let (t, w) = Self.filled()
        t.secrets.kept["Studio"] = "pw"
        w.openServer(t.app.servers.sites[0])
        await eventually("connected") { w.browser.remote?.loading == false }
        t.connector.last("Studio")?.error = .Connection(message: "gone")
        w.browser.remote?.refresh()
        await eventually("lost") { w.browser.lost != nil }
        w.openFavorite(t.app.servers.favorites[1])
        await eventually("back, and there") { w.browser.lost == nil && w.browser.remote?.path == "/srv/www" }
    }

    @Test func saysWhenAFolderIsGoneAndStays() async throws {
        let (t, w) = Self.filled()
        t.secrets.kept = ["Studio": "pw", "Photo archive": "pw"]
        await eventually("this Mac") { w.browser.local?.loading == false }
        t.app.servers.addFavorite("/home/Gone", on: .thisMac)
        w.openFavorite(try #require(t.app.servers.favorites.last))
        await eventually("says so") { said(t, "Couldn’t open “Gone”") != nil }
        let toast = try #require(said(t, "Couldn’t open “Gone”"))
        #expect(toast.detail.hasPrefix("/home/Gone on this Mac may have been moved, renamed or deleted.") && w.browser.local?.path == "/home")
        toast.action?.run()
        #expect(t.app.servers.favorite("/home/Gone", on: .thisMac) == nil)

        // Storage such as S3 shows an empty folder instead of an error.
        let make = t.connector.make
        t.connector.make = { site in
            let c = try make(site)
            c.folders["/raw/2026/Harbour in the morning light"] = []
            return c
        }
        w.openFavorite(t.app.servers.favorites[2])
        await eventually("says so too") { said(t, "Couldn’t open “Harbour in the morning light”") != nil }
        #expect(w.browser.remote?.path == "/home")
    }

    // MARK: Dragging

    @Test func serverFilesOnlySayThatTheyAreDragged() async throws {
        let (t, w) = Self.filled()
        w.openServer(t.app.servers.sites[0], secret: "pw")
        await eventually("connected") { w.browser.remote?.loading == false }
        let list = FileTable(pane: try #require(w.browser.remote), browser: w.browser, side: .remote, tags: [:], dropTargeted: .constant(false),
                             open: { _ in }, rename: { _ in }, delete: { _ in }, menu: { _ in AnyView(EmptyView()) })
        let coordinator = list.makeCoordinator(), table = FileTable.Table()
        coordinator.table = table
        coordinator.show(w.browser.remote?.entries ?? [], in: "/home", tags: [:], selection: [])
        let writer = try #require(coordinator.tableView(table, pasteboardWriterForRow: 0))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.writeObjects([writer])
        let mark = NSPasteboard.PasteboardType(SidebarDrag.serverFiles.identifier)
        #expect(board.availableType(from: [mark]) != nil && board.data(forType: mark)?.isEmpty != false)
    }

    /// Lets go of something over the sidebar the way AppKit does.
    @Test func foldersDroppedOnTheSidebar() async throws {
        let studio = server("Studio"), t = TestApp(sites: [studio])
        let w = WindowModel(app: t.app)
        await eventually("this Mac") { w.browser.local?.loading == false }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: DS.serverSidebarWidth, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TabSidebar(window: w, showTabs: .constant(true)).environment(t.app).environment(w))
        window.layoutIfNeeded()
        defer { window.contentView = nil }
        try await Task.sleep(for: .milliseconds(200))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hop-favorite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let note = folder.appendingPathComponent("note.txt")
        try Data().write(to: note)
        for (url, over) in [(folder, 300.0), (note, 300)] {
            let drag = PretendDrag([url as NSURL], at: NSPoint(x: 100, y: over), in: window)
            let target = try #require(drag.target(), "something takes files here")
            _ = target.draggingEntered(drag)
            try await Task.sleep(for: .milliseconds(50))
            #expect(target.draggingUpdated(drag) == .copy)
            _ = target.prepareForDragOperation(drag)
            #expect(target.performDragOperation(drag) == true)
        }
        await eventually("added") { t.app.servers.favorites.map(\.name) == [folder.lastPathComponent] }
        await eventually("a file isn't") { said(t, "“note.txt” is a file") != nil }
    }
}

/// A drag that AppKit never sees.
@MainActor
private final class PretendDrag: NSObject, @preconcurrency NSDraggingInfo {
    let board = NSPasteboard.withUniqueName()
    let point: NSPoint
    let window: NSWindow

    init(_ items: [any NSPasteboardWriting], at point: NSPoint, in window: NSWindow) {
        (self.point, self.window) = (point, window)
        super.init()
        board.clearContents()
        board.writeObjects(items)
    }

    /// The deepest view under the pointer that takes these types.
    func target() -> NSView? {
        func find(_ view: NSView) -> NSView? {
            guard view.bounds.contains(view.convert(point, from: nil)) else { return nil }
            for child in view.subviews.reversed() { if let found = find(child) { return found } }
            return board.availableType(from: view.registeredDraggedTypes) != nil ? view : nil
        }
        return window.contentView.flatMap(find)
    }

    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .move] }
    var draggingLocation: NSPoint { point }
    var draggedImageLocation: NSPoint { point }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { board }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
