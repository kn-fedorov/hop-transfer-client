import Foundation
import Testing
@testable import Hop

/// Test connection against real servers on this Mac. Needs HOP_TEST_PYTHON, which `scripts/test.sh app` sets.
@MainActor
@Suite("Test connection, real servers", .serialized, .enabled(if: ProcessInfo.processInfo.environment["HOP_TEST_PYTHON"] != nil))
struct RealServerTests {
    /// The servers stop when their input closes.
    final class Servers {
        let ports: [String: UInt16]
        let dir: URL
        private let process = Process(), input = Pipe()

        init() throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("hop-real-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let output = Pipe(), root = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../").standardized
            process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOP_TEST_PYTHON"]!)
            process.arguments = [root.appendingPathComponent("tests/servers/servers.py").path, dir.path]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            var line = Data()
            while !line.contains(10), case let more = output.fileHandleForReading.availableData, !more.isEmpty { line += more }
            ports = try JSONDecoder().decode([String: UInt16].self, from: line)
        }

        deinit {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func test(_ site: Site, _ secret: String?, trust: Bool = true) async -> ConnectionTest {
        let test = ConnectionTest(connector: EngineConnector(verifier: HostKeyBridge { _ in trust }))
        test.run(site, secret: secret)
        await eventually("an answer from \(site.name)", within: 40) { !test.running }
        return test
    }

    @Test(.timeLimit(.minutes(2))) func tellsWhatIsRightAndWrong() async throws {
        let servers = try Servers(), good = "hop-test-pw"
        func site(_ kind: TransferProtocol, _ name: String, _ folder: String = "") throws -> Site {
            var s = server(name, protocol: kind, port: try #require(servers.ports[name]))
            (s.host, s.username, s.remotePath) = ("127.0.0.1", "tester", folder)
            return s
        }
        let sftp = try site(.sftp, "sftp"), ftp = try site(.ftp, "ftp"), dav = try site(.webDav, "dav", "/dav")

        #expect(await test(sftp, good, trust: false).state == .failed("Not connected, because you didn’t trust the server’s key.", nil))
        for s in [sftp, ftp, dav] {
            #expect(await test(s, good).state == .worked("Connection works. Signed in as tester."), "\(s.name)")
            #expect(await test(s, "wrong").wrongField == .secret, "\(s.name)")

            var away = s
            away.remotePath = s.remotePath + "/not-there"
            #expect(await test(away, good).wrongField == .remoteFolder, "\(s.name)")

            var closed = s
            closed.port = 1
            #expect(await test(closed, good).wrongField == .port, "\(s.name)")

            var nowhere = s
            nowhere.host = "no-such-server.invalid"
            #expect(await test(nowhere, good).wrongField == .server, "\(s.name)")
        }
        var key = sftp
        key.auth = .privateKey(path: "/not/there")
        #expect(await test(key, nil).wrongField == .key)
    }
}
