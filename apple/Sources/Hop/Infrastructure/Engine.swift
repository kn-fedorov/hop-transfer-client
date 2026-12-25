import Foundation

// The Rust engine, behind the app's ports.

/// The app's own lists, in Hop's container.
enum Kept {
    static func load<T: Decodable>(_ type: T.Type, _ kind: DataKind) -> T? {
        guard let data = try? loadAppData(kind: kind) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func save(_ value: some Encodable, _ kind: DataKind) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? saveAppData(kind: kind, data: data)
    }
}

struct SavedRules: RuleStore {
    func all() -> [Rule] { Kept.load([Rule].self, .rules) ?? Rule.starter }
    func replaceAll(_ rules: [Rule]) { Kept.save(rules, .rules) }
}

struct EngineServers: ServerStore {
    func all() throws -> [Site] { try loadSites() }
    func exported(at path: String) throws -> [Site] { try exportedSites(path: path) }
    func replaceAll(_ sites: [Site]) throws { try saveSites(sites: sites) }
    func export(_ sites: [Site], to path: String) throws { try exportSites(path: path, sites: sites) }
    // The previous sidebar stored a mix of folder names and server IDs.
    private struct LegacySidebar: Decodable {
        enum Pin: Decodable {
            case folder(String)
            case server(String)
        }
        let folders: [String]
        let pins: [Pin]
    }

    func sidebar() -> ServerSidebarData {
        if let current = Kept.load(ServerSidebarData.self, .folders) { return current }
        if let legacy = Kept.load(LegacySidebar.self, .folders) {
            return ServerSidebarData(folders: legacy.folders, pins: legacy.pins.compactMap {
                guard case .server(let id) = $0 else { return nil }
                return id
            })
        }
        return ServerSidebarData(folders: Kept.load([String].self, .folders) ?? [])
    }

    func saveSidebar(_ data: ServerSidebarData) throws {
        try saveAppData(kind: .folders, data: JSONEncoder().encode(data))
    }
}

/// Secrets go straight to the Keychain.
struct EngineSecrets: SecretStore {
    func secret(for siteID: String) throws -> String? { try loadSecret(siteId: siteID) }
    func save(_ secret: String, for siteID: String) throws { try saveSecret(siteId: siteID, secret: secret) }
    func delete(for siteID: String) throws { try deleteSecret(siteId: siteID) }
}

/// The passcode's hash, in the Keychain too.
struct EnginePasscode: PasscodeStore {
    let rules = passcodeRules()
    func isSet() throws -> Bool { try passcodeIsSet() }
    func wait() throws -> UInt64 { try passcodeWait() }
    // The same letters can be typed as different characters on different keyboards.
    func attempt(_ code: String) throws -> PasscodeAnswer { try tryPasscode(code: code.precomposedStringWithCanonicalMapping) }
    func save(_ code: String) throws { try setPasscode(code: code.precomposedStringWithCanonicalMapping) }
    func remove() throws { try removePasscode() }
}

struct EngineData: SavedData {
    func reset() throws {
        // Settings Drift left behind, so that a later launch doesn't find them.
        if !SupportFolder.isElsewhere, !OldSettings.ofThisUser().removeDrifts() {
            throw HopError.Local(message: "Drift’s old settings couldn’t be removed.")
        }
        try resetHop()
    }
}

struct EngineKeys: KeyStore {
    func all() -> [SshKeyInfo] { listKeys() }
    func generate(name: String, kind: KeyKind, passphrase: String?) throws -> SshKeyInfo {
        try generateKey(name: name, kind: kind, passphrase: passphrase)
    }
    func importKey(at path: String) throws -> SshKeyInfo { try Hop.importKey(path: path) }
    func remove(at path: String) throws { try removeKey(path: path) }
}

struct EngineLog: LogStore {
    func lines() -> [LogLine] { connectionLog(host: nil) }
    func clear() { clearConnectionLog() }
}

struct EngineConnector: Connector {
    let verifier: HostKeyVerifier

    func connect(to site: Site, secret: String?) async throws -> ConnectionProtocol {
        try await Hop.connect(site: site, secret: secret, verifier: verifier)
    }

    func configure(timeout: UInt64, keepAlive: Bool) {
        setConnectionSettings(timeoutSecs: timeout, keepAlive: keepAlive)
    }
}

/// Receives progress on engine threads and hands it to the main actor.
final class TransferBridge: TransferObserver, @unchecked Sendable {
    /// Set once, before the first transfer starts.
    @MainActor var update: ((TransferUpdate) -> Void)?
    @MainActor var saved: ((UInt64, FileEntry) -> Void)?
    @MainActor var ask: ((TransferConflict, @escaping (ConflictReply) -> Void) -> Void)?

    @MainActor var askAboutAccess: ((UInt64, String, String, @escaping (Bool) -> Void) -> Void)?

    func onUpdate(update: TransferUpdate) {
        Task { @MainActor in self.update?(update) }
    }

    func onSaved(transferId: UInt64, file: FileEntry) {
        Task { @MainActor in self.saved?(transferId, file) }
    }

    /// Runs on an engine worker thread: waits for the user's answer on the main actor.
    func onConflict(conflict: TransferConflict) -> ConflictReply {
        wait(orElse: ConflictReply(action: .skip, applyToAll: false)) { answer in
            guard let ask = self.ask else { return false }
            ask(conflict, answer)
            return true
        }
    }

    /// The same, for a move that would lose who may open a file.
    func onAccessLost(transferId: UInt64, file: String, message: String) -> Bool {
        wait(orElse: false) { answer in
            guard let ask = self.askAboutAccess else { return false }
            ask(transferId, file, message, answer)
            return true
        }
    }

    /// Holds this thread until `ask` gets its answer. It returns false when there is nobody to ask.
    private func wait<T: Sendable>(orElse other: T, _ ask: @escaping @MainActor (@escaping (T) -> Void) -> Bool) -> T {
        let done = DispatchSemaphore(value: 0)
        let box = Box(other)
        Task { @MainActor in
            if !ask({ box.reply = $0; done.signal() }) { done.signal() }
        }
        done.wait()
        return box.reply
    }

    private final class Box<T>: @unchecked Sendable {
        var reply: T
        init(_ reply: T) { self.reply = reply }
    }
}

/// Passes a new SSH host key on, to be shown to the user.
final class HostKeyBridge: HostKeyVerifier, @unchecked Sendable {
    private let ask: @MainActor (HostKeyInfo) async -> Bool
    init(ask: @escaping @MainActor (HostKeyInfo) async -> Bool) { self.ask = ask }

    func trustNewHost(key: HostKeyInfo) async -> Bool { await ask(key) }
}
