import Foundation
import Testing
@testable import Hop

@MainActor
@Suite("Servers")
struct ServerLibraryTests {
    @Test func savesDeletesAndGroups() {
        let t = TestApp(sites: [server("a", folder: "Work"), server("b")])
        let lib = t.app.servers
        lib.addFolder(" Empty "); lib.addFolder("Work"); lib.addFolder("  ")
        #expect(lib.folders == ["Work", "Empty"] && t.store.data.folders == ["Empty"])
        lib.move(server("b"), toFolder: "Empty")
        #expect(lib.sites(in: "Empty").map(\.id) == ["b"] && t.store.saved.map(\.folder) == ["Work", "Empty"])
        lib.save(server("c"), secret: "pw")
        lib.save(server("c"), secret: "")
        #expect(lib.secret(for: server("c")) == "pw", "an empty field keeps the saved password")
        lib.delete(server("c"))
        #expect(t.secrets.kept.isEmpty && lib.site(id: "c") == nil && t.store.saved.count == 2)
    }

    @Test func movingBetweenFoldersKeepsEditsAndSurvivesReopening() {
        let original = server("Studio")
        let t = TestApp(sites: [original]), library = t.app.servers
        library.addFolder("Projects")
        var edited = original
        edited.name = "New name"
        library.save(edited, secret: "pw")
        #expect(library.move(original, toFolder: "Projects") == .saved)
        let reopened = ServerLibrary(store: t.store, secrets: t.secrets)
        edited.folder = "Projects"
        #expect(reopened.sites(in: "Projects") == [edited])
        #expect(reopened.secret(for: edited) == "pw")
        t.store.error = .Local(message: "disk full")
        #expect(reopened.move(original, toFolder: "") == .failed("disk full"))
        #expect(reopened.sites(in: "Projects") == [edited])
        t.store.error = nil
        #expect(reopened.move(original, toFolder: "") == .saved)
        #expect(reopened.sites(in: "").first?.name == edited.name)
        #expect(reopened.folders == ["Projects"])
    }

    @Test func creatingServerInFolderDoesNotChangeLaterConnections() {
        let t = TestApp(), window = WindowModel(app: t.app)
        window.openConnect(in: "Work")
        #expect(window.connectFolder == "Work" && window.connectSiteID == nil)
        window.openConnect()
        #expect(window.connectFolder.isEmpty)
    }

    @Test func pinnedServerAlsoAppearsInsideItsFolder() {
        let site = server("Server 1", folder: "Folder 1")
        let t = TestApp(sites: [site]), library = t.app.servers
        library.togglePin(site.id)
        #expect(library.pinnedServers == [site])
        library.togglePin(site.id)
        #expect(library.pinnedServers.isEmpty)
        #expect(library.sites(in: site.folder) == [site])
    }

    @Test func pinsFollowFolderRenamesAndServerMoves() {
        let t = TestApp(sites: [server("Work", folder: "Work"), server("B", folder: "Work")])
        let lib = t.app.servers
        lib.addFolder("Empty")
        t.secrets.kept["Work"] = "pw"
        #expect(lib.togglePin("Work") == .saved)
        #expect(lib.renameFolder("Work", to: "  Clients  ") == .saved)
        #expect(lib.renameFolder("Empty", to: "Archive") == .saved)
        let reopened = ServerLibrary(store: t.store, secrets: t.secrets)
        #expect(reopened.pins == ["Work"])
        #expect(reopened.sites(in: "Clients").map(\.id) == ["Work", "B"])
        #expect(reopened.folders == ["Clients", "Archive"])
        #expect(t.secrets.kept["Work"] == "pw")
        reopened.move(server("Work"), toFolder: "Archive")
        #expect(reopened.pins == ["Work"])
        reopened.delete(server("Work"))
        #expect(t.store.data.pins.isEmpty)
        #expect(reopened.sites(in: "Clients").map(\.id) == ["B"])
    }

