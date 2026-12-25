import Foundation
import Testing
@testable import Hop

@MainActor
@Suite("Permissions, quick locations and what is left out")
struct PermissionTests {
    @Test func typingANumber() {
        for (old, new, kept) in [("", "6", "6"), ("64", "644", "644"), ("644", "0644", "644"), ("064", "0644", "644"), ("000", "0000", "000"),
                                 ("644", "6440", "644"), ("644", "7644", "644"), ("64", "648", "64"), ("64", "64x", "64"), ("6", "", ""), ("64", "6 4", "64")] {
            #expect(PermissionNumber.typed(new, after: old) == kept, "\(old) → \(new)")
        }
        #expect(PermissionNumber.text(0o7) == "007" && PermissionNumber.text(0o4755) == "755" && PermissionNumber.text(0) == "000")
        #expect(PermissionNumber.mode("64", keeping: 0o755) == nil && PermissionNumber.mode("644", keeping: 0o4755) == 0o4644)
    }

    private func item(_ name: String, _ mode: UInt32) -> FileEntry {
        var entry = file("/home/\(name)")
        entry.permissions = mode
        return entry
    }

    private func pane(_ items: [FileEntry]) async -> (PaneModel, FakeConnection) {
        let connection = FakeConnection(server("s"), ["/home": items])
        let pane = PaneModel(app: TestApp().app, connection: connection)
        pane.refresh()
        await eventually("listed") { !pane.loading }
        return (pane, connection)
    }

    private func changes(_ c: FakeConnection) -> [String] { c.calls.filter { $0.hasPrefix("chmod") } }

    @Test func savesInOrderToItsOwnFileOnly() async {
        let a = item("a", 0o4644), (p, c) = await pane([a, item("b", 0o644)])
        c.chmodDelay = .milliseconds(30)
        p.selection = [a.id]
        let editor = PermissionEditor(a, in: p)
        editor.save()
        editor.mode = 0o4600
        editor.save()
        editor.save()
        p.selection = ["/home/b"]
        editor.mode = 0o4640
        editor.save()
        editor.listed(0o4600)
        #expect(editor.mode == 0o4640, "an old answer doesn't undo a change under way")
        await eventually("both saved") { p.pendingChanges == 0 && editor.waiting == 0 }
        #expect(changes(c) == ["chmod a 4600", "chmod a 4640"] && c.mostAtOnce == 1 && p.error == nil)
        editor.listed(0o4644)
        #expect(editor.mode == 0o4644, "what the server really has")
    }

    @Test func aFailureBringsTheRealModeBack() async {
        let a = item("a", 0o644), (p, c) = await pane([a])
        let editor = PermissionEditor(a, in: p)
        c.chmodError = .Remote(message: "denied")
        editor.mode = 0o600
        editor.save()
        await eventually("back") { editor.mode == 0o644 }
        await eventually("listed") { !p.loading }
        #expect(p.error == "Couldn’t change permissions of “a”: denied", "still there after listing again")
        // The same change can be tried again.
        c.chmodError = nil
        editor.mode = 0o600
        editor.save()
        await eventually("saved") { p.pendingChanges == 0 && !p.loading }
        #expect(changes(c) == ["chmod a 600", "chmod a 600"] && editor.mode == 0o600 && p.error == nil)
    }

    @Test func eachItemKeepsItsSpecialBits() async {
        let items = [item("a", 0o4755), item("b", 0o1777), item("c", 0o644)], (p, c) = await pane(items)
        await p.setPermissions(items, mode: 0o700)
        #expect(changes(c) == ["chmod a 4700", "chmod b 1700", "chmod c 700"])
    }

    @Test func everythingInsideFolders() async {
        var link = item("l", 0o755)
        link.isSymlink = true
        let items = [file("/home/d", dir: true), file("/home/d/x"), item("a", 0o4755), link], (p, c) = await pane(items)
        await p.setPermissions(items, mode: 0o750, filesInside: FilePermissions(mode: 0o640, kept: 0))
        #expect(c.calls.filter { $0.hasPrefix("chmod") } == ["chmod inside d 750 640 0", "chmod a 4640"], "links are left alone")
        #expect(p.error == nil)

        c.inside = PermissionReport(done: 3, failed: 2, links: 1, reason: "denied", stopped: false, total: 5)
        await p.setPermissions(items, mode: 0o750, filesInside: FilePermissions(mode: 0o640, kept: 0))
        await eventually("listed") { !p.loading }
        #expect(p.error == "Couldn’t change permissions of 2 of 6 items. denied")
        c.chmodError = .Connection(message: "Only 1 of 5 items were changed. gone")
        await p.setPermissions(items, mode: 0o750, filesInside: FilePermissions(mode: 0o640, kept: 0))
        #expect(p.error?.contains("Only 1 of 5") == true)
    }

