import Foundation
import Testing
@testable import Hop

/// The app as the user has it, on the real engine and real servers on this Mac: from the window down,
/// without the clicks. Needs HOP_TEST_PYTHON, which `scripts/test.sh app` sets.
@MainActor
@Suite("Start to finish, real servers", .serialized, .enabled(if: ProcessInfo.processInfo.environment["HOP_TEST_PYTHON"] != nil))
struct WholeAppTests {
    /// Moves and copies files for real, but opens nothing and has a Trash of its own.
    final class TrialWorkspace: Workspace {
        let mac = MacWorkspace(), trashFolder: URL
        var opened: [String] = [], shown: [String]?
        private var closed: (@MainActor () -> Void)?
        init(trash: URL) { trashFolder = trash }

        func apps(for path: String) -> [AppChoice] { [] }
        func trustedKeysFile() -> String? { nil }
        func open(_ path: String) { opened.append(path) }
        func open(_ path: String, with app: URL) { opened.append(path) }
        func reveal(_ paths: [String]) {}
        func preview(_ paths: [String], closed: @escaping @MainActor () -> Void) { (shown, self.closed) = (paths, closed) }
        func closePreview() { shown = nil; closed?() }
        func trash(_ path: String) throws -> String? {
            let to = trashFolder.appendingPathComponent(FilePath.leaf(of: path)).path
            try FileManager.default.moveItem(atPath: path, toPath: to)
            return to
        }
        func place(_ paths: [String], in folder: String, moving: Bool) async throws -> Bool { try await mac.place(paths, in: folder, moving: moving) }
        func move(_ path: String, to target: String) async throws { try await mac.move(path, to: target) }
        func hasFolderAccess() async -> Bool? { nil }
        func openFolderAccess() {}
        func closePanels() {}
        func copy(_ text: String) {}
        func makeOpeningFolder() -> String { mac.makeOpeningFolder() }
        func makeReadOnly(_ path: String) { mac.makeReadOnly(path) }
        func discardCopy(_ path: String) { mac.discardCopy(path) }
    }

    /// The same wiring as `AppModel.live`, with the user's own things pretended.
    static func app(_ sites: [Site], _ workspace: TrialWorkspace) -> AppModel {
        let preferences = FakePreferences(), prompts = Prompts(), toasts = Toasts(), bridge = TransferBridge(), notifier = FakeNotifier()
        let store = FakeServers(), secrets = FakeSecrets()
        store.saved = sites
        for site in sites { secrets.kept[site.id] = "hop-test-pw" }
        let transfers = TransferCenter(queue: TransferQueue(observer: bridge, maxConcurrent: 4), toasts: toasts, notifier: notifier, workspace: workspace)
        let servers = ServerLibrary(store: store, secrets: secrets)
        let copies = MacOpenedCopies(folder: workspace.trashFolder.deletingLastPathComponent().appendingPathComponent("Opened"))
        let opened = OpenedFiles(copies: copies, transfers: transfers, servers: servers, workspace: workspace, preferences: preferences, toasts: toasts, notifier: notifier)
        bridge.update = { [weak transfers] in transfers?.apply($0) }
        bridge.saved = { [weak transfers] in transfers?.saved($0, as: $1) }
        bridge.ask = { conflict, answer in prompts.ask(about: conflict, host: "", answer: answer) }
        return AppModel(servers: servers, transfers: transfers, opened: opened, keys: KeyLibrary(store: FakeKeys()), rules: RuleLibrary(store: FakeRules()),
                        tags: TagLibrary(files: FakeTags()), log: FakeLog(), prompts: prompts, toasts: toasts, preferences: preferences, workspace: workspace,
                        clipboard: FakeClipboard(), connector: EngineConnector(verifier: HostKeyBridge { _ in true }), network: FakeNetwork(),
                        lock: AppLock(store: FakePasscode(), fingerprint: FakeFingerprint(), presence: FakePresence(), preferences: preferences),
                        savedData: FakeData(), installation: FakeInstallation())
    }