    @Test func deletingAFolderKeepsItsServersInItsPlace() {
        let t = TestApp(sites: [server("a"), server("b", folder: "Work"), server("c", folder: "Work"), server("d")])
        let lib = t.app.servers
        t.secrets.kept["b"] = "pw"
        lib.addFolder("Empty")
        #expect(lib.togglePin("b") == .saved)
        #expect(lib.place(.folder("Work"), relativeTo: .server("a"), at: .after) == .saved)

        t.store.sidebarError = .Local(message: "disk full")
        #expect(lib.deleteFolder("Work") == .failed("disk full"))
        #expect(lib.sites(in: "Work").map(\.id) == ["b", "c"] && t.store.saved == lib.sites)
        t.store.sidebarError = nil

        #expect(lib.deleteFolder("Work") == .saved)
        #expect(lib.lastRename == ServerLibrary.FolderRename(from: "Work", to: ""), "an open form forgets the folder too")
        #expect(lib.deleteFolder("Empty") == .saved)
        #expect(lib.deleteFolder("Empty") != .saved)
        let reopened = ServerLibrary(store: t.store, secrets: t.secrets)
        #expect(reopened.rootItems == ["a", "b", "c", "d"].map(ServerItem.server) && reopened.folders.isEmpty)
        #expect(reopened.pins == ["b"] && t.secrets.kept["b"] == "pw")
    }

    @Test func renameRejectsCollisionsAndRollsBackFailedWrites() {
        let site = server("Studio", folder: "Work")
        let t = TestApp(sites: [site]), lib = t.app.servers
        lib.addFolder("Other")
        lib.togglePin(site.id)
        for badName in ["", "  ", " Other "] {
            #expect(lib.renameFolder("Work", to: badName) != .saved)
        }
        t.store.sidebarError = .Local(message: "disk full")
        #expect(lib.renameFolder("Work", to: "New") == .failed("disk full"))
        #expect(lib.sites == [site] && t.store.saved == [site])
        #expect(lib.pins == [site.id] && t.store.data.pins == lib.pins)
        #expect(lib.togglePin(site.id) == .failed("disk full"))
        #expect(lib.pins == [site.id])
    }

    @Test func sidebarOrderPersistsAcrossMovesAndRenames() {
        let t = TestApp(sites: [server("a"), server("b"), server("c", folder: "Work"), server("d", folder: "Work")])
        let lib = t.app.servers
        lib.addFolder("Clients")
        lib.togglePin("a")
        lib.togglePin("d")
        #expect(lib.place(.folder("Clients"), relativeTo: .folder("Work"), at: .before) == .saved)
        #expect(lib.place(.server("a"), relativeTo: .folder("Clients"), at: .after) == .saved)
        #expect(lib.rootItems == [.server("b"), .folder("Clients"), .server("a"), .folder("Work")])
        #expect(lib.place(.server("d"), relativeTo: .server("c"), at: .before) == .saved)
        #expect(lib.place(.server("b"), relativeTo: .server("d"), at: .after) == .saved)
        #expect(lib.sites(in: "Work").map(\.id) == ["d", "b", "c"])
        #expect(lib.place(.server("b"), relativeTo: .folder("Clients"), at: .inside) == .saved)
        #expect(lib.place(.server("c"), relativeTo: .folder("Work"), at: .after) == .saved)
        #expect(lib.place(.server("a"), relativeTo: .server("d"), at: .after, pinned: true) == .saved)
        #expect(lib.renameFolder("Clients", to: "Team") == .saved)
        let reopened = ServerLibrary(store: t.store, secrets: t.secrets)
        #expect(reopened.rootItems == [.folder("Team"), .server("a"), .folder("Work"), .server("c")])
        #expect(reopened.sites(in: "Work").map(\.id) == ["d"])
        #expect(reopened.sites(in: "Team").map(\.id) == ["b"])
        #expect(reopened.pins == ["d", "a"])
        reopened.save(server("new"), secret: nil)
        #expect(reopened.rootItems.last == .server("new"))
    }

    @Test func failedDropsDoNotMoveOrLoseServers() {
        let sites = [server("a"), server("b", folder: "Project")]
        let t = TestApp(sites: sites), lib = t.app.servers
        let order = lib.rootItems
        #expect(lib.place(.server("missing"), relativeTo: .server("b"), at: .before) != .saved)
        #expect(lib.place(.folder("Project"), relativeTo: .server("b"), at: .inside) != .saved)
        t.store.sidebarError = .Local(message: "disk full")
        #expect(lib.place(.server("a"), relativeTo: .folder("Project"), at: .inside) == .failed("disk full"))
        #expect(lib.sites == sites && t.store.saved == sites && lib.rootItems == order)
    }

