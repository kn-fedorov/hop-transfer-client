import Foundation
import Testing
@testable import Hop

/// Server files opened in other apps, and what happens to their edits.
@MainActor
@Suite("Opened files")
struct OpenedFilesTests {
    let copy = "/opened/a.txt", shop = server("shop")

    private func ended(_ t: TestApp, _ id: UInt64, _ state: TransferState, _ direction: TransferDirection = .upload) {
        t.app.transfers.apply(transfer(id, .running, direction, name: "a.txt"))
        t.app.transfers.apply(transfer(id, state, direction, name: "a.txt"))
    }

    /// Opens /srv/a.txt as transfer 1.
    private func opened(sites: [Site]? = nil, passcode: String? = nil) async -> TestApp {
        let t = TestApp(sites: sites ?? [shop], passcode: passcode)
        if let passcode { await t.app.lock.unlock(with: passcode) }
        t.app.opened.open(file("/srv/a.txt", size: 7), from: shop, secret: "pw")
        t.copies.versions[copy] = CopyVersion(size: 7, seconds: 0, nanoseconds: 0)
        ended(t, 1, .done, .download)
        #expect(t.workspace.calls.last == "open \(copy)")
        return t
    }

    private func uploads(_ t: TestApp) -> [String] { t.queue.calls.filter { $0.hasPrefix("edited") } }

    private func pause() async { try? await Task.sleep(for: .milliseconds(60)) }

    @Test func everySaveGoesBackToTheServer() async {
        let t = await opened()
        t.copies.changed?()
        await pause()
        #expect(uploads(t).isEmpty, "opening alone uploads nothing")

        t.copies.edit(copy, 10)
        await eventually("uploads") { uploads(t) == ["edited \(copy) to /srv/a.txt 7 pw"] }
        // Saved again while the first upload runs: one at a time, and the last one wins.
        t.copies.edit(copy, 11)
        await pause()
        #expect(uploads(t).count == 1 && t.app.opened.isUploading)
        t.app.transfers.saved(2, as: file("/srv/a.txt", size: 10))
        ended(t, 2, .done)
        #expect(t.app.toasts.all.last?.title == "Uploaded “a.txt”" && t.notifier.said == ["Edited file uploaded"])
        await eventually("uploads the newer one") { uploads(t).last == "edited \(copy) to /srv/a.txt 10 pw" }
        t.app.transfers.saved(3, as: file("/srv/a.txt", size: 11))
        ended(t, 3, .done)
        await pause()
        #expect(uploads(t).count == 2 && t.app.opened.edited == 0 && !t.app.opened.isUploading)
        #expect(t.app.transfers.completed == 3, "panes refresh")
    }

    /// Some apps write in steps, or remove the file for a moment.
    @Test func waitsUntilASaveIsOver() async {
        let t = await opened()
        t.app.opened.settling = .milliseconds(40)
        for n in 10...14 {
            t.copies.edit(copy, n)
            try? await Task.sleep(for: .milliseconds(10))
        }
        t.copies.versions[copy] = nil
        t.copies.changed?()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(uploads(t).isEmpty)
        t.copies.edit(copy, 20)
        await eventually("uploads once") { uploads(t).count == 1 }
        await pause()
        #expect(uploads(t).count == 1)
    }