    @Test(.timeLimit(.minutes(3)), arguments: ["sftp", "ftp", "dav"])
    func everythingNewWorks(on name: String) async throws {
        let files = FileManager.default, servers = try RealServerTests.Servers()
        let mac = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("hop-whole-\(UUID().uuidString)")
        defer { try? files.removeItem(at: mac) }
        let here = mac.appendingPathComponent("Work"), trash = mac.appendingPathComponent("Trash"), there = servers.dir.appendingPathComponent(name)
        for folder in [here, trash, there.appendingPathComponent("www/shop/archive"), there.appendingPathComponent("drafts")] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
        func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
        func exists(_ url: URL) -> Bool { files.fileExists(atPath: url.path) }
        try write("hello", there.appendingPathComponent("www/index.html"))
        try write("old", there.appendingPathComponent("www/shop/archive/old-index.html"))
        try write("#!/bin/sh", there.appendingPathComponent("www/deploy.sh"))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: there.appendingPathComponent("www/deploy.sh").path)
        try write("a note", here.appendingPathComponent("note.txt"))

        // Connect.
        var site = server(name, protocol: ["sftp": .sftp, "ftp": .ftp, "dav": .webDav][name]!, port: try #require(servers.ports[name]))
        (site.host, site.username, site.remotePath) = ("127.0.0.1", "tester", name == "dav" ? "/dav" : "")
        let workspace = TrialWorkspace(trash: trash), app = Self.app([site], workspace), window = WindowModel(app: app)
        app.opened.start()
        await eventually("this Mac") { window.browser.local?.loading == false }
        window.openServer(site)
        await eventually("connected", within: 20) { window.browser.remote?.loading == false }
        let b = window.browser, local = try #require(b.local), remote = try #require(b.remote), home = remote.path
        func go(_ pane: PaneModel, _ path: String) async {
            pane.navigate(to: path)
            await eventually("\(path) opens", within: 20) { !pane.loading && pane.path == path }
            #expect(pane.error == nil)
        }
        func item(_ name: String, in pane: PaneModel) async throws -> FileEntry {
            pane.refresh()
            await eventually("\(name) shows", within: 20) { pane.entries.contains { $0.name == name } }
            return try #require(pane.entries.first { $0.name == name })
        }
        let www = FilePath.joined(home, "www"), onServer = there.appendingPathComponent("www")
        await go(local, here.path)
        await go(remote, www)

        // Open, edit and save: twice, as each save counts.
        b.openRemote(try await item("index.html", in: remote))
        await eventually("the copy opens", within: 20) { workspace.opened.count == 1 }
        let copy = URL(fileURLWithPath: try #require(workspace.opened.first))
        #expect(read(copy) == "hello")
        for text in ["edited once", "edited twice, and longer"] {
            try write(text, copy)
            await eventually("“\(text)” is uploaded", within: 20) { read(onServer.appendingPathComponent("index.html")) == text && !app.opened.isUploading }
        }

        // New File, undone while empty.
        await remote.createFile(named: "robots.txt")
        #expect(exists(onServer.appendingPathComponent("robots.txt")) && b.undo.next?.name == "New File")
        await b.undoLast()
        #expect(!exists(onServer.appendingPathComponent("robots.txt")))

        // Rename and undo.
        await remote.rename(try await item("deploy.sh", in: remote), to: "publish.sh")
        #expect(exists(onServer.appendingPathComponent("publish.sh")))
        await b.undoLast()
        #expect(exists(onServer.appendingPathComponent("deploy.sh")) && !exists(onServer.appendingPathComponent("publish.sh")))

        // Move within the server and undo.
        await remote.move([try await item("deploy.sh", in: remote)], into: FilePath.joined(home, "drafts"))
        #expect(exists(there.appendingPathComponent("drafts/deploy.sh")))
        await b.undoLast()
        #expect(exists(onServer.appendingPathComponent("deploy.sh")) && !exists(there.appendingPathComponent("drafts/deploy.sh")))

        // Duplicate a folder.
        await remote.duplicate([try await item("shop", in: remote)])
        await eventually("the duplicate", within: 30) { read(onServer.appendingPathComponent("shop 2/archive/old-index.html")) == "old" && app.transfers.active.isEmpty }
        #expect(!exists(onServer.appendingPathComponent("shop 2 (unfinished)")))

        // Copy and paste: up, within the server and down, and then a move up.
        b.copy([try await item("note.txt", in: local)], on: .local)
        await b.paste(on: .remote)
        await eventually("pasted on the server", within: 20) { read(onServer.appendingPathComponent("note.txt")) == "a note" && app.transfers.active.isEmpty }
        b.copy([try await item("note.txt", in: remote)], on: .remote)
        await b.paste(on: .remote)
        await eventually("pasted beside itself", within: 20) { read(onServer.appendingPathComponent("note 2.txt")) == "a note" && app.transfers.active.isEmpty }
        b.copy([try await item("shop", in: remote)], on: .remote)
        await b.paste(on: .local)
        await eventually("pasted here", within: 20) { read(here.appendingPathComponent("shop/archive/old-index.html")) == "old" && app.transfers.active.isEmpty }
        try write("moving", here.appendingPathComponent("moved.txt"))
        b.copy([try await item("moved.txt", in: local)], on: .local)
        await b.paste(on: .remote, moving: true)
        await eventually("moved up", within: 20) { read(onServer.appendingPathComponent("moved.txt")) == "moving" && !exists(here.appendingPathComponent("moved.txt")) }
        #expect(read(trash.appendingPathComponent("moved.txt")) == "moving")

        // Move to the Trash and undo.
        await local.delete([try await item("note.txt", in: local)])
        #expect(!exists(here.appendingPathComponent("note.txt")))
        await b.undoLast()
        #expect(read(here.appendingPathComponent("note.txt")) == "a note")

        // Permissions inside a folder. WebDAV has none.
        if name != "dav" {
            await go(remote, home)
            await remote.setPermissions([try await item("www", in: remote)], mode: 0o750, filesInside: FilePermissions(besideFolders: 0o640))
            func mode(_ path: String) -> Int? { (try? files.attributesOfItem(atPath: there.appendingPathComponent(path).path))?[.posixPermissions] as? Int }
            #expect(mode("www/shop/archive") == 0o750 && mode("www/shop/archive/old-index.html") == 0o640)
            #expect(mode("www/deploy.sh") == 0o751, "stays runnable")
            await go(remote, www)
        }

        // Quick Look downloads a copy of its own and leaves the server alone.
        remote.selection = [try await item("index.html", in: remote).id]
        app.previews.toggle(in: remote)
        await eventually("Quick Look", within: 20) { workspace.shown?.count == 1 }
        #expect(workspace.shown?.first.flatMap { read(URL(fileURLWithPath: $0)) } == "edited twice, and longer")
        app.previews.closeAndClear()
        #expect(workspace.shown == nil)

        // Search the subfolders.
        remote.filter = "index"
        remote.searchesSubfolders = true
        await eventually("the search ends", within: 20) { remote.search?.isRunning == false }
        let found = try #require(remote.search)
        #expect(Set(found.results.map { found.place(of: $0) + "/" + $0.name }) == ["www/index.html", "shop/archive/old-index.html", "shop 2/archive/old-index.html"])
        #expect(found.gap == nil)
        remote.leaveSearch()

        // A favorite, opened in a window that isn't connected yet.
        remote.toggleFavorite(FilePath.joined(www, "shop"))
        let favorite = try #require(app.servers.favorites.first), second = WindowModel(app: app)
        await eventually("this Mac again") { second.browser.local?.loading == false }
        second.openFavorite(favorite)
        await eventually("the favorite opens", within: 20) { second.browser.remote?.path == favorite.path && second.browser.remote?.loading == false }
        #expect(second.browser.remote?.entries.map(\.name) == ["archive"])

        second.browser.dispose()
        b.dispose()
        await app.transfers.shutDown()
    }
}