    @Test func exportAndImport() throws {
        var mine = server("a"); mine.name = "Mine"
        let t = TestApp(sites: [mine])
        try t.app.servers.export(to: "/x.json")
        #expect(t.store.files["/x.json"] == [mine])
        t.store.files["/y.json"] = [server("a"), server("b")]
        try t.app.servers.importServers(from: "/y.json")
        #expect(t.app.servers.sites.map(\.name) == ["Mine", "b"], "what's here already is kept as it is")
        #expect(t.store.saved == t.app.servers.sites)
        #expect(throws: HopError.self) { try t.app.servers.importServers(from: "/no.json") }
        #expect(t.store.saved.count == 2, "a bad file changes nothing")
    }

    @Test func aFailedSaveIsShown() {
        let t = TestApp()
        t.store.error = .Local(message: "disk full")
        let lib = t.app.servers
        #expect(lib.save(server("a"), secret: "pw") == .failed("disk full"))
        #expect(lib.loadError == "disk full")
        #expect(lib.sites.isEmpty && t.secrets.kept.isEmpty)
        t.store.error = nil
        #expect(lib.save(server("a"), secret: nil) == .saved)
        #expect(lib.loadError == nil && t.store.saved == [server("a")])
    }

    @Test func retryAfterKeychainFailureUpdatesTheSameServer() {
        let t = TestApp()
        t.secrets.saveError = .Local(message: "Unavailable")
        let lib = t.app.servers
        #expect(lib.save(server("a"), secret: "pw") == .credentialFailed)
        #expect(t.store.saved == [server("a")] && t.secrets.kept.isEmpty)
        t.secrets.saveError = nil
        var edited = server("a")
        edited.name = "Studio"
        #expect(lib.save(edited, secret: "pw") == .saved)
        #expect(t.store.saved == [edited] && lib.secret(for: edited) == "pw")
    }
}

@MainActor
@Suite("Transfers")
struct TransferCenterTests {
    @Test func followsATransfer() {
        let t = TestApp(), c = t.app.transfers
        c.apply(transfer(1, .queued)); c.apply(transfer(1, .running, file: "a")); c.apply(transfer(1, .running, file: "b"))
        c.apply(transfer(1, .running, file: "b")); c.apply(transfer(2, .paused))
        #expect(c.active.count == 2 && c.finishedFiles[1] == ["a"] && !c.allPaused && c.completed == 0)
        c.apply(transfer(1, .done, file: "b"))
        c.apply(transfer(1, .done, file: "b"))
        #expect(c.finishedFiles[1] == ["a", "b"] && c.completed == 1 && c.allPaused)
        #expect(t.app.toasts.all.map(\.title) == ["Upload complete"] && t.notifier.said == ["Upload complete"])
        #expect(c.host(of: 1) == "h.test" && c.host(of: 9) == "")
    }

    @Test func retryAndClear() {
        let t = TestApp(), c = t.app.transfers
        for u in [transfer(1, .failed(message: "no")), transfer(2, .cancelled), transfer(3, .done), transfer(4, .running)] { c.apply(u) }
        c.retryAllFailed()
        #expect(t.queue.calls.suffix(2) == ["retry 1", "retry 2"] && c.all.map(\.id) == [3, 4])
        c.remove(transfer(4, .running))
        c.clearFinished()
        #expect(c.all.map(\.id) == [4] && t.queue.calls.last == "forget 3")
        t.queue.canRetry = false
        c.apply(transfer(5, .failed(message: "no")))
        c.retry(c.all[1])
        #expect(c.all.count == 2, "stays listed when it can't be retried")
        c.togglePause(transfer(4, .running)); c.togglePause(transfer(4, .paused))
        #expect(t.queue.calls.suffix(2) == ["pause 4", "resume 4"])
    }

