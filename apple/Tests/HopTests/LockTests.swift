import Foundation
import Testing
@testable import Hop

@MainActor
@Suite("Passcode lock")
struct LockTests {
    @Test func uninstallingRemovesDataBeforeTheApp() async throws {
        let t = TestApp(sites: [server("a")])
        t.secrets.kept = ["a": "pw"]
        t.installation.dataError = HopError.Local(message: "no")
        await #expect(throws: HopError.self) { try await t.app.uninstall() }
        #expect(t.installation.calls == ["data"], "the app stays while data is left")
        t.installation.dataError = nil
        t.installation.calls = []
        #expect(try await t.app.uninstall())
        #expect(t.installation.calls == ["data", "trash", "after"] && t.queue.calls.contains("shutDown"))
        #expect(t.store.saved.isEmpty && t.secrets.kept.isEmpty)
        t.installation.trashError = HopError.Local(message: "not yours")
        #expect(try await !t.app.uninstall())
        t.data.error = HopError.Local(message: "stuck")
        t.installation.calls = []
        await #expect(throws: HopError.self) { try await t.app.uninstall() }
        #expect(t.installation.calls.isEmpty)
    }

    @Test func opensLockedOnlyWithAPasscode() async {
        #expect(!TestApp().app.lock.isLocked)
        let t = TestApp(passcode: "1234"), lock = t.app.lock
        #expect(lock.isLocked && lock.isOn && lock.message == nil)
        await lock.unlock(with: "")
        #expect(lock.message == "Enter your passcode." && t.passcode.tries == 0, "nothing typed is no try")
        await lock.unlock(with: "4321")
        #expect(lock.isLocked && lock.message == "Wrong passcode. Try again.")
        lock.typed()
        #expect(lock.message == nil)
        await lock.unlock(with: "1234")
        #expect(!lock.isLocked)
        lock.lock()
        #expect(lock.isLocked)
    }

    @Test func anUnreadablePasscodeKeepsItShut() async {
        let store = FakePasscode()
        store.error = .Local(message: "no Keychain")
        let lock = AppLock(store: store, fingerprint: FakeFingerprint(), presence: FakePresence(), preferences: FakePreferences())
        #expect(lock.isLocked && lock.message == "no Keychain")
        await lock.unlock(with: "1234")
        #expect(lock.isLocked)
    }

    @Test func tooManyTriesStopEntryForAWhile() async {
        let t = TestApp(passcode: "1234", touchID: true), lock = t.app.lock
        t.passcode.waitAfterTries = 1
        for _ in 0..<5 { await lock.unlock(with: "no") }
        #expect(lock.isStopped && lock.message == "Too many tries. Try again in 1 minute.")
        lock.typed()
        #expect(lock.message != nil, "it stays until entry is back")
        await lock.unlock(with: "1234")
        #expect(lock.isLocked && t.passcode.tries == 5, "not even looked at")
        await eventually("entry is back") { !lock.isStopped && lock.message == nil }
        await lock.unlock(with: "1234")
        #expect(!lock.isLocked)
        // Guessing in Settings counts just the same, and Touch ID gets past it.
        for _ in 0..<5 { _ = await lock.turnOff("no") }
        #expect(lock.isStopped && lock.isOn)
        lock.lock()
        #expect(lock.message == lock.rules.tooMany)
        await lock.unlockWithTouchID()
        #expect(!lock.isLocked)
    }

    @Test func aWaitSurvivesReopening() {
        let store = FakePasscode()
        store.code = "1234"
        store.waiting = 40
        let lock = AppLock(store: store, fingerprint: FakeFingerprint(), presence: FakePresence(), preferences: FakePreferences())
        #expect(lock.isStopped && lock.message == lock.rules.tooMany)
    }

