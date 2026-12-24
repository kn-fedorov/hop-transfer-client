import AppKit
import SwiftUI
import Testing
@testable import Hop

/// Full Disk Access, all pretended: nothing here looks at this Mac or opens System Settings.
@MainActor
@Suite("Full Disk Access", .serialized)
struct FolderAccessTests {
    @Test func whatOpeningAFileTells() {
        func access(_ answers: Int32...) -> Bool? {
            var left = answers
            return MacWorkspace.access(to: answers.map(String.init)) { _ in left.removeFirst() }
        }
        #expect(access(0) == true && access(EPERM) == false)
        #expect(access(ENOENT, 0) == true && access(ENOENT, EPERM) == false, "the next file answers")
        #expect(access(EPERM, 0) == false, "the first answer counts")
        #expect(access(ENOENT, EACCES) == nil && access() == nil)
    }

    @Test func asksOnlyWhenItIsMissing() async {
        for (access, asking, expected) in [(false, true, true), (false, false, false), (true, true, false), (nil, true, false)] as [(Bool?, Bool, Bool)] {
            let t = TestApp()
            t.workspace.access = access
            t.preferences.asksForFolderAccess = asking
            await t.app.folderAccess.check()
            #expect(t.app.folderAccess.asks == expected && t.app.folderAccess.isOn == access)
        }
    }

    @Test func asksOncePerLaunch() async {
        let t = TestApp(), access = t.app.folderAccess
        t.workspace.access = false
        await access.check()
        access.answer(openSettings: false, neverAgain: false)
        #expect(!access.asks && t.preferences.asksForFolderAccess && t.workspace.calls.isEmpty)
        await access.check()
        #expect(!access.asks, "coming to the front doesn't ask again")
        // Not known when Hop opened, so not this time either.
        let u = TestApp()
        await u.app.folderAccess.check()
        u.workspace.access = false
        await u.app.folderAccess.check()
        #expect(!u.app.folderAccess.asks && u.app.folderAccess.isOn == false)
    }

    @Test func bothButtonsKeepTheChoice() async {
        for settings in [false, true] {
            let t = TestApp()
            t.workspace.access = false
            await t.app.folderAccess.check()
            t.app.folderAccess.answer(openSettings: settings, neverAgain: true)
            #expect(!t.app.folderAccess.asks && !t.preferences.asksForFolderAccess)
            #expect(t.workspace.calls == (settings ? ["folderAccess"] : []))
        }
    }

    @Test func resettingWarningsAsksAgain() throws {
        let name = "hop-tests-\(UUID().uuidString)", store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let p = UserPreferences(store: store)
        #expect(p.asksForFolderAccess)
        p.setAsksForFolderAccess(false)
        #expect(!p.asksForFolderAccess)
        p.resetWarnings()
        #expect(p.asksForFolderAccess)
    }

    @Test func aResetDoesNotAskTwice() async throws {
        for seen in [false, true] {
            let t = TestApp(passcode: "1234")
            t.workspace.access = false
            await t.app.folderAccess.check()
            if seen { t.app.folderAccess.wasShown() }
            try await t.app.reset()
            #expect(t.app.folderAccess.asks == !seen)
        }
    }

    // MARK: On the window

    private func open(_ t: TestApp) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1200, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ContentView().environment(t.app))
        window.orderBack(nil)
        return window
    }

    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
    }

    @Test func waitsForThePasscodeAndComesBackAfterLocking() async {
        let t = TestApp(passcode: "1234")
        t.workspace.access = false
        let window = open(t)
        defer { close(window) }
        await eventually("looked") { t.app.folderAccess.asks }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(window.attachedSheet == nil, "not while locked")
        await t.app.lock.unlock(with: "1234")
        await eventually("asks") { window.attachedSheet != nil }
        t.app.lock.lock()
        await eventually("locking takes it away") { window.attachedSheet == nil }
        await t.app.lock.unlock(with: "1234")
        await eventually("asks again, as nobody answered") { window.attachedSheet != nil }
        t.app.folderAccess.answer(openSettings: false, neverAgain: false)
        await eventually("answered") { window.attachedSheet == nil }
        t.app.lock.lock()
        await t.app.lock.unlock(with: "1234")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(window.attachedSheet == nil)
    }

    @Test func onlyTheFirstWindowAsks() async {
        let t = TestApp()
        t.workspace.access = false
        let first = open(t)
        defer { close(first) }
        await eventually("asks") { first.attachedSheet != nil }
        let second = open(t)
        defer { close(second) }
        try? await Task.sleep(for: .milliseconds(200))
        #expect(second.attachedSheet == nil)
        // Back from System Settings with access.
        let delegate = AppDelegate()
        delegate.app = t.app
        t.workspace.access = true
        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        await eventually("closes by itself") { first.attachedSheet == nil }
        #expect(t.app.folderAccess.isOn == true && t.preferences.asksForFolderAccess)
    }

    @Test func givesWayToOtherSheets() async throws {
        let t = TestApp()
        t.workspace.access = false
        let window = open(t)
        defer { close(window) }
        await eventually("asks") { window.attachedSheet != nil }
        let mine = window.attachedSheet
        async let trusted = t.app.prompts.askToTrust(HostKeyInfo(host: "h", port: 22, keyType: "k", fingerprint: "f"))
        await eventually("the host key takes its place") { window.attachedSheet != nil && window.attachedSheet !== mine }
        let other = window.attachedSheet
        try await Task.sleep(for: .milliseconds(300))
        #expect(window.attachedSheet === other, "and keeps it")
        t.app.prompts.hostKey?.answer(false)
        #expect(await trusted == false)
        await eventually("then it asks again") { window.attachedSheet != nil && window.attachedSheet !== other }
        #expect(t.app.folderAccess.asks)
    }

    /// A sheet that only a pane knows about.
    @Test func waitsForAPanesOwnSheet() async throws {
        let t = TestApp()
        t.workspace.access = false
        t.workspace.holdsAccess = true
        let window = open(t)
        defer { close(window) }
        await eventually("the pane") { t.app.firstWindow?.browser.local?.loading == false }
        let pane = try #require(t.app.firstWindow?.browser.local)
        pane.newFolderRequest += 1
        await eventually("the new folder sheet") { window.attachedSheet != nil }
        let other = window.attachedSheet
        t.workspace.holdsAccess = false
        await eventually("looked") { t.app.folderAccess.asks }
        try await Task.sleep(for: .milliseconds(200))
        #expect(window.attachedSheet === other)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: other?.windowNumber ?? 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        #expect(other?.performKeyEquivalent(with: escape) == true)
        await eventually("now it asks") { window.attachedSheet != nil && window.attachedSheet !== other }
    }
}