    @Test func opensADownloadOnceItArrives() {
        let t = TestApp(), c = t.app.transfers
        t.app.opened.open(file("/srv/a.txt"), from: server("s"), secret: nil)
        c.apply(transfer(1, .running, .download)); c.apply(transfer(1, .failed(message: "no"), .download))
        #expect(t.workspace.calls.isEmpty)
        t.app.opened.open(file("/srv/a.txt"), from: server("s"), secret: nil)
        c.apply(transfer(2, .running, .download)); c.apply(transfer(2, .done, .download))
        #expect(t.workspace.calls == ["open /opened/a.txt"])
    }

    /// Retry on a file that was to be opened still opens it.
    @Test func retryStillOpens() {
        let t = TestApp(), c = t.app.transfers
        t.app.opened.open(file("/srv/a.txt"), from: server("s"), secret: nil)
        c.apply(transfer(1, .running, .download)); c.apply(transfer(1, .failed(message: "no"), .download))
        c.retry(c.all[0])
        c.apply(transfer(102, .running, .download)); c.apply(transfer(102, .done, .download))
        #expect(t.workspace.calls == ["open /opened/a.txt"])
    }

    @Test func emptySyncDoesNothing() {
        let t = TestApp()
        t.app.transfers.sync(SyncPlan(localRoot: "/a/web", remoteRoot: "/", items: [], unchanged: 1), on: server("s"), secret: nil)
        #expect(!t.queue.calls.contains { $0.hasPrefix("Sync") })
    }

    @Test func settingsReachTheEngine() {
        let t = TestApp(sites: [server("a")])
        #expect(t.queue.calls == ["max 4"] && t.connector.settings == ["30 true"])
        t.preferences.transfers.maxConcurrent = 2
        t.app.saveRules([Rule(patterns: ["*.sql"], action: .neverUpload, siteID: "a")])
        #expect(t.queue.calls.last == "max 2" && t.rules.kept.count == 1)
        #expect(t.queue.options["a"]?.skip == [".DS_Store", "*.sql"] && t.queue.options[""]?.skip == [".DS_Store"])
        #expect(t.app.syncSkip(for: server("a")) == [".DS_Store", "*.sql"])
    }
}

@MainActor
@Suite("Panes")
struct PaneTests {
    let t = TestApp()
    func pane(_ folders: [String: [FileEntry]], on site: Site = server("s")) async -> (PaneModel, FakeConnection) {
        let c = FakeConnection(site, folders)
        let p = PaneModel(app: t.app, connection: c)
        p.refresh()
        await eventually("listed") { !p.loading }
        return (p, c)
    }

    @Test func sortsFiltersAndHides() async {
        let (p, _) = await pane(["/home": [file("/home/b10"), file("/home/B2"), file("/home/.x"), file("/home/z", dir: true)]])
        #expect(p.entries.map(\.name) == ["z", "B2", "b10"], "folders first, numbers in order")
        p.showHidden = true
        #expect(p.entries.count == 4)
        p.filter = "B"
        #expect(p.entries.map(\.name) == ["B2", "b10"])
    }

    @Test func backForwardUp() async {
        let (p, _) = await pane(["/home": [], "/home/a": [], "/": []])
        #expect(!p.canGoBack)
        p.navigate(to: "/home/a"); p.goUp(); p.goBack()
        #expect(p.path == "/home/a" && p.canGoBack && p.canGoForward)
        p.goForward(); #expect(p.path == "/home")
        p.goBack(); p.navigate(to: "/"); #expect(!p.canGoForward && !p.canGoUp)
    }

    @Test func aSlowOldFolderNeverShowsUnderANewOne() async {
        let (p, _) = await pane(["/home": [file("/home/old")], "/new": [file("/new/x")]])
        p.navigate(to: "/home"); p.navigate(to: "/new")
        await eventually("listed") { !p.loading }
        #expect(p.entries.map(\.path) == ["/new/x"])
    }