    @Test func aFailedUploadKeepsTheCopyAndCanBeTriedAgain() async throws {
        let t = await opened()
        t.copies.edit(copy, 10)
        await eventually("uploads") { uploads(t).count == 1 }
        ended(t, 2, .failed(message: "No room."))
        let toast = try #require(t.app.toasts.all.last)
        #expect(toast.title == "Couldn’t upload “a.txt”" && toast.action?.title == "Try again")
        t.copies.changed?()
        await pause()
        #expect(uploads(t).count == 1 && t.app.opened.edited == 1, "it doesn't keep failing by itself")
        toast.action?.run()
        #expect(t.queue.calls.last == "retry 2" && t.app.opened.isUploading)
        // The failed row's own Retry does the same, and it still ends as an edited file.
        ended(t, 103, .failed(message: "No room."))
        t.app.transfers.retry(try #require(t.app.transfers.all.last))
        t.app.transfers.saved(104, as: file("/srv/a.txt", size: 10))
        ended(t, 104, .done)
        #expect(t.app.opened.edited == 0 && t.app.toasts.all.last?.title == "Uploaded “a.txt”")
    }

    @Test func aNewSaveAfterAFailureCarriesOn() async {
        let t = await opened()
        t.copies.edit(copy, 10)
        await eventually("uploads") { uploads(t).count == 1 }
        ended(t, 2, .failed(message: "no"))
        t.copies.edit(copy, 11)
        await eventually("tries again") { t.queue.calls.last == "retry 2" }
        ended(t, 103, .failed(message: "wrong password"))
        // Another password now: the old transfer can't be used again.
        t.secrets.kept["shop"] = "new"
        t.copies.edit(copy, 12)
        await eventually("signs in anew") { uploads(t).last == "edited \(copy) to /srv/a.txt 7 new" }
        #expect(!t.app.transfers.all.contains { $0.id == 103 })
    }

    @Test func notReplacingLeavesTheEditOnThisMac() async throws {
        let t = await opened()
        t.copies.edit(copy, 10)
        await eventually("uploads") { uploads(t).count == 1 }
        ended(t, 2, .done) // without word of a saved file
        t.copies.changed?()
        await pause()
        #expect(uploads(t).count == 1 && t.app.opened.edited == 1)
        #expect(t.app.toasts.all.last?.title == "“a.txt” wasn’t uploaded")

        // Opening the file again finds that copy, and offers the server's.
        t.app.opened.open(file("/srv/a.txt", size: 9), from: shop, secret: "pw")
        #expect(t.workspace.calls.last == "open \(copy)" && t.queue.calls.filter { $0.hasPrefix("download") }.count == 1)
        try #require(t.app.toasts.all.last?.action).run()
        #expect(t.queue.calls.last?.hasPrefix("download") == true && t.copies.list.first?.setAside == true)
        t.app.opened.open(file("/srv/a.txt", size: 9), from: shop, secret: "pw")
        #expect(t.queue.calls.filter { $0.hasPrefix("download") }.count == 3, "not asked about that copy again")

        t.copies.edit(copy, 11)
        await eventually("the next save counts") { uploads(t).count == 2 }
    }

    @Test func theSettingTurnsItOff() async {
        let t = await opened()
        t.preferences.uploadsEdits = false
        t.copies.edit(copy, 10)
        await pause()
        #expect(uploads(t).isEmpty && t.app.opened.edited == 1)
        // Turning it on uploads what is saved from then on, not everything from before.
        t.preferences.uploadsEdits = true
        t.copies.changed?()
        await pause()
        #expect(uploads(t).isEmpty)
        t.copies.edit(copy, 11)
        await eventually("uploads") { uploads(t).count == 1 }
    }

    @Test func goesOnlyToTheServerItCameFrom() async {
        let t = await opened()
        // The saved server points somewhere else now. The one used today still works.
        var moved = shop
        moved.host = "other.test"
        t.app.servers.save(moved, secret: "other")
        t.copies.edit(copy, 10)
        await eventually("uploads") { uploads(t).last == "edited \(copy) to /srv/a.txt 7 pw" }

        // After a restart nobody knows how to reach the old one.
        let later = TestApp(sites: [moved], copies: t.copies)
        await eventually("says so") { later.app.toasts.all.last?.title == "“a.txt” isn’t uploaded yet" }
        #expect(uploads(later).isEmpty && later.app.opened.edited == 1)
        later.app.opened.connected(to: shop, secret: "typed")
        await eventually("goes once connected") { uploads(later) == ["edited \(copy) to /srv/a.txt 7 typed"] }
    }

    @Test func editsSurviveQuitting() async {
        let t = await opened()
        t.secrets.kept["shop"] = "pw"
        t.app.opened.settling = .seconds(60)
        t.copies.edit(copy, 10)
        t.app.opened.uploadNow()
        #expect(uploads(t).count == 1 && t.app.opened.isUploading, "a save just before quitting counts")
        t.app.opened.quit()
        ended(t, 2, .cancelled)
        #expect(t.copies.list.first?.leftAlone == nil)

        let later = TestApp(sites: [shop], passcode: "1234", copies: t.copies)
        later.secrets.kept["shop"] = "pw"
        await pause()
        #expect(uploads(later).isEmpty, "not while Hop is locked")
        await later.app.lock.unlock(with: "1234")
        await eventually("carries on") { uploads(later).count == 1 }
    }

    @Test func stoppingAnUploadIsAChoice() async {
        let t = await opened()
        t.copies.edit(copy, 10)
        await eventually("uploads") { uploads(t).count == 1 }
        ended(t, 2, .cancelled)
        t.copies.changed?()
        await pause()
        #expect(uploads(t).count == 1 && t.app.opened.edited == 1)
    }

    @Test func onlyOldCopiesWithoutEditsAreCleared() async throws {
        let t = TestApp(sites: [shop]), old = Date().addingTimeInterval(-30 * 24 * 3600)
        func one(_ name: String, _ used: Date, edited: Bool = false, leftAlone: Bool = false) -> OpenedFile {
            let v = CopyVersion(size: 1, seconds: 1, nanoseconds: 1), newer = CopyVersion(size: 2, seconds: 2, nanoseconds: 2)
            var f = OpenedFile(copy: "/opened/\(name)", version: v, of: file("/srv/\(name)"), on: shop, now: used)
            if leftAlone { f.leftAlone = newer }
            t.copies.versions[f.copy] = edited || leftAlone ? newer : v
            return f
        }
        t.copies.list = [one("old", old), one("new", Date()), one("edited", old, edited: true), one("declined", old, leftAlone: true)]
        let later = TestApp(sites: [shop], copies: t.copies)
        #expect(t.copies.removed == ["/opened/old"])
        #expect(later.app.opened.all.map(\.name) == ["new", "edited", "declined"])

        // A list that can't be read is no reason to delete anything.
        let broken = FakeCopies()
        (broken.list, broken.versions, broken.error) = ([one("old", old)], t.copies.versions, .Local(message: "damaged"))
        _ = TestApp(copies: broken)
        #expect(broken.removed.isEmpty)
    }

    @Test func aResetKeepsOnlyCopiesWithEdits() async throws {
        let t = await opened()
        t.app.opened.arrived(file("/srv/b.txt"), at: "/opened/b.txt", from: shop, secret: nil)
        t.copies.versions["/opened/b.txt"] = CopyVersion(size: 1, seconds: 1, nanoseconds: 1)
        t.app.opened.arrived(file("/srv/b.txt"), at: "/opened/b.txt", from: shop, secret: nil)
        t.copies.edit(copy, 10)
        try await t.app.reset()
        #expect(t.copies.removed == ["/opened/b.txt"] && t.app.opened.all.isEmpty)
        t.copies.edit(copy, 11)
        await pause()
        #expect(uploads(t).count <= 1, "no longer followed")
    }

    @Test func aLockedHopNamesNoFiles() async {
        let t = await opened(passcode: "1234")
        t.app.lock.lock()
        t.copies.edit(copy, 10)
        await eventually("still uploads") { uploads(t).count == 1 }
        t.app.opened.asked(about: "a.txt")
        ended(t, 2, .failed(message: "shop.test said no to a.txt"))
        t.copies.edit(copy, 11)
        await eventually("again") { t.queue.calls.last == "retry 2" }
        t.app.transfers.saved(103, as: file("/srv/a.txt", size: 11))
        ended(t, 103, .done)
        #expect(t.notifier.said == ["Replace the file on the server?", "Edited file not uploaded", "Edited file uploaded"])
        #expect(!t.notifier.bodies.contains { $0.contains("a.txt") || $0.contains("shop") || $0.contains("www") })
    }

    /// Edits are compared with the file as it is when it is opened, not as it was when the folder was listed.
    @Test func asksTheServerBeforeOpening() async throws {
        let t = TestApp(sites: [shop])
        t.connector.make = { FakeConnection($0, ["/home": [file("/home/a.txt", size: 1)]]) }
        let b = await t.browser(on: shop)
        let connection = try #require(t.connector.last("shop"))
        connection.folders["/home"] = [file("/home/a.txt", size: 5)]
        b.openRemote(file("/home/a.txt", size: 1))
        await eventually("downloads") { t.queue.calls.contains { $0.hasPrefix("download") } }
        t.copies.versions[copy] = CopyVersion(size: 5, seconds: 0, nanoseconds: 0)
        ended(t, 1, .done, .download)
        #expect(t.app.opened.all.first?.size == 5)
    }
}

/// The real copies, engine and file events, with a folder on this Mac as the server.
@MainActor
@Suite("Opened files on this Mac", .serialized)
struct OpenedCopiesTests {
    let dir: URL

