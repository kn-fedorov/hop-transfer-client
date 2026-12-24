import Foundation
import Testing
@testable import Hop

/// The Connect window's Test connection button.
@MainActor
@Suite("Test connection")
struct ConnectionTestTests {
    let t = TestApp(sites: [server("shop")])

    private func run(_ site: Site, secret: String? = "pw") async -> ConnectionTest {
        let test = ConnectionTest(connector: t.connector)
        test.run(site, secret: secret)
        #expect(test.state == .testing("Connecting to \(site.host)…"))
        await eventually("an answer") { !test.running }
        return test
    }

    private func answer(_ error: HopError, for site: Site = server("shop"), secret: String? = "pw") async -> ConnectionTest {
        t.connector.make = { _ in throw error }
        return await run(site, secret: secret)
    }

    @Test func signsInOpensTheFolderAndHangsUp() async {
        let test = await run(server("shop"))
        #expect(test.state == .worked("Connection works. Signed in as me."))
        #expect(t.connector.last("shop")?.calls == ["list /home", "close"])
        #expect(t.connector.opened.count == 1 && t.connector.opened[0].secret == "pw")
    }

    @Test func savesNothing() async {
        _ = await run(server("new"))
        #expect(t.store.saved.map(\.id) == ["shop"])
        #expect(t.secrets.kept.isEmpty)
    }

    @Test func leavesOutTheUserNameWhenThereIsNone() async {
        var site = server("open", protocol: .ftp, port: 21)
        site.username = ""
        #expect(await run(site, secret: nil).state == .worked("Connection works."))
    }

    @Test func aFolderThatDoesNotOpenIsNamedAndTheConnectionCloses() async {
        t.connector.make = { FakeConnection($0) }
        var site = server("shop")
        site.remotePath = "/nope"
        let test = await run(site)
        #expect(test.wrongField == .remoteFolder)
        #expect(t.connector.last("shop")?.calls.last == "close")
    }

    @Test func pointsAtTheFieldToFix() async {
        let silent = await answer(.Connection(message: "Timed out connecting to shop.test:22."))
        #expect(silent.state == .failed("No answer from shop.test on port 22. Check the address.", .server))
        #expect(await answer(.Connection(message: "Could not connect to shop.test:22: Connection refused (os error 61)")).wrongField == .port)
        #expect(await answer(.Connection(message: "Could not connect to x:22: failed to lookup address information")).wrongField == .server)
        #expect(await answer(.Authentication(message: "the server rejected the user name or password.")).wrongField == .secret)
        #expect(await answer(.Authentication(message: "no"), for: server("shop", auth: .privateKey(path: "/k"))).wrongField == .key)
        #expect(await answer(.Authentication(message: "no"), for: server("shop", auth: .agent)).wrongField == .username)
        #expect(await answer(.Authentication(message: "the access key ID isn't known to this service."),
                             for: server("shop", protocol: .s3)).wrongField == .username)
        #expect(await answer(.HostKeyChanged(host: "shop.test", fingerprint: "SHA256:x", file: "/k", line: 3)).wrongField == .server)
    }

    @Test func otherFaultsKeepTheEnginesWords() async {
        let error = HopError.Connection(message: "The server does not support FTPS (explicit TLS).")
        #expect(await answer(error).state == .failed(describe(error), nil))
    }

    @Test func anEditClearsTheAnswerAndALateOneIsIgnored() async {
        let test = await run(server("shop"))
        test.clear()
        #expect(test.state == .idle)
        t.connector.delay = .milliseconds(60)
        test.run(server("shop"), secret: "pw")
        test.clear()
        await eventually("the late connection is closed") { t.connector.opened.count == 2 && t.connector.last("shop")?.calls.last == "close" }
        #expect(test.state == .idle)
    }

    @Test func aSecondTestReplacesTheFirst() async {
        t.connector.delay = .milliseconds(40)
        let test = ConnectionTest(connector: t.connector)
        test.run(server("slow"), secret: "pw")
        test.run(server("shop"), secret: "pw")
        await eventually("both are done") { t.connector.opened.count == 2 && !test.running }
        #expect(test.state == .worked("Connection works. Signed in as me."))
        #expect(t.connector.opened.allSatisfy { $0.connection?.calls.last == "close" })
    }

    @Test func badDetailsAreCaughtBeforeAnythingIsSent() {
        let test = ConnectionTest(connector: t.connector)
        test.fail("Enter a server address.", .server)
        #expect(test.state == .failed("Enter a server address.", .server))
        #expect(t.connector.opened.isEmpty)
    }

    @Test func closingIdleTabsDoesNotInterruptTheUser() async {
        let w = WindowModel(app: t.app)
        w.newTab()
        let idle = w.browser
        w.requestClose(idle)
        #expect(w.closing == nil && w.tabs.count == 1)
        w.newTab()
        w.browser.connect(to: server("shop"), secret: "pw")
        await eventually("connected") { w.browser.remote?.loading == false }
        w.requestClose(w.browser)
        #expect(w.closing == nil && w.tabs.count == 1 && w.browser.isEmpty)
    }

    @Test func closingDuringAFileChangeAsksFirst() async throws {
        let w = WindowModel(app: t.app)
        w.openServer(server("shop"), secret: "pw")
        await eventually("connected") { w.browser.remote != nil }
        let pane = try #require(w.browser.remote)
        t.connector.last("shop")?.writeDelay = .milliseconds(150)
        let change = Task { await pane.createFolder(named: "new") }
        await eventually("writing") { pane.pendingChanges == 1 }
        w.requestClose(w.browser)
        #expect(w.closing === w.browser && w.browser.remote != nil)
        w.closing = nil
        await change.value
        w.requestClose(w.browser)
        #expect(w.browser.isEmpty && w.closing == nil)
    }

    @Test func theChecksumIsShortenedInTheMiddle() {
        let whole = sha256Hex(Data("hop".utf8)), short = AboutView.shortened(whole)
        #expect(short.count == 33 && whole.hasPrefix(short.prefix(16)) && whole.hasSuffix(short.suffix(16)))
    }
}