    @Test func fileCommands() async {
        let (p, c) = await pane(["/home": [file("/home/a"), file("/home/b")]])
        await p.createFolder(named: "n")
        #expect(p.selection == ["/home/n"])
        await p.createFile(named: "f.txt")
        #expect(p.selection == ["/home/f.txt"])
        await p.rename(p.entries[0], to: "a"); await p.rename(p.entries[0], to: "")
        #expect(!c.calls.contains { $0.hasPrefix("rename") }, "nothing to do")
        await p.renameMany([(file("/home/a"), "x"), (file("/home/b"), "b")])
        await p.setPermissions([file("/home/a")], mode: 0o600)
        await p.duplicate([file("/home/a")])
        await p.delete([file("/home/a")])
        #expect(c.calls.filter { !$0.hasPrefix("list") } == ["mkdir n", "touch f.txt", "rename a x", "chmod a 600", "duplicate a", #"delete ["/home/a"]"#])
        #expect(p.error == nil)
    }

    @Test func filesOnThisMacGoToTheBin() async {
        let (p, c) = await pane(["/home": []], on: .thisMac)
        await p.delete([file("/home/a")])
        #expect(t.workspace.calls == [#"trash ["/home/a"]"#] && !c.calls.contains { $0.hasPrefix("delete") })
    }

    @Test func saysWhenTheConnectionIsLost() async {
        let (p, c) = await pane(["/home": []])
        var lost = 0
        p.onConnectionLost = { lost += 1 }
        c.error = .Remote(message: "denied")
        await p.createFolder(named: "x")
        #expect(lost == 0 && p.error == "denied")
        await eventually("listed") { !p.loading }
        c.error = .Connection(message: "gone")
        await p.delete([file("/home/a")])
        #expect(lost >= 1)
    }
}

@MainActor
@Suite("Tabs and connections")
struct BrowserTests {
    @Test func connectsAndTransfers() async {
        let t = TestApp(sites: [server("s")])
        t.connector.make = { FakeConnection($0, ["/home": [file("/home/a"), file("/home/b")]]) }
        let b = await t.browser(on: server("s"))
        #expect(b.title == "s" && b.activeSide == .remote && b.connectingTo == nil)
        b.remote?.selection = ["/home/b"]
        b.transferSelection()
        b.activeSide = .local
        b.local?.selection = ["/home/a"]
        b.transferSelection()
        b.upload(paths: [])
        #expect(t.queue.calls.suffix(2) == [#"download ["/home/b"] to /home pw"#, #"upload ["/home/a"] to /home pw"#])
        b.disconnect()
        await eventually("closed") { t.connector.last("s")?.calls.last == "close" }
        #expect(b.remote == nil && b.activeSide == .local)
    }

    @Test func asksForAPasswordItDoesNotHave() async {
        let t = TestApp(), b = await t.browser()
        b.connect(to: server("s"))
        #expect(b.passwordRequest?.id == "s" && b.connectingTo == nil)
        t.secrets.kept["s"] = "saved"
        b.connect(to: server("s"))
        await eventually("connected") { b.remote != nil }
        #expect(t.connector.opened.last?.secret == "saved")
    }

    @Test func failuresAreShownButARefusalIsNot() async {
        let t = TestApp(), b = await t.browser()
        t.connector.make = { _ in throw HopError.Authentication(message: "no") }
        b.connect(to: server("s"), secret: "x")
        await eventually("failed") { b.failure != nil }
        #expect(b.failure?.site.id == "s" && b.connectingTo == nil)
        t.connector.make = { _ in throw HopError.HostKeyRejected(host: "s", fingerprint: "f") }
        b.connect(to: server("s"), secret: "x")
        await eventually("done") { b.connectingTo == nil }
        #expect(b.failure == nil)
    }

    @Test func reconnectsToTheSameFolder() async {
        let t = TestApp()
        t.connector.make = { FakeConnection($0, ["/home": [], "/deep": []]) }
        let b = await t.browser(on: server("s"))
        b.remote?.navigate(to: "/deep")
        await eventually("listed") { b.remote?.loading == false }
        let old = t.connector.last("s")
        old?.error = .Connection(message: "gone")
        b.remote?.refresh()
        await eventually("noticed") { b.lost != nil }
        #expect(b.lost?.retryAt != nil && b.lost?.path == "/deep")
        t.connector.make = { _ in throw HopError.Connection(message: "still gone") }
        b.reconnectNow()
        await eventually("tried") { b.lost?.attempt == 1 }
        #expect(b.lost?.lastError == "still gone")
        t.connector.make = { FakeConnection($0, ["/deep": [file("/deep/x")]]) }
        b.reconnectNow()
        await eventually("back") { b.remote?.entries.count == 1 }
        #expect(b.lost == nil && b.remote?.path == "/deep" && t.connector.opened.last?.secret == "pw")
        await eventually("the old one is closed") { old?.calls.last == "close" }
    }

