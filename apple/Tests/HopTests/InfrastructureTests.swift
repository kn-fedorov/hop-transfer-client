import Foundation
import Testing
@testable import Hop

/// The app's real adapters and the Rust engine behind them, on temporary files.
@MainActor
@Suite("Engine and Mac adapters", .serialized)
struct InfrastructureTests {
    let dir: URL

    init() throws {
        // scripts/test-app.sh sets this. Without it these would touch the real settings.
        try #require(ProcessInfo.processInfo.environment["HOP_HOME"] != nil, "run with scripts/test-app.sh")
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    @Test func serversAreSavedExportedAndImported() throws {
        let store = EngineServers(), sites = [server("a", protocol: .s3), server("b", auth: .privateKey(path: "~/k"), folder: "Wörk")]
        try store.replaceAll(sites)
        #expect(try store.all() == sites)
        let path = dir.appendingPathComponent("Hop Servers.json").path
        try store.export(sites, to: path)
        #expect(try store.exported(at: path) == sites)
        #expect(throws: HopError.self) { try store.exported(at: dir.path + "/missing.json") }
        #expect(throws: HopError.self) { try store.replaceAll([]); try Data("x".utf8).write(to: URL(fileURLWithPath: path)); _ = try store.exported(at: path) }
    }

    @Test func aPaneOnThisMac() async throws {
        try Data("hello".utf8).write(to: dir.appendingPathComponent("a.txt"))
        let c = try await EngineConnector(verifier: HostKeyBridge { _ in false }).connect(to: .thisMac, secret: nil)
        #expect(c.isLocal() && c.isAlive() && c.homePath() == NSHomeDirectory())
        let a = try #require(try await c.list(path: dir.path).first)
        #expect(a.name == "a.txt" && a.size == 5)
        #expect(try await c.duplicate(entry: a) == dir.path + "/a 2.txt")
        await #expect(throws: HopError.InvalidName(name: "a/b")) { try await c.rename(entry: a, newName: "a/b") }
        await #expect(throws: HopError.self) { try await c.rename(entry: a, newName: "a 2.txt") }
    }

    /// From Swift through the engine and back, with a clash answered on the way.
    @Test func aWholeTransfer() async throws {
        let to = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("old".utf8).write(to: to.appendingPathComponent("a.txt"))
        let bridge = TransferBridge(), prompts = Prompts(), toasts = Toasts(), t = TestApp()
        let center = TransferCenter(queue: TransferQueue(observer: bridge, maxConcurrent: 2), toasts: toasts, notifier: t.notifier, workspace: t.workspace)
        bridge.update = { center.apply($0) }
        bridge.ask = { c, answer in prompts.ask(about: c, host: "h", answer: answer) }
        center.upload([dir.path + "/a.txt"], to: to.path, on: .thisMac, secret: nil)
        await eventually("asked") { prompts.conflict != nil }
        #expect(prompts.conflict?.conflict.name == "a.txt")
        prompts.conflict?.answer(ConflictReply(action: .keepBoth, applyToAll: false))
        await eventually("done") { center.completed == 1 }
        #expect(toasts.all.map(\.title) == ["Upload complete"])
        #expect(try String(contentsOf: to.appendingPathComponent("a 2.txt"), encoding: .utf8) == "new")
        #expect(try String(contentsOf: to.appendingPathComponent("a.txt"), encoding: .utf8) == "old")
    }

    /// Showing the home folder must not make macOS ask about the folders in it.
    @Test func guardedFoldersAreLeftAlone() {
        for path in ["/u/Desktop", "/u/Documents", "/u/Downloads", "/u/Library/Containers/com.x", "/Volumes/Disk"] {
            #expect(SavedTags.asksFirst(path, home: "/u"), "\(path)")
        }
        for path in ["/u/Sites", "/u/Documents/a.txt", "/u/Library/Containers", "/other/Desktop", "/Volumes/Disk/a"] {
            #expect(!SavedTags.asksFirst(path, home: "/u"), "\(path)")
        }
    }

    @Test func keysAreMadeAndRemoved() throws {
        let keys = EngineKeys()
        let k = try keys.generate(name: "From Swift", kind: .ed25519, passphrase: nil)
        #expect(keys.all().contains { $0.path == k.path && $0.managed })
        try keys.remove(at: k.path)
        #expect(!keys.all().contains { $0.path == k.path })
    }

    @Test func finderTagsKeepOtherTags() throws {
        let f = dir.appendingPathComponent("f"), tags = SavedTags()
        try Data().write(to: f)
        try (f as NSURL).setResourceValue(["Work", "Red"], forKey: .tagNamesKey)
        #expect(tags.finderTags(at: f.path) == [.red])
        tags.setFinderTags([.blue], at: f.path)
        let names = try URL(fileURLWithPath: f.path).resourceValues(forKeys: [.tagNamesKey]).tagNames
        #expect(Set(names ?? []) == ["Work", "Blue"])
        tags.saveServerTags(["s|/a": [.green]])
        #expect(tags.serverTags() == ["s|/a": [.green]])
    }

    /// In a pretend Library folder, under an id no app has.
    @Test func uninstallingTakesHopsFilesOnly() throws {
        let fm = FileManager.default
        let top = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: top) }
        let library = top.appendingPathComponent("Library"), id = "test.hop.\(UUID().uuidString)", driftID = "test.drift.\(UUID().uuidString)"
        func put(_ path: String, _ text: String = "x") throws {
            let f = library.appendingPathComponent(path)
            try fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: f)
        }
        let whileQuitting = ["Preferences/\(id).plist", "Saved Application State/\(id).savedState/w", "Caches/\(id)/c", "HTTPStorages/\(id)/h"]
        let hops = ["Application Support/Hop/sites.json", "Application Support/Hop/keys/notes", "Caches/Hop/Opened/a/f",
                    "Application Support/Drift/sites.json", "Caches/Drift/Opened/a/f", "Preferences/\(driftID).plist", "Saved Application State/\(driftID).savedState/w"] + whileQuitting
        let others = ["Application Support/Hopper/a", "Caches/Other/c", "Preferences/\(id).other.plist"]
        for f in hops + others { try put(f) }
        try put("Logs/DiagnosticReports/Hop-1.ips", "{\"bundleID\":\"\(id)\"}\n{}")
        try put("Logs/DiagnosticReports/Drift-1.ips", "{\"bundleID\":\"\(driftID)\"}\n{}")
        try put("Logs/DiagnosticReports/Drift-2.ips", "{\"bundleID\":\"\(id)\"}\n{}")
        try put("Logs/DiagnosticReports/Hop-2.ips", "{\"bundleID\":\"another.Hop\"}\n{\"bundleID\":\"\(id)\"}")
        try put("../outside/key")
        try fm.createSymbolicLink(at: library.appendingPathComponent("Application Support/Hop/keys/link"), withDestinationURL: top.appendingPathComponent("outside/key"))
        func there(_ path: String) -> Bool { fm.fileExists(atPath: library.appendingPathComponent(path).path) }

        let mac = MacInstallation(app: top.appendingPathComponent("Hop.app"), id: id, driftID: driftID, library: library, otherHome: false)
        #expect(!mac.canUninstall, "the tests are not the app")
        try mac.removeData()
        for f in hops + ["Application Support/Hop", "Caches/Hop", "Application Support/Drift", "Caches/Drift", "Logs/DiagnosticReports/Hop-1.ips", "Logs/DiagnosticReports/Drift-1.ips"] { #expect(!there(f), "\(f)") }
        for f in others + ["Logs/DiagnosticReports/Hop-2.ips", "Logs/DiagnosticReports/Drift-2.ips", "../outside/key"] { #expect(there(f), "\(f)") }
        try mac.removeData()

        // What an app writes as it quits goes once it has.
        for f in whileQuitting { try put(f) }
        let running = Process()
        running.executableURL = URL(fileURLWithPath: "/bin/sleep")
        running.arguments = ["1"]
        try running.run()
        let cleaner = try mac.cleanUp(after: running.processIdentifier)
        Thread.sleep(forTimeInterval: 0.4)
        #expect(there(whileQuitting[0]), "it waits")
        running.waitUntilExit()
        cleaner.waitUntilExit()
        for f in whileQuitting { #expect(!there(f), "\(f)") }
        for f in others { #expect(there(f), "\(f)") }
    }

    @Test func settings() throws {
        // A path keeps the file out of ~/Library/Preferences, where an empty one would stay for good.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try #require(UserDefaults(suiteName: folder.appendingPathComponent("settings").path))
        let p = UserPreferences(store: store)
        #expect(p.transfers == TransferPreferences(conflict: .ask, skip: TransferPreferences.defaultSkip, keepDates: true, uploadLimit: 0,
                                                   downloadLimit: 0, fileMode: 0o644, dirMode: 0o755, maxConcurrent: 4))
        #expect(p.askBeforeDelete && p.notifyWhenDone && p.connectTimeout == 30)
        store.set("keepBoth", forKey: Pref.conflictPolicy)
        store.set(true, forKey: Pref.limitUpload); store.set(-3, forKey: Pref.uploadLimitMB)
        store.set("banana", forKey: Pref.fileMode); store.set(0, forKey: Pref.connectTimeout); store.set(0, forKey: Pref.maxConcurrent)
        #expect(p.transfers.conflict == .keepBoth && p.transfers.uploadLimit == 1_000_000 && p.transfers.fileMode == nil)
        #expect(p.connectTimeout == 5 && p.transfers.maxConcurrent == 4)
        store.set(false, forKey: Pref.askBeforeDelete)
        p.resetWarnings()
        #expect(p.askBeforeDelete && p.transfers.conflict == .ask)

    }

    /// Rules, folder names and tags are in Hop's container, not in the settings.
    @Test func ownListsAreInTheContainer() throws {
        let rules = SavedRules(), servers = EngineServers()
        #expect(rules.all().map(\.patterns) == Rule.starter.map(\.patterns))
        rules.replaceAll([])
        #expect(rules.all().isEmpty, "removing every rule sticks")
        try saveAppData(kind: .rules, data: Data("x".utf8))
        #expect(rules.all().count == 2, "a damaged list")
        #expect(servers.sidebar() == ServerSidebarData())
        try saveAppData(kind: .folders, data: JSONEncoder().encode(["Clients"]))
        var sidebar = servers.sidebar()
        #expect(sidebar.folders == ["Clients"])
        let legacy = #"{"folders":["Clients"],"pins":[{"folder":{"_0":"Clients"}},{"server":{"_0":"shop"}}]}"#
        try saveAppData(kind: .folders, data: Data(legacy.utf8))
        sidebar.pins = ["shop"]
        #expect(servers.sidebar() == sidebar)
        sidebar.rootOrder = [.folder("Clients"), .server("shop")]
        try servers.saveSidebar(sidebar)
        #expect(servers.sidebar() == sidebar)
        try servers.saveSidebar(ServerSidebarData())
        for name in ["rules.json", "folders.json"] {
            #expect(FileManager.default.fileExists(atPath: SupportFolder.url.appendingPathComponent(name).path))
        }
    }
}
