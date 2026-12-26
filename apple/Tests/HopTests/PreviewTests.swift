import AppKit
@testable import Hop
import SwiftUI
import Testing

/// Quick Look on this Mac and on servers.
@MainActor
struct PreviewTests {
    private func opened() async throws -> (TestApp, PaneModel, PaneModel) {
        let t = TestApp(sites: [server("shop")])
        t.workspace.numbersFolders = true
        t.app.previews.settling = .milliseconds(5)
        t.app.previews.keeping = .milliseconds(5)
        t.connector.make = { FakeConnection($0, ["/home": [file("/home/dir", dir: true), file("/home/a", size: 5), file("/home/b", size: 6), file("/home/film", size: 20_000_000)]]) }
        let b = await t.browser(on: server("shop"))
        return (t, try #require(b.local), try #require(b.remote))
    }

    private func select(_ name: String, in pane: PaneModel, _ t: TestApp) {
        pane.selection = ["/home/\(name)"]
        t.app.previews.selectionChanged(in: pane)
    }

    private func downloads(_ t: TestApp) -> [String] { t.queue.calls.filter { $0.hasPrefix("download") } }

    private func ends(_ t: TestApp, _ id: UInt64, _ state: TransferState = .done) {
        t.app.transfers.apply(transfer(id, .running, name: "x"))
        t.app.transfers.apply(transfer(id, state, name: "x"))
    }

    @Test func spaceOpensAndClosesOnThisMac() async throws {
        let (t, here, _) = try await opened()
        t.app.previews.toggle(in: here)
        #expect(!t.app.previews.isOpen, "nothing is selected")
        here.selection = ["/home/a"]
        t.app.previews.toggle(in: here)
        #expect(t.workspace.previewed == ["/home/a"])
        select("dir", in: here, t)
        #expect(t.workspace.previewed == ["/home/dir"] && downloads(t).isEmpty)
        t.app.previews.toggle(in: here)
        #expect(t.workspace.previewed == nil && !t.app.previews.isOpen)
        select("b", in: here, t)
        #expect(t.workspace.previewed == nil, "stays closed")
        // Closed with its own button.
        t.app.previews.toggle(in: here)
        t.workspace.closePreview()
        #expect(!t.app.previews.isOpen)
    }

    @Test func serverFilesGetACopyOfTheirOwn() async throws {
        let (t, here, there) = try await opened()
        there.selection = ["/home/a"]
        t.app.previews.toggle(in: there)
        await eventually("asked for") { downloads(t) == [#"download ["/home/a"] to /opened/1 pw"#] }
        ends(t, 1)
        await eventually("shown") { t.workspace.previewed == ["/opened/1/a"] }
        #expect(t.workspace.calls.contains("readonly /opened/1/a"))
        #expect(t.app.opened.all.isEmpty && t.copies.list.isEmpty, "never uploaded")
        #expect(t.app.transfers.all.isEmpty && t.app.transfers.completed == 0 && t.app.toasts.all.isEmpty && t.notifier.said.isEmpty)

        // The next one, then back to what is here already.
        select("b", in: there, t)
        await eventually("the next") { downloads(t).count == 2 }
        #expect(t.workspace.previewed == [], "not the last one under a new selection")
        ends(t, 2)
        await eventually("shown") { t.workspace.previewed == ["/opened/2/b"] }
        select("a", in: there, t)
        #expect(t.workspace.previewed == ["/opened/1/a"] && downloads(t).count == 2)
        select("a", in: here, t)
        #expect(t.workspace.previewed == ["/home/a"], "follows to the other side")

        t.app.previews.close()
        await eventually("deleted") { Set(["discard /opened/1", "discard /opened/2"]).isSubset(of: t.workspace.calls) }
    }

    @Test func movingOnStopsADownload() async throws {
        let (t, _, there) = try await opened()
        there.selection = ["/home/a"]
        t.app.previews.toggle(in: there)
        await eventually("under way") { downloads(t).count == 1 }
        select("b", in: there, t)
        await eventually("stopped") { t.queue.calls.contains("cancel 1") }
        ends(t, 1, .cancelled)
        await eventually("the next") { downloads(t).count == 2 }
        ends(t, 2)
        await eventually("shown") { t.workspace.previewed == ["/opened/2/b"] }
        #expect(t.workspace.calls.contains("discard /opened/1") && t.app.toasts.all.isEmpty)

        // Quickly past a and dir: only what the selection rests on is downloaded.
        t.app.previews.settling = .milliseconds(50)
        select("a", in: there, t)
        select("dir", in: there, t)
        #expect(t.workspace.previewed == [])
        try await Task.sleep(for: .milliseconds(80))
        #expect(downloads(t).count == 2)
    }

    @Test func asksBeforeALargeDownload() async throws {
        let (t, _, there) = try await opened()
        there.selection = ["/home/film"]
        t.app.previews.toggle(in: there)
        await eventually("asked") { t.app.previews.question?.size == 20_000_000 }
        #expect(downloads(t).isEmpty && !t.app.previews.isOpen)
        t.app.previews.answer(false)
        #expect(t.app.previews.question == nil && downloads(t).isEmpty)

        there.selection = ["/home/a", "/home/film"]
        t.app.previews.toggle(in: there)
        await eventually("asked") { t.app.previews.question?.files.count == 2 }
        t.app.previews.answer(true)
        await eventually("first") { downloads(t).count == 1 }
        ends(t, 1)
        await eventually("second") { downloads(t).count == 2 }
        ends(t, 2)
        await eventually("both") { t.workspace.previewed?.count == 2 }
    }

    @Test func lockingClosesItAndDeletesTheCopies() async throws {
        let (t, _, there) = try await opened()
        t.app.previews.keeping = .seconds(600)
        there.selection = ["/home/a"]
        t.app.previews.toggle(in: there)
        await eventually("under way") { downloads(t).count == 1 }
        ends(t, 1)
        await eventually("shown") { t.workspace.previewed != nil }
        select("b", in: there, t)
        await eventually("the next") { downloads(t).count == 2 }
        let before = t.workspace.calls.count
        t.app.lock.changed(true)
        #expect(t.workspace.previewed == nil && !t.app.previews.isOpen)
        #expect(Set(["discard /opened/1", "discard /opened/2"]).isSubset(of: t.workspace.calls))
        await eventually("stopped") { t.queue.calls.contains("cancel 2") }
        ends(t, 2)
        await eventually("deleted once more, now that nothing writes to it") {
            t.workspace.calls.dropFirst(before).filter { $0 == "discard /opened/2" }.count == 2
        }
        #expect(t.workspace.previewed == nil, "stays closed")
    }

    @Test func saysWhyItCantShowSomething() async throws {
        let (t, _, there) = try await opened()
        there.selection = ["/home/dir"]
        t.app.previews.toggle(in: there)
        #expect(t.app.toasts.all.last?.title == "Quick Look can’t show folders on a server" && !t.app.previews.isOpen)
        there.selection = ["/home/a"]
        t.app.previews.toggle(in: there)
        await eventually("under way") { downloads(t).count == 1 }
        ends(t, 1, .failed(message: "denied"))
        await eventually("told") { t.app.toasts.all.last?.title == "Couldn’t show “a”" }
        #expect(t.app.toasts.all.count == 2 && t.app.transfers.all.isEmpty)
        await eventually("closed") { !t.app.previews.isOpen }
    }

    /// The real table hears Space, and only without ⌘ and the like.
    @Test func theListHearsSpace() async throws {
        let (t, here, _) = try await opened()
        let table = FileTable.Table()
        var pressed = 0
        let list = FileTable(pane: here, browser: BrowserModel(app: t.app), side: .local, tags: [:], dropTargeted: .constant(false),
                             open: { _ in }, rename: { _ in }, delete: { _ in }, preview: { pressed += 1 }, menu: { _ in AnyView(EmptyView()) })
        let coordinator = list.makeCoordinator()
        table.coordinator = coordinator
        for (flags, held) in [([], false), ([], true), (.control, false)] as [(NSEvent.ModifierFlags, Bool)] {
            table.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                                              context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: held, keyCode: 49)))
        }
        #expect(pressed == 1)
    }
}