    @Test func stopsReconnectingWhenItCannotHelp() async {
        let t = TestApp(), b = await t.browser(on: server("s"))
        t.connector.last("s")?.error = .Connection(message: "gone")
        b.remote?.refresh()
        await eventually("noticed") { b.lost != nil }
        t.connector.make = { _ in throw HopError.HostKeyChanged(host: "s", fingerprint: "f", file: "k", line: 1) }
        b.reconnectNow()
        await eventually("stopped") { b.failure != nil }
        #expect(b.lost == nil && b.remote == nil)
    }

    @Test func noticesASilentHangUp() async {
        let t = TestApp(), b = await t.browser(on: server("s"))
        t.connector.last("s")?.alive = false
        await eventually("noticed") { b.lost != nil }
        b.disconnect()
        #expect(b.lost == nil)
    }

    @Test func openingServersPreservesWorkspaceAndReusesTheRightTab() async throws {
        let a = server("Production"), b = server("Staging")
        let t = TestApp(sites: [a, b]), w = WindowModel(app: t.app)
        t.connector.make = { FakeConnection($0, ["/home": [], "/project": [file("/project/index.html")]]) }
        t.secrets.kept = [a.id: "one", b.id: "two"]
        let first = w.browser
        w.openServer(a)
        w.openServer(a)
        #expect(w.tabs.count == 1 && !w.showConnect)
        await eventually("first connection") { first.remote?.loading == false && first.local != nil }
        let pane = try #require(first.remote)
        pane.navigate(to: "/project")
        await eventually("loaded project") { !pane.loading }
        pane.selection = ["/project/index.html"]
        first.local?.navigate(to: "/project")
        w.openServer(b)
        let second = w.browser
        await eventually("second connection") { second.remote?.loading == false }
        #expect(w.tabs.count == 2 && first !== second && first.remote === pane)
        w.openServer(a)
        #expect(w.browser === first && first.remote === pane && pane.canGoBack)
        #expect(pane.path == "/project" && pane.selection == ["/project/index.html"])
        #expect(first.local?.path == "/project" && second.remote != nil)
        #expect(t.connector.opened.filter { $0.site.id == a.id }.count == 1)
        first.disconnect()
        #expect(first.title == "Production" && first.remote == nil)
        w.openServer(a)
        await eventually("reconnected") { first.remote?.loading == false }
        #expect(w.browser === first && w.tabs.count == 2 && first.remote?.path == "/project")
        w.openServer(a, newSession: true)
        #expect(w.tabs.count == 3 && w.browser !== first)
        let duplicate = w.browser
        await eventually("another session") { duplicate.remote != nil }
        #expect(w.title(for: first) != w.title(for: duplicate))
        first.disconnect()
        w.openServer(a)
        #expect(w.browser === duplicate)
        w.tabs.forEach { $0.dispose() }
    }

