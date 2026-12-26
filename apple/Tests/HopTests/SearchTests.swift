import SwiftUI
import Testing
@testable import Hop

@MainActor
@Suite("Searching subfolders", .serialized)
struct SearchTests {
    static let found = [file("/home/Website/index.html", size: 8_200), file("/home/Website/shop/index.html", size: 12_400),
                        file("/home/Website/shop/archive/2025/old-index.html", size: 9_100), file("/home/Brochure/index", dir: true),
                        file("/home/Brochure/print/index-of-photographs-for-the-spring-edition.pdf", size: 2_400_000), file("/home/index.txt", size: 400)]

    static let folders: [String: [FileEntry]] = [
        "/home": [file("/home/Brochure", dir: true), file("/home/Website", dir: true), file("/home/index.txt", size: 400), file("/home/.old", dir: true)],
        "/home/.old": [file("/home/.old/index.html")],
        "/home/Brochure": [file("/home/Brochure/index", dir: true), file("/home/Brochure/print", dir: true)],
        "/home/Brochure/index": [file("/home/Brochure/index/a.txt")],
        "/home/Brochure/print": [file("/home/Brochure/print/index-of-photographs-for-the-spring-edition.pdf", size: 2_400_000)],
        "/home/Website": [file("/home/Website/index.html", size: 8_200), file("/home/Website/shop", dir: true), file("/home/Website/style.css")],
        "/home/Website/shop": [file("/home/Website/shop/Index.html", size: 12_400), file("/home/Website/shop/archive", dir: true)],
        "/home/Website/shop/archive": [file("/home/Website/shop/archive/old-index.html", size: 9_100)],
    ]