    @Test func filesKeepRunUntilItIsChanged() async {
        var files = FilePermissions(besideFolders: 0o755)
        #expect(files == FilePermissions(mode: 0o644, kept: 0o111))
        #expect(files.mode(for: item("run.sh", 0o4755)) == 0o4755 && files.mode(for: item("plain", 0o600)) == 0o644)
        #expect(files.mode(for: file("/home/unknown")) == nil)
        files.set(0o600)
        #expect(files.kept == 0o111, "a number without Run in it leaves Run alone")
        files.set(0o700)
        #expect(files == FilePermissions(mode: 0o700, kept: 0o011))
        for (mode, kept) in [(0o710, 0o001), (0o700, 0o001), (0o700, 0o011)] as [(UInt32, UInt32)] {
            files.cycle(0o010)
            #expect(files == FilePermissions(mode: mode, kept: kept), "on, off, and left alone again")
        }

        let items = [file("/home/d", dir: true), item("run.sh", 0o755), item("plain", 0o600)], (p, c) = await pane(items)
        await p.setPermissions(items, mode: 0o755, filesInside: FilePermissions(besideFolders: 0o755))
        #expect(changes(c) == ["chmod inside d 755 644 111", "chmod run.sh 755", "chmod plain 644"])
    }

    @Test func stoppingHalfway() async throws {
        let t = TestApp(), items = [file("/home/d", dir: true), file("/home/e", dir: true)]
        let c = FakeConnection(server("s"), ["/home": items]), p = PaneModel(app: t.app, connection: c)
        p.refresh()
        await eventually("listed") { !p.loading }
        c.slowly = 1000
        let change = p.changePermissions([items[0]], mode: 0o755, filesInside: FilePermissions(besideFolders: 0o755))
        await eventually("shown") { (p.permissionRun?.fraction ?? 0) > 0 }
        let run = try #require(p.permissionRun)
        #expect(run.text.hasPrefix("Changing permissions in “d”: ") && run.text.hasSuffix(" of 1000"))
        run.stop()
        #expect(run.text == "Stopping…")
        #expect(await change.value)
        let told = try #require(t.app.toasts.all.last)
        #expect(told.title == "Stopped changing permissions" && told.detail.hasSuffix(" of 1000 items were changed."), "\(told.detail)")
        #expect(p.permissionRun == nil && p.error == nil)

        // Of two folders, the second isn't started any more.
        let both = p.changePermissions(items, mode: 0o755, filesInside: FilePermissions(besideFolders: 0o755))
        await eventually("shown again") { p.permissionRun != nil }
        p.permissionRun?.stop()
        _ = await both.value
        #expect(changes(c).filter { $0.contains("inside e") }.isEmpty)
        #expect(t.app.toasts.all.last?.detail.contains(" of ") == false, "what is in the second isn't known")
    }

    @Test func quickLocations() async {
        let places = QuickLocation.all(home: "/Users/ana")
        #expect(places.map(\.name) == ["ana", "Downloads", "Desktop"])
        #expect(places.map(\.path) == ["/Users/ana", "/Users/ana/Downloads", "/Users/ana/Desktop"])
        func open(_ folder: String) -> [String] { places.filter { $0.isOpen(at: folder) }.map(\.name) }
        #expect(open("/Users/ana") == ["ana"] && open("/Users/ana/Downloads/") == ["Downloads"])
        #expect(open("/Users/ana/Downloads/x").isEmpty && open("/").isEmpty && open("/Users").isEmpty)

        let t = TestApp(sites: [server("shop", auth: .agent), server("other", auth: .agent)])
        let b = await t.browser(on: server("shop", auth: .agent))
        #expect(b.showsThisMac)
        #expect(t.connector.last(Site.thisMac.id)?.calls == ["list /home"], "nothing looked at before a click")
        b.chooseLeft(server("other", auth: .agent))
        await eventually("a server on each side") { b.local?.isLocal == false }
        #expect(!b.showsThisMac)
        b.connect(to: .thisMac, secret: nil)
        await eventually("this Mac on the right") { b.remote?.isLocal == true }
        #expect(b.showsThisMac)
        b.dispose()
    }

    @Test func syncIsOffButNotForgotten() {
        #expect(!Feature.sync)
        #expect(SettingsView.Tab.shown == [.general, .transfers, .keys, .rules, .passcode, .advanced])
        #expect(SettingsView.Tab.sync.page == .general && SettingsView.Tab.rules.page == .rules)
        #expect(Rule.Action.neverUpload.choices == [.neverUpload, .setPermissions])
        #expect(Rule.Action.skipDuringSync.choices.contains(.skipDuringSync), "an old rule keeps its action")
        #expect(Rule(patterns: ["*.map"], action: .skipDuringSync).actionText == "Skip during sync")
    }
}