    @Test func sessionRestoreKeepsOrderFoldersAndAliasesWithoutCredentials() async throws {
        let a = server("shop"), b = server("backup")
        let t = TestApp(sites: [a, b]), w = WindowModel(app: t.app)
        t.connector.make = { FakeConnection($0, ["/home": [], "/www": []]) }
        w.openServer(a, secret: "private-password")
        let shop = w.browser
        shop.customTitle = "Deploy"
        await eventually("shop") { shop.remote != nil && shop.local != nil }
        shop.remote?.navigate(to: "/www")
        shop.local?.navigate(to: "/www")
        w.openServer(b, secret: "temporary")
        let backup = w.browser
        await eventually("backup") { backup.remote != nil }
        w.moveTab(backup.id, relativeTo: shop.id, after: false)
        w.selectTab(at: 1)
        w.selectTab(at: 8)
        #expect(w.browser === shop)
        w.openServer(server("unsaved"), secret: "one-time")
        w.selectTab(at: 1)
        t.app.servers.remember(w.bookmarks)
        let data = String(decoding: try JSONEncoder().encode(t.store.data), as: UTF8.self)
        #expect(!data.contains("private-password") && !data.contains("unsaved") && !data.contains("temporary"))
        t.secrets.kept[a.id] = "stored"
        let restored = WindowModel(app: t.app, restore: true)
        #expect(restored.tabs.map(\.title) == ["backup", "Deploy"])
        #expect(restored.browser === restored.tabs[1])
        #expect(restored.tabs[0].passwordRequest == nil && restored.tabs[0].remote == nil)
        await eventually("saved paths") { restored.browser.remote?.path == "/www" && restored.browser.local?.path == "/www" }
        let fresh = WindowModel(app: t.app)
        #expect(fresh.tabs.count == 1 && fresh.browser.isEmpty)
        t.app.servers.remember(nil)
        #expect(t.store.data.session == nil)
        (w.tabs + restored.tabs + fresh.tabs).forEach { $0.dispose() }
    }

    @Test func closingPendingConnectionCancelsAndReleasesIt() async {
        let t = TestApp(), w = WindowModel(app: t.app)
        t.connector.delay = .milliseconds(45)
        w.openServer(server("busy"), secret: "pw")
        let tab = w.browser
        await Task.yield()
        w.requestClose(tab)
        #expect(w.browser.isEmpty && tab.connectingTo == nil && w.closing == nil)
        await eventually("abandoned connection closed") { t.connector.last("busy")?.calls.contains("close") == true }
        #expect(tab.remote == nil)
    }

    @Test func windowsAndTabs() async {
        let t = TestApp(), w = WindowModel(app: t.app)
        w.close(w.browser)
        #expect(w.tabs.count == 1, "the last tab stays")
        w.newTab(); w.newTab()
        let middle = w.tabs[1]
        w.selectedTab = middle.id
        w.close(middle)
        #expect(w.tabs.count == 2 && w.browser.id == w.tabs[1].id)
        w.openConnect(server("s"))
        #expect(w.showConnect && w.connectSiteID == "s")
    }
}

@MainActor
@Suite("Tags, prompts, toasts and keys")
struct SmallPartsTests {
    @Test func tagsGoToFinderOrHop() {
        let t = TestApp(), tags = t.app.tags, s = server("s"), a = file("/a"), b = file("/b")
        t.tags.finder["/a"] = [.red]
        tags.loadFinderTags([a, b])
        tags.toggle(.red, on: [a, b], site: .thisMac)
        #expect(t.tags.finder == ["/a": [.red], "/b": [.red]], "added where missing first")
        tags.toggle(.red, on: [a, b], site: .thisMac)
        #expect(tags.tags(a, site: .thisMac).isEmpty)
        tags.toggle(.blue, on: [a], site: s); tags.toggle(.red, on: [a], site: s)
        #expect(t.tags.servers == ["s|/a": [.red, .blue]] && tags.tags(a, site: server("other")).isEmpty)
    }

    @Test func promptsAnswerOnce() async {
        let p = Prompts()
        let key = HostKeyInfo(host: "h", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:x")
        async let trusted = p.askToTrust(key)
        await eventually("asked") { p.hostKey != nil }
        p.hostKey?.answer(true)
        #expect(await trusted && p.hostKey == nil)
    }

    @Test func atMostThreeToasts() {
        let t = Toasts()
        for i in 1...5 { t.show(.ok, "\(i)", "") }
        #expect(t.all.map(\.title) == ["3", "4", "5"])
        t.dismiss(t.all[1])
        #expect(t.all.map(\.title) == ["3", "5"])
    }

    @Test func anEmptyPassphraseIsNone() throws {
        let t = TestApp()
        _ = try t.app.keys.generate(name: "a", kind: .ed25519, passphrase: "")
        let b = try t.app.keys.generate(name: "b", kind: .ed25519, passphrase: "p")
        #expect(t.keys.passphrases == [nil, "p"])
        try t.app.keys.remove(b)
        #expect(t.app.keys.all().map(\.name) == ["a"])
    }
}
