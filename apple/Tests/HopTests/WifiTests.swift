import Foundation
import Testing
@testable import Hop

/// Turns this Mac's Wi-Fi off and on during real transfers. Run with scripts/test-wifi.sh.
@MainActor
@Suite("Real Wi-Fi", .enabled(if: ProcessInfo.processInfo.environment["HOP_WIFI_TEST"] != nil))
struct WifiTests {
    struct Setup: Decodable { let host, home, device: String; let ports: [String: UInt16] }

    final class Reports: TransferObserver, @unchecked Sendable {
        private let lock = NSLock()
        private var all: [UInt64: [TransferUpdate]] = [:]
        func onUpdate(update: TransferUpdate) { lock.withLock { all[update.id, default: []].append(update) } }
        func onSaved(transferId: UInt64, file: FileEntry) {}
        func onConflict(conflict: TransferConflict) -> ConflictReply { ConflictReply(action: .replace, applyToAll: true) }
        func onAccessLost(transferId: UInt64, file: String, message: String) -> Bool { false }
        subscript(id: UInt64) -> [TransferUpdate] { lock.withLock { all[id] ?? [] } }
        func bytes(_ ids: [UInt64]) -> UInt64 { ids.reduce(0) { $0 + (self[$1].last?.bytesDone ?? 0) } }
        func ended(_ id: UInt64) -> Bool {
            switch self[id].last?.state { case .done, .failed, .cancelled: true; default: false }
        }
    }

    @discardableResult
    private func run(_ tool: String, _ arguments: String...) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/" + tool)
        p.arguments = arguments
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func wifi(_ on: Bool, _ s: Setup) throws { try run("networksetup", "-setairportpower", s.device, on ? "on" : "off") }

    @Test(.timeLimit(.minutes(4))) func transfersOutliveIt() async throws {
        let s = try JSONDecoder().decode(Setup.self, from: Data(ProcessInfo.processInfo.environment["HOP_WIFI_TEST"]!.utf8))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hop-wifi-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var dice = SystemRandomNumberGenerator()
        let data = Data((0..<(3 << 20)).flatMap { _ in withUnsafeBytes(of: dice.next()) { Array($0) } }) // 24 MB
        let file = dir.appendingPathComponent("wifi.bin")
        try data.write(to: file)

        let reports = Reports(), queue = TransferQueue(observer: reports, maxConcurrent: 4), network = MacNetwork()
        var seen: [Bool] = []
        network.watch { online in
            seen.append(online)
            queue.networkChanged(online: online)
        }
        let limit: UInt64 = 6 << 20
        queue.setOptions(options: TransferOptions(conflict: .replace, skip: [], keepDates: true, uploadLimit: limit, downloadLimit: limit, fileMode: nil, dirMode: nil, modeRules: []))

        // Not S3: beyond this computer itself, Hop only speaks to it encrypted, and the test server's certificate isn't trusted.
        let kinds: [(TransferProtocol, String, String)] = [(.sftp, "sftp", "/"), (.ftp, "ftp", "/"), (.webDav, "dav", "/dav")]
        let sites = kinds.map { kind, name, home in
            Site(id: name, name: name, protocol: kind, host: s.host, port: s.ports[name]!, username: "tester", auth: .password, remotePath: home, localPath: "", folder: "", region: "eu-west-1")
        }
        let secret = "hop-test-pw"
        // As a pane does before any transfer: asks about the SSH server's key.
        for site in sites { await (try connect(site: site, secret: secret, verifier: HostKeyBridge { _ in true })).close() }

        for (up, away) in [(true, 12.0), (false, 1.0)] {
            seen = []
            let ids = sites.map { site in
                up ? queue.upload(site: site, secret: secret, localPaths: [file.path], remoteDir: site.remotePath)[0]
                   : queue.download(site: site, secret: secret, entries: [FileEntry(name: "wifi.bin", path: site.remotePath == "/" ? "/wifi.bin" : site.remotePath + "/wifi.bin", isDir: false, isSymlink: false, size: UInt64(data.count), modified: nil, permissions: nil)],
                                    localDir: { let d = dir.appendingPathComponent(site.id); try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true); return d.path }())[0]
            }
            await eventually("some of it is across", within: 30) { reports.bytes(ids) > 18 << 20 }
            let start = Date()
            try wifi(false, s)
            try? await Task.sleep(for: .seconds(away))
            try wifi(true, s)
            let back = Date()
            var address = ""
            await eventually("Wi-Fi is back", within: 60) { address = (try? run("ipconfig", "getifaddr", s.device)) ?? ""; return !address.isEmpty }
            print("WIFI address back after \(String(format: "%.1f", Date().timeIntervalSince(back))) s")
            try #require(address == s.host, "the router gave this Mac another address, so the test servers are gone: run it again")
            await eventually("all end", within: 100) { ids.allSatisfy(reports.ended) }
            print("WIFI \(up ? "up" : "down"): off \(String(format: "%.1f", back.timeIntervalSince(start))) s, all done \(String(format: "%.1f", Date().timeIntervalSince(back))) s after it was switched on; the watcher said \(seen)")
            #expect(seen.contains(false) && seen.last == true, "the app noticed")
            for (id, site) in zip(ids, sites) {
                var states = reports[id].map(\.state)
                states = states.enumerated().filter { $0.offset == 0 || states[$0.offset - 1] != $0.element }.map(\.element)
                print("WIFI   \(site.id): \(states)")
                #expect(states.last == .done, "\(site.id)")
                if !up {
                    #expect(try Data(contentsOf: dir.appendingPathComponent("\(site.id)/wifi.bin")) == data, "\(site.id) came back different")
                }
            }
        }
    }
}