    init() throws {
        try #require(ProcessInfo.processInfo.environment["HOP_HOME"] != nil, "run with scripts/test-app.sh")
        // As file events spell it.
        dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("hop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    @Test func onlyClearsItsOwnFolders() throws {
        let copies = MacOpenedCopies(folder: dir.appendingPathComponent("Opened")), fm = FileManager.default
        func made(_ also: String? = nil) throws -> String {
            let folder = copies.makeFolder()
            try Data("x".utf8).write(to: URL(fileURLWithPath: folder + "/a"))
            if let also { try Data("y".utf8).write(to: URL(fileURLWithPath: folder + "/" + also)) }
            return folder + "/a"
        }
        let plain = try made(".DS_Store"), shared = try made("a copy")
        #expect(try fm.attributesOfItem(atPath: FilePath.parent(of: plain))[.posixPermissions] as? Int == 0o700)
        #expect(copies.remove(plain) && !fm.fileExists(atPath: FilePath.parent(of: plain)))
        #expect(!copies.remove(shared) && fm.fileExists(atPath: shared), "something else was saved there")
        let other = dir.appendingPathComponent("a")
        try Data().write(to: other)
        #expect(!copies.remove(other.path) && fm.fileExists(atPath: other.path))
        #expect(copies.version(of: dir.path) == nil && copies.version(of: "/not/there") == nil)
    }

    @Test(.timeLimit(.minutes(1))) func bothWaysOfSavingReachTheServer() async throws {
        let server = dir.appendingPathComponent("server"), page = server.appendingPathComponent("page.html"), fm = FileManager.default
        try fm.createDirectory(at: server, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: page)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: page.path)

        let t = TestApp(), bridge = TransferBridge(), prompts = Prompts(), toasts = Toasts(), workspace = FakeWorkspace()
        let copies = MacOpenedCopies(folder: dir.appendingPathComponent("Opened"))
        defer { copies.stopWatching() }
        let center = TransferCenter(queue: TransferQueue(observer: bridge, maxConcurrent: 2), toasts: toasts, notifier: t.notifier, workspace: workspace)
        let opened = OpenedFiles(copies: copies, transfers: center, servers: t.app.servers, workspace: workspace, preferences: t.preferences, toasts: toasts, notifier: t.notifier)
        opened.settling = .milliseconds(100)
        bridge.update = { center.apply($0) }
        bridge.saved = { center.saved($0, as: $1) }
        bridge.ask = { c, answer in prompts.ask(about: c, host: "h", answer: answer) }
        func there() -> String? { try? String(contentsOf: page, encoding: .utf8) }

        let connection = try await EngineConnector(verifier: HostKeyBridge { _ in false }).connect(to: .thisMac, secret: nil)
        opened.open(try await connection.stat(path: page.path), from: .thisMac, secret: nil)
        await eventually("opens") { workspace.calls.last?.hasPrefix("open") == true }
        let copy = URL(fileURLWithPath: try #require(opened.all.first).copy)

        // In place.
        let file = try FileHandle(forWritingTo: copy)
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: Data("two, longer".utf8))
        try file.close()
        await eventually("in place", within: 15) { there() == "two, longer" && opened.edited == 0 }
        // As a new file under the old name.
        try Data("three".utf8).write(to: copy, options: .atomic)
        await eventually("replaced", within: 15) { there() == "three" && opened.edited == 0 }
        #expect(try fm.attributesOfItem(atPath: page.path)[.posixPermissions] as? Int == 0o640)
        #expect(prompts.conflict == nil && center.completed == 3)
        #expect(try copies.saved() == opened.all, "the list is in Hop's container")

        // Someone else was there first.
        try Data("theirs, and different".utf8).write(to: page)
        try Data("mine".utf8).write(to: copy, options: .atomic)
        await eventually("asks", within: 15) { prompts.conflict?.conflict.changedSinceOpened == true }
        #expect(there() == "theirs, and different")
        prompts.conflict?.answer(ConflictReply(action: .skip, applyToAll: false))
        await eventually("ends") { center.completed == 4 && !opened.isUploading }
        #expect(there() == "theirs, and different" && opened.edited == 1)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "mine")
        try copies.save([])
    }
}
