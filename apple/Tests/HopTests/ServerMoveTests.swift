import Foundation
import Testing
@testable import Hop

/// Moving and renaming within one server.
@MainActor
@Suite("Moving on a server")
struct ServerMoveTests {
    private let site = server("shop")

    private func opened() async throws -> (TestApp, BrowserModel, PaneModel, FakeConnection) {
        let t = TestApp(sites: [site])
        t.connector.make = { FakeConnection($0, ["/home": [file("/home/dir", dir: true), file("/home/a"), file("/home/b")]]) }
        let b = await t.browser(on: site)
        return (t, b, try #require(b.remote), try #require(t.connector.last("shop")))
    }

    private func moves(_ c: FakeConnection) -> [String] { c.calls.filter { $0.hasPrefix("move") } }

    @Test func aDragMovesInsteadOfCopying() async throws {
        let (t, b, _, c) = try await opened()
        b.drop(.onServer([file("/home/a"), file("/home/b")], b), on: .remote, into: "/home/dir", effect: .move)
        await eventually("both moved") { t.app.toasts.all.last?.title == "Moved 2 items" }
        #expect(moves(c) == ["move /home/a to /home/dir", "move /home/b to /home/dir"])
        #expect(c.calls.last == "list /home" && t.queue.calls.allSatisfy { !$0.hasPrefix("download") })
    }

    @Test func whatIsInAMovedFolderComesAlong() async throws {
        let (_, _, pane, c) = try await opened()
        await pane.move([file("/home/dir", dir: true), file("/home/dir/inside")], into: "/srv")
        #expect(moves(c) == ["move /home/dir to /srv"])
    }

    @Test func refusesWhatCantWork() async throws {
        let (_, _, pane, c) = try await opened()
        let dir = file("/home/dir", dir: true)
        for (items, folder) in [([dir], "/home/dir"), ([dir], "/home/dir/deep"), ([file("/home/a")], "/home"), ([file("/x/a"), file("/y/a")], "/home")] {
            pane.error = nil
            await pane.move(items, into: folder)
            #expect(pane.error != nil && moves(c).isEmpty, "\(folder)")
        }
        #expect(pane.whyNotMove([dir], into: "/home/dir2") == nil)
    }

    @Test func stopsAtTheFirstFailureAndSaysWhy() async throws {
        let (t, _, pane, c) = try await opened()
        c.error = .Remote(message: "“dir” already has something called “a”.")
        await pane.move([file("/home/a"), file("/home/b")], into: "/home/dir")
        #expect(moves(c).count == 1 && t.app.toasts.all.isEmpty)
        #expect(pane.error == "Couldn’t move “a”: “dir” already has something called “a”.")
    }

    @Test func slowOnesGoThroughTheTransferList() async throws {
        let (t, _, pane, c) = try await opened()
        let dir = file("/home/dir", dir: true)
        c.slow = [dir.path]
        await pane.move([dir], into: "/srv")
        #expect(t.queue.calls.last == "move /home/dir to /srv/dir pw" && moves(c).isEmpty)
        #expect(pane.pendingChanges == 0, "the tab can be closed")
        t.app.transfers.apply(transfer(1, .running, .move, name: "dir"))
        t.app.transfers.apply(transfer(1, .cancelled, .move, name: "dir"))
        let stopped = try #require(t.app.toasts.all.last)
        #expect(stopped.title == "Stopped moving “dir”")
        stopped.action?.run()
        #expect(t.queue.calls.last == "retry 1")
        t.app.transfers.apply(transfer(102, .running, .move, name: "dir"))
        t.app.transfers.apply(transfer(102, .done, .move, name: "dir"))
        #expect(t.app.toasts.all.last?.title == "Move complete")

        await pane.rename(dir, to: "folder")
        #expect(t.queue.calls.last == "move /home/dir to /home/folder pw" && !c.calls.contains { $0.hasPrefix("rename") })
        t.app.transfers.apply(transfer(3, .running, .move, name: "dir"))
        t.app.transfers.apply(transfer(3, .done, .move, name: "dir"))
        #expect(t.app.toasts.all.last?.detail == "“dir” is now “folder”")
    }

    @Test func foldersAndLargeFilesAreDuplicatedInTheList() async throws {
        let (t, _, pane, c) = try await opened()
        var large = file("/home/b")
        large.size = PaneModel.slowCopy
        await pane.duplicate([file("/home/a"), file("/home/dir", dir: true), large, file("/home/dir/inside")])
        #expect(t.queue.calls.filter { $0.hasPrefix("duplicate") } == ["duplicate /home/dir pw", "duplicate /home/b pw"])
        #expect(c.calls.filter { $0.hasPrefix("duplicate") } == ["duplicate a"])
        #expect(pane.pendingChanges == 0, "the tab can be closed")

        t.app.transfers.apply(transfer(1, .running, .duplicate, name: "dir"))
        t.app.transfers.saved(1, as: file("/home/dir 2", dir: true))
        t.app.transfers.apply(transfer(1, .done, .duplicate, name: "dir"))
        #expect(t.app.toasts.all.last?.detail == "“dir” to “dir 2”")
        t.app.transfers.apply(transfer(2, .running, .duplicate, name: "b"))
        t.app.transfers.apply(transfer(2, .cancelled, .duplicate, name: "b"))
        #expect(t.app.toasts.all.last?.title == "Stopped duplicating “b”")
    }

    /// Only the transfer list can ask whether to go on without an access list.
    @Test func lostAccessIsAskedAbout() async throws {
        let (t, _, pane, c) = try await opened()
        c.error = .Access(message: "Anyone can open it now.")
        await pane.rename(file("/home/a"), to: "c")
        #expect(t.queue.calls.last == "move /home/a to /home/c pw")
        await pane.move([file("/home/b")], into: "/home/dir")
        #expect(t.queue.calls.last == "move /home/b to /home/dir/b pw" && pane.error == nil)
    }

    /// The second takes the name the first gives up.
    @Test func severalSlowRenamesWaitForEachOther() async throws {
        let (t, _, pane, c) = try await opened()
        c.slow = ["/home/dir"]
        async let all: Void = pane.renameMany([(file("/home/dir", dir: true), "x"), (file("/home/a"), "dir")])
        await eventually("the first began") { t.queue.calls.last?.hasPrefix("move") == true }
        #expect(!c.calls.contains { $0.hasPrefix("rename") })
        t.app.transfers.apply(transfer(1, .running, .move, name: "dir"))
        t.app.transfers.apply(transfer(1, .done, .move, name: "dir"))
        await all
        #expect(c.calls.contains("rename a dir"))
    }

    @Test func editsFollowAMovedFile() async throws {
        let (t, _, pane, _) = try await opened()
        t.copies.versions["/opened/a"] = CopyVersion(size: 1, seconds: 1, nanoseconds: 1)
        t.app.opened.arrived(file("/home/dir/a"), at: "/opened/a", from: pane.site, secret: "pw")
        await pane.rename(file("/home/dir", dir: true), to: "new")
        #expect(t.app.opened.all.first?.path == "/home/new/a")
        await pane.move([file("/home/new/a")], into: "/srv")
        #expect(t.app.opened.all.first?.path == "/srv/a")
        t.copies.edit("/opened/a", 5)
        await eventually("goes to the new place") { t.queue.calls.last?.hasPrefix("edited /opened/a to /srv/a ") == true }
    }

    @Test func offersFoldersToMoveTo() async throws {
        let (_, _, pane, c) = try await opened()
        c.folders["/home"] = [file("/home/b10", dir: true), file("/home/b9", dir: true), file("/home/.git", dir: true), file("/home/a")]
        pane.showHidden = false
        #expect(try await pane.folders(in: "/home").map(\.name) == ["b9", "b10"])
    }
}
