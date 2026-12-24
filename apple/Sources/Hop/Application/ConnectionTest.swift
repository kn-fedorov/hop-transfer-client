import Foundation
import Observation

/// Tries the details in the Connect window for real: signs in, opens the start folder, hangs up.
/// Nothing is saved and no tab opens.
@MainActor
@Observable
final class ConnectionTest {
    /// The detail to fix when a test fails.
    enum Field { case server, port, username, secret, key, region, remoteFolder }

    enum State: Equatable {
        case idle
        case testing(String)
        case worked(String)
        case failed(String, Field?)
    }

    private(set) var state = State.idle
    @ObservationIgnored private let connector: Connector
    @ObservationIgnored private var task: Task<Void, Never>?

    init(connector: Connector) { self.connector = connector }

    // MARK: Queries

    var running: Bool { if case .testing = state { true } else { false } }
    var wrongField: Field? { if case .failed(_, let field) = state { field } else { nil } }

    // MARK: Commands

    func run(_ site: Site, secret: String?) {
        clear()
        state = .testing("Connecting to \(Self.name(site))…")
        task = Task { [connector] in
            let result = await Self.attempt(site, secret, connector)
            if !Task.isCancelled { state = result }
        }
    }

    /// For details that can't work, found before anything is sent.
    func fail(_ text: String, _ field: Field) {
        clear()
        state = .failed(text, field)
    }

    /// An edit makes the result out of date, and so an answer still on its way.
    func clear() {
        task?.cancel()
        task = nil
        if state != .idle { state = .idle }
    }

    // MARK: The test

    private static func attempt(_ site: Site, _ secret: String?, _ connector: Connector) async -> State {
        let connection: ConnectionProtocol
        do { connection = try await connector.connect(to: site, secret: secret) } catch { return explain(error, site, secret) }
        let result: State
        do {
            _ = try await connection.list(path: connection.homePath())
            result = .worked(site.username.isEmpty ? "Connection works." : "Connection works. Signed in as \(site.username).")
        } catch {
            result = site.remotePath.isEmpty || error.isConnectionLost
                ? explain(error, site, secret)
                : .failed("Signed in, but \(site.remotePath) can’t be opened. Check the remote folder.", .remoteFolder)
        }
        await connection.close()
        return result
    }

    private static func name(_ site: Site) -> String { site.host.isEmpty ? "Amazon S3" : site.host }

    /// What went wrong in a line or two, and which detail to look at.
    private static func explain(_ error: Error, _ site: Site, _ secret: String?) -> State {
        let host = name(site), said = describe(error)
        func says(_ parts: String...) -> Bool { parts.contains { said.localizedCaseInsensitiveContains($0) } }
        switch error as? HopError {
        case .Authentication?:
            if site.protocol == .s3 {
                if says("access key ID") { return .failed("\(host) doesn’t know this access key ID.", .username) }
                if says("secret access key") { return .failed("The secret key is wrong.", .secret) }
                return .failed(said, nil)
            }
            if says("requires FTPS") { return .failed("This server needs encryption. Choose TLS.", nil) }
            switch site.auth {
            case .password:
                return .failed("\(host) didn’t accept the username or password.", .secret)
            case .privateKey:
                if says("Cannot load key") {
                    return secret == nil && says("encrypted") ? .failed("Enter the passphrase for this key.", .secret)
                        : .failed("Couldn’t open this key. Check the file and its passphrase.", .key)
                }
                return .failed("\(host) didn’t accept this key for \(site.username).", .key)
            case .agent:
                return .failed("\(host) didn’t accept any key from your SSH agent for \(site.username).", .username)
            }
        case .HostKeyRejected?:
            return .failed("Not connected, because you didn’t trust the server’s key.", nil)
        case .HostKeyChanged?:
            return .failed("The key of \(host) has changed since you trusted it. Connect to see the details.", .server)
        case .Connection?:
            if says("wrong region") { return .failed("This bucket is in another region. Check the region.", .region) }
            if says("Timed out connecting", "didn't answer in time") {
                return .failed("No answer from \(host) on port \(site.port). Check the address.", .server)
            }
            if says("refused") { return .failed("\(host) refused the connection on port \(site.port). Check the port.", .port) }
            if says("lookup", "nodename", "dns error") { return .failed("Can’t find \(host). Check the address.", .server) }
            if says("The folder ") { return .failed(said, .remoteFolder) }
            return .failed(said, nil)
        default:
            return .failed(said, nil)
        }
    }
}