    @Test func turningOnChangingAndTurningOff() async {
        let t = TestApp(), lock = t.app.lock
        #expect(await lock.turnOn("123", confirm: "123") == PasscodeProblem(field: .new, text: "Use at least 4 characters."))
        #expect(await lock.turnOn("1234", confirm: "1235") == PasscodeProblem(field: .confirm, text: "The passcodes don’t match."))
        #expect(!lock.isOn && t.passcode.code == nil)
        #expect(await lock.turnOn("1234", confirm: "1234") == nil)
        #expect(lock.isOn && !lock.isLocked)
        #expect(await lock.change(from: "no", to: "abcd", confirm: "abcd") == PasscodeProblem(field: .current, text: "Wrong passcode. Try again."))
        #expect(t.passcode.code == "1234")
        #expect(await lock.change(from: "1234", to: "abcd", confirm: "abcd") == nil)
        lock.setAutoLock(.oneHour)
        lock.setUsesTouchID(true)
        #expect(await lock.turnOff("1234")?.field == .current)
        #expect(await lock.turnOff("abcd") == nil)
        #expect(!lock.isOn && t.passcode.code == nil)
        #expect(!t.preferences.unlocksWithTouchID && t.preferences.autoLock == .fiveMinutes, "a new passcode starts from the usual settings")
        lock.lock()
        #expect(!lock.isLocked, "⌘L does nothing without a passcode")
    }

    @Test func locksAfterTheMacWentUnused() async {
        let t = TestApp(passcode: "1234"), lock = t.app.lock
        await lock.unlock(with: "1234")
        // Unused for far longer, but Hop was opened just now.
        t.presence.unused = 4_000
        lock.setAutoLock(.oneMinute)
        #expect(!lock.isLocked)
        #expect(AutoLock.allCases.map(\.rawValue) == [0, 60, 300, 3600, 18000])
    }

    /// The timing itself, with a lock that was opened long enough ago.
    @Test func theIdleTimeCounts() async throws {
        let t = TestApp(passcode: "1234"), lock = t.app.lock
        await lock.unlock(with: "1234")
        lock.pretendOpened(ago: 10_000)
        t.presence.unused = 59.9
        lock.setAutoLock(.oneMinute)
        t.presence.unused = 10
        try await Task.sleep(for: .milliseconds(200))
        #expect(!lock.isLocked, "the Mac was used in the meantime")
        t.presence.unused = 59.9
        lock.setAutoLock(.oneMinute)
        t.presence.unused = 60
        await eventually("locked") { lock.isLocked }
        await lock.unlock(with: "1234")
        lock.pretendOpened(ago: 10_000)
        lock.setAutoLock(.off)
        #expect(!lock.isLocked)
    }

    @Test func timeAsleepCounts() async throws {
        let t = TestApp(passcode: "1234"), lock = t.app.lock
        await lock.unlock(with: "1234")
        lock.pretendOpened(ago: 10_000)
        t.presence.unused = 59.9
        lock.setAutoLock(.oneMinute)
        t.presence.sleeps?()
        t.presence.unused = 0 // the key that wakes the Mac
        t.presence.wakes?()
        #expect(!lock.isLocked, "a short nap")
        t.presence.unused = 59.9
        t.presence.sleeps?()
        t.presence.unused = 0
        try await Task.sleep(for: .milliseconds(150))
        t.presence.wakes?()
        #expect(lock.isLocked)
    }

    @Test func touchID() async {
        let t = TestApp(passcode: "1234", touchID: true), lock = t.app.lock
        t.fingerprint.right = false
        await lock.cameToFront()
        #expect(lock.isLocked && t.fingerprint.asked == 1)
        await lock.cameToFront()
        #expect(t.fingerprint.asked == 1, "its own window going away doesn't ask again")
        t.fingerprint.right = true
        await lock.unlockWithTouchID()
        #expect(!lock.isLocked)
        lock.lock()
        await lock.cameToFront()
        #expect(lock.isLocked && t.fingerprint.asked == 2, "locking by hand doesn't ask at once")
        // The passcode wins while the sensor waits.
        t.fingerprint.answers = false
        let waiting = Task { await lock.unlockWithTouchID() }
        await eventually("asking") { lock.asking }
        await lock.unlock(with: "1234")
        #expect(!lock.isLocked && t.fingerprint.cancelled > 0)
        t.fingerprint.answers = true
        await waiting.value
        // Off by default, and gone without a sensor.
        lock.setUsesTouchID(false)
        lock.lock()
        await lock.unlockWithTouchID()
        #expect(lock.isLocked && !lock.offersTouchID)
        #expect(!TestApp(passcode: "1234").app.lock.offersTouchID)
    }