    private func opened() async throws -> (TestApp, WindowModel, PaneModel, FakeConnection) {
        let studio = server("Studio"), t = TestApp(sites: [studio])
        t.connector.make = { FakeConnection($0, Self.folders) }
        let w = WindowModel(app: t.app)
        w.browser.connect(to: studio, secret: "pw")
        await eventually("both sides") { w.browser.local?.loading == false && w.browser.remote?.loading == false }
        let pane = try #require(w.browser.remote)
        pane.showHidden = false
        return (t, w, pane, try #require(t.connector.last("Studio")))
    }

    private func searched(_ pane: PaneModel, _ text: String = "index") async {
        pane.filter = text
        pane.searchesSubfolders = true
        await eventually("searched") { pane.search?.isRunning == false }
    }

    @Test func findsWhatTheFilterWouldInEveryFolder() async throws {
        let (_, _, pane, server) = try await opened()
        pane.filter = "index"
        #expect(pane.entries.map(\.path) == ["/home/index.txt"] && pane.search == nil, "the filter works as before")
        pane.searchesSubfolders = true
        await eventually("searched") { pane.search?.isRunning == false }
        let search = try #require(pane.search)
        #expect(pane.entries.first?.path == "/home/Brochure/index" && Set(pane.entries.map(\.path)).count == 6)
        #expect(pane.entries.contains { $0.name == "Index.html" } && !pane.entries.contains { $0.path.contains(".old") })
        #expect(search.count == "6 found in 7 folders" && search.gap == nil)
        #expect(pane.entries.first { $0.name == "old-index.html" }.map(search.place) == "Website/shop/archive")
        #expect(pane.entries.first { $0.name == "index.txt" }.map(search.place) == "home")
        #expect(SubfolderSearch(in: "/", for: "a").place(of: file("/a/b")) == "a" && SubfolderSearch(in: "/", for: "a").place(of: file("/b")) == "/")
        pane.showHidden = true
        await eventually("hidden ones too") { pane.entries.contains { $0.path == "/home/.old/index.html" } }
        pane.searchesSubfolders = false
        #expect(pane.entries.map(\.path) == ["/home/index.txt"] && pane.search == nil)
        #expect(server.calls.filter { $0.hasPrefix("search") } == ["search /home", "search /home hidden"])
    }

    @Test func resultsComeAsTheyAreFoundAndCanBeStopped() async throws {
        let (_, _, pane, server) = try await opened()
        server.searchDelay = .milliseconds(120)
        pane.filter = "index"
        pane.searchesSubfolders = true
        await eventually("the first ones") { !pane.entries.isEmpty }
        let search = try #require(pane.search)
        #expect(search.isRunning && search.progress.hasPrefix("Searching “home”: 1 found in 1 folder"))
        pane.stopSearch()
        #expect(search.progress == "Stopping…")
        await eventually("stopped") { !search.isRunning }
        #expect(search.gap == "Stopped, so there may be more." && pane.search === search && !pane.entries.isEmpty && search.folders < 7)
    }

    @Test func typingWaitsAndNeverSearchesTwiceAtOnce() async throws {
        let (_, _, pane, server) = try await opened()
        server.searchDelay = .milliseconds(30)
        pane.filter = "i"
        pane.searchesSubfolders = true
        await eventually("under way") { server.searches == 1 }
        for text in ["in", "ind", "inde", "old-index"] { pane.filter = text }
        await eventually("the last text", within: 10) { pane.search?.text == "old-index" && pane.search?.isRunning == false }
        #expect(pane.entries.map(\.name) == ["old-index.html"])
        #expect(server.mostSearches == 1 && server.calls.filter { $0.hasPrefix("search") }.count == 2)
        pane.filter = ""
        #expect(pane.search == nil && pane.entries.count == 3)
    }

    @Test func saysWhatIsMissing() async throws {
        let (_, w, pane, server) = try await opened()
        server.closed = ["/home/Website"]
        await searched(pane)
        #expect(pane.search?.gap == "1 folder couldn’t be read. Cannot open /home/Website: permission denied." && pane.entries.count == 3)
        func gap(_ left: SubfolderSearch.Left?, _ unread: UInt64 = 0, folders: UInt64 = 10_000) -> String? {
            SubfolderSearch(in: "/a", for: "x", results: [file("/a/x")], folders: folders, ending: .finished(unread: unread, reason: "No.", left: left)).gap
        }
        #expect(gap(.tooManyFolders)?.hasSuffix("folders, so there may be more. Search from a folder further in.") == true)
        #expect(gap(.tooManyResults)?.hasPrefix("These are the first 1.") == true)
        #expect(gap(.stopped, 2) == "Stopped, so there may be more. 2 folders couldn’t be read. No.")
        // Without a connection the pane says so, and what was found stays.
        server.searchError = .Connection(message: "The server hung up.")
        pane.reload()
        await eventually("lost") { w.browser.lost != nil }
        #expect(pane.search?.gap == "The search ended early, so there may be more. The server hung up." && !pane.entries.isEmpty)
    }

    @Test func resultsOpenRevealAndDownload() async throws {
        let (t, w, pane, _) = try await opened()
        await searched(pane)
        let shop = try #require(pane.entries.first { $0.name == "Index.html" })
        w.browser.download([shop])
        #expect(t.queue.calls.last?.contains("download") == true, "\(t.queue.calls)")
        let count = t.queue.calls.count
        w.browser.downloadToMac([file("/a/x"), file("/b/x")], folder: "/home")
        #expect(t.queue.calls.count == count && t.app.toasts.all.last?.detail.hasPrefix("Two of them are called “x”.") == true)

        pane.reveal(shop)
        await eventually("in its folder") { pane.path == "/home/Website/shop" && !pane.loading }
        #expect(pane.selectedEntries.map(\.path) == [shop.path] && pane.search == nil && pane.filter.isEmpty && !pane.searchesSubfolders)
        pane.goBack()
        await eventually("back") { !pane.loading }
        await searched(pane)
        pane.open(try #require(pane.entries.first { $0.isDir }))
        await eventually("opened") { pane.path == "/home/Brochure/index" && !pane.loading }
        #expect(pane.entries.map(\.name) == ["a.txt"], "the filter doesn't hide what is in it")
    }

    @Test func changedResultsStayRight() async throws {
        let (_, _, pane, server) = try await opened()
        await searched(pane)
        await pane.delete(pane.entries.filter { $0.name == "index.html" || $0.isDir })
        #expect(pane.entries.count == 4 && pane.search != nil)
        #expect(server.calls.filter { $0.hasPrefix("search") }.count == 1, "no second search for that")
        pane.reload()
        await eventually("again") { server.calls.filter { $0.hasPrefix("search") }.count == 2 && pane.search?.isRunning == false }
    }

    @Test func aRealSearchOnThisMac() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hop-search-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        // Typed and stored in different ways, as Finder and servers do.
        try Data().write(to: root.appendingPathComponent("a/b/Cafe\u{301}.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("a/café link"), withDestinationURL: root)
        let mac = try await Hop.connect(site: .thisMac, secret: nil, verifier: HostKeyBridge { _ in false })
        let search = SubfolderSearch(in: root.path, for: "caf\u{e9}")
        #expect(await search.run(on: mac, hidden: false) { _ in } == nil)
        #expect(Set(search.results.map { search.place(of: $0) }) == ["a", "a/b"] && search.gap == nil && search.folders == 3)
    }

    @Test func pictures() async throws {
        let studio = server("Studio"), t = TestApp(sites: [studio])
        t.connector.make = { FakeConnection($0, ["/home": [file("/home/Brochure", dir: true), file("/home/Website", dir: true), file("/home/index.txt", size: 400)]]) }
        let w = WindowModel(app: t.app)
        w.browser.connect(to: studio, secret: "pw")
        await eventually("both sides") { w.browser.local?.loading == false && w.browser.remote?.loading == false }
        t.app.toasts.dismissAll()
        let pane = try #require(w.browser.remote)
        func draw(_ name: String, _ search: SubfolderSearch?, _ size: CGSize = CGSize(width: 1376, height: 700)) async throws {
            pane.filter = "index"
            pane.searchesSubfolders = search != nil
            pane.search = search
            pane.sortOrder = pane.sortOrder
            try await ScreenTests.draw(name, MainWindow(window: w).environment(w), t, width: size.width, height: size.height)
        }
        try await draw("search-this-folder", nil)
        try await draw("search-running", SubfolderSearch(in: "/home", for: "index", results: Array(Self.found.prefix(4)), folders: 38))
        try await draw("search-finished", SubfolderSearch(in: "/home", for: "index", results: Self.found, folders: 124, ending: .finished(unread: 0, reason: nil, left: nil)))
        try await draw("search-gaps", SubfolderSearch(in: "/home", for: "index", results: Self.found, folders: 124,
                                                      ending: .finished(unread: 3, reason: "Cannot open /home/private: permission denied.", left: .stopped)))
        try await draw("search-nothing", SubfolderSearch(in: "/home", for: "index", folders: 124, ending: .finished(unread: 0, reason: nil, left: nil)))
        try await draw("search-narrow", SubfolderSearch(in: "/home", for: "index", results: Self.found, folders: 10_000,
                                                        ending: .finished(unread: 0, reason: nil, left: .tooManyFolders)), CGSize(width: 900, height: 600))
        w.browser.disconnect()
    }
}
