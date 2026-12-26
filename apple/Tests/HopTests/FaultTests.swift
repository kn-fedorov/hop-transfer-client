import Foundation
import Testing
@testable import Hop

@MainActor
@Suite("When things go wrong")
struct FaultTests {
    private func clash(_ id: UInt64, _ name: String) -> TransferConflict {
        TransferConflict(transferId: id, name: name, direction: .upload, sourceSize: 1, sourceModified: nil, targetSize: 2, targetModified: nil, count: 1, changedSinceOpened: false)
    }
    private func key(_ host: String, _ fingerprint: String = "f") -> HostKeyInfo {
        HostKeyInfo(host: host, port: 22, keyType: "ssh-ed25519", fingerprint: fingerprint)
    }

    @Test func questionsWaitTheirTurn() {
        let p = Prompts()
        var answers: [String] = []
        for (id, name) in [(1, "a"), (2, "b"), (1, "c")] as [(UInt64, String)] {
            p.ask(about: clash(id, name), host: "h") { answers.append("\(name) \($0.action)") }
        }
        #expect(p.conflict?.conflict.name == "a")
        let first = p.conflict
        first?.answer(ConflictReply(action: .replace, applyToAll: false))
        first?.answer(ConflictReply(action: .replace, applyToAll: false))
        #expect(answers == ["a replace"] && p.conflict?.conflict.name == "b", "a double click answers once")
        p.withdraw(transfer: 1)
        #expect(answers == ["a replace", "c skip"] && p.conflict?.conflict.name == "b")
        p.conflict?.answer(ConflictReply(action: .keepBoth, applyToAll: false))
        #expect(answers.last == "b keepBoth" && p.conflict == nil)
    }

    @Test func accessQuestionsEndWithTheirTransfer() {
        let p = Prompts()
        var answers: [String] = []
        for id in [1, 2, 3] as [UInt64] {
            p.ask(aboutAccessTo: "/b/f", message: "m", transfer: id) { answers.append("\(id) \($0)") }
        }
        p.access?.answer(true)
        p.withdraw(transfer: 3)
        p.withdrawAll()
        #expect(answers == ["1 true", "3 false", "2 false"] && p.access == nil)
    }

    /// Every save would ask the same otherwise. A no, or another reason, is asked again.
    @Test func anEditedFileAsksOnceAboutItsAccessList() {
        let p = Prompts()
        var answers: [Bool] = []
        let ask = { (message: String, activity: AccessPrompt.Activity) in
            p.ask(aboutAccessTo: "/b/f", message: message, transfer: 1, during: activity) { answers.append($0) }
        }
        #expect(ask("denied", .edit("/copy")))
        p.access?.answer(false)
        #expect(ask("denied", .edit("/copy")))
        p.access?.answer(true)
        #expect(!ask("denied", .edit("/copy")) && answers == [false, true, true] && p.access == nil)
        #expect(ask("public", .edit("/copy")) && ask("denied", .edit("/other")) && ask("denied", .upload) && ask("denied", .upload))
    }

    @Test func oneAnswerPerServer() async {
        let p = Prompts()
        let asked = ["x", "y", "x"].map { host in Task { await p.askToTrust(key(host)) } }
        let changed = Task { await p.askToTrust(key("x", "other")) }
        for _ in 0..<50 { await Task.yield() }
        while let q = p.hostKey { q.answer(q.key.host == "x" && q.key.fingerprint == "f") }
        var got: [Bool] = []
        for t in asked { got.append(await t.value) }
        #expect(got == [true, false, true])
        #expect(await changed.value == false, "another key is another question")
    }

    @Test func theNetworkComesBack() async {
        let t = TestApp()
        let b = await t.browser(on: server("s"))
        let old = t.connector.last("s")
        t.connector.make = { _ in throw HopError.Connection(message: "offline") }
        old?.alive = false
        await eventually("noticed") { b.lost != nil }
        t.network.changed?(false)
        #expect(!t.app.online && t.queue.calls.last == "online false")
        b.networkChanged(online: false)
        t.connector.make = { FakeConnection($0, ["/home": []]) }
        t.network.changed?(true)
        #expect(t.app.networkChanges == 2 && t.queue.calls.last == "online true")
        b.networkChanged(online: true)
        await eventually("reconnected without the wait", within: 2) { b.lost == nil }
    }

    @Test func aDeadConnectionShowsAfterWaking() async {
        let t = TestApp()
        let b = await t.browser(on: server("s"))
        t.connector.last("s")?.error = .Connection(message: "gone")
        b.networkChanged(online: true)
        await eventually("noticed", within: 1) { b.lost != nil }
    }

    @Test func aWaitingTransferIsStillGoing() {
        let t = TestApp(), c = t.app.transfers
        c.apply(transfer(1, .running)); c.apply(transfer(1, .waiting(message: "No network.")))
        #expect(c.active.count == 1 && c.completed == 0 && t.app.toasts.all.isEmpty)
        c.togglePause(c.all[0])
        #expect(t.queue.calls.last == "pause 1")
    }

    @Test func oldOpenedFilesGo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opened-\(UUID().uuidString)")
        let kept = dir.appendingPathComponent("mine"), copy = dir.appendingPathComponent(UUID().uuidString)
        for d in [kept, copy] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: d.appendingPathComponent("f"))
        }
        MacWorkspace.clearOldOpenedFiles(in: dir)
        #expect(FileManager.default.fileExists(atPath: copy.path))
        MacWorkspace.clearOldOpenedFiles(in: dir, now: Date().addingTimeInterval(8 * 24 * 3600))
        #expect(!FileManager.default.fileExists(atPath: copy.path) && FileManager.default.fileExists(atPath: kept.path))
        try FileManager.default.removeItem(at: dir)
    }
}