    @Test func transfersGoOnButKeepQuiet() async {
        let t = TestApp(passcode: "1234"), site = server("shop")
        await t.app.lock.unlock(with: "1234")
        t.app.transfers.open(file("/srv/secret.pdf"), from: site, secret: nil)
        t.app.lock.lock()
        #expect(t.workspace.calls.contains("closePanels"))
        #expect(!t.queue.calls.contains { $0.hasPrefix("pause") || $0.hasPrefix("cancel") })
        for (id, end) in [(UInt64(1), TransferState.done), (2, .done), (3, .failed(message: "h.test said no to x.txt"))] {
            t.app.transfers.apply(transfer(id, .running, name: "x.txt"))
            t.app.transfers.apply(transfer(id, end, name: "x.txt"))
        }
        #expect(t.notifier.said == ["Upload complete", "Transfer failed"])
        #expect(!t.notifier.bodies.contains { $0.contains("x.txt") || $0.contains("h.test") || $0.contains("www") })
        #expect(!t.workspace.calls.contains { $0.hasPrefix("open") }, "a file opens once Hop does")
        await t.app.lock.unlock(with: "1234")
        #expect(t.workspace.calls.last == "open /opened/secret.pdf")
    }

    @Test func aResetOpensHopAsNew() async throws {
        let t = TestApp(sites: [server("shop", folder: "Work")], rules: [], passcode: "1234", touchID: true)
        t.secrets.kept = ["shop": "pw"]
        t.tags.servers = ["shop|/a": [.red]]
        t.app.servers.addFolder("Clients")
        t.app.servers.togglePin("shop")
        _ = try t.app.keys.generate(name: "k", kind: .ed25519, passphrase: "")
        t.app.transfers.apply(transfer(1, .running))
        t.app.transfers.apply(transfer(2, .done))

        t.data.error = .Local(message: "the Keychain is locked")
        await #expect(throws: HopError.self) { try await t.app.reset() }
        #expect(t.app.lock.isLocked && t.app.lock.isOn && t.app.servers.sites.count == 1 && t.app.resets == 0)

        t.data.error = nil
        try await t.app.reset()
        #expect(!t.app.lock.isLocked && !t.app.lock.isOn && t.app.resets == 1)
        #expect(t.app.servers.pins.isEmpty && t.store.data.pins.isEmpty)
        #expect(t.app.servers.sites.isEmpty && t.app.servers.folders.isEmpty && t.secrets.kept.isEmpty && t.keys.keys.isEmpty)
        #expect(t.tags.servers.isEmpty && t.rules.kept == Rule.starter && !t.preferences.unlocksWithTouchID)
        #expect(t.queue.calls.contains("cancelAll") && t.app.transfers.all.isEmpty)
        // The one that was running reports once more as it stops.
        #expect(!t.queue.calls.contains("forget 1"))
        t.app.transfers.apply(transfer(1, .cancelled))
        #expect(t.app.transfers.all.isEmpty && t.queue.calls.contains("forget 1"))
    }

    @Test func aResetAnswersOpenQuestions() async throws {
        let t = TestApp(passcode: "1234")
        async let trusted = t.app.prompts.askToTrust(HostKeyInfo(host: "h", port: 22, keyType: "k", fingerprint: "f"))
        await eventually("asked") { t.app.prompts.hostKey != nil }
        try await t.app.reset()
        #expect(await trusted == false)
    }
}

private extension AppLock {
    func pretendOpened(ago seconds: Double) { opened = .now - .seconds(seconds) }
}
