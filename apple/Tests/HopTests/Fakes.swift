import Foundation
import Testing
@testable import Hop

// The app's ports, pretended: each remembers what was asked of it.

func file(_ path: String, dir: Bool = false, size: UInt64 = 1) -> FileEntry {
    FileEntry(name: FilePath.leaf(of: path), path: path, isDir: dir, isSymlink: false, size: size, modified: nil, permissions: nil)
}

func server(_ id: String, protocol p: TransferProtocol = .sftp, port: UInt16 = 22, auth: AuthMethod = .password, folder: String = "") -> Site {
    Site(id: id, name: id, protocol: p, host: "\(id).test", port: port, username: "me", auth: auth, remotePath: "", localPath: "", folder: folder, region: "")
}

func transfer(_ id: UInt64, _ state: TransferState, _ direction: TransferDirection = .upload, file: String = "", name: String = "t", whole: Bool = true) -> TransferUpdate {
    TransferUpdate(id: id, name: name, destination: "/srv/www", host: "h.test", direction: direction, state: state, bytesDone: 0, bytesTotal: 10,
                   filesDone: 1, filesTotal: 2, bytesPerSecond: 0, currentFile: file, nextFiles: [], whole: whole)
}

/// Waits for something the models do in the background.
@MainActor
func eventually(_ what: Comment, within seconds: Double = 5, at place: SourceLocation = #_sourceLocation, _ done: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(done(), what, sourceLocation: place)
}

/// The models call their ports off the main thread, while tests read from it.
@propertyWrapper
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var value: Value
    init(wrappedValue: Value) { value = wrappedValue }
    var wrappedValue: Value {
        get { lock.withLock { value } }
        _modify { lock.lock(); defer { lock.unlock() }; yield &value }
        set { lock.withLock { value = newValue } }
    }
}

final class FakeConnection: ConnectionProtocol, @unchecked Sendable {
    let to: Site
    @Locked var folders: [String: [FileEntry]] = [:]
    @Locked var error: HopError? = nil
    @Locked var alive = true
    @Locked var calls: [String] = []

    init(_ site: Site, _ folders: [String: [FileEntry]] = [:]) {
        to = site
        _folders = Locked(wrappedValue: folders)
    }

    private func note(_ call: String) throws {
        calls.append(call)
        if let error { throw error }
    }
    func close() async { calls.append("close") }
    @Locked var writeDelay: Duration = .zero
    func createFolder(parent: String, name: String) async throws -> String {
        if writeDelay != .zero { try await Task.sleep(for: writeDelay) }
        try note("mkdir \(name)")
        return parent + "/" + name
    }
    func createFile(parent: String, name: String) async throws -> String {
        try note("touch \(name)")
        return parent + "/" + name
    }
    func delete(entries: [FileEntry]) async throws { try note("delete \(entries.map(\.path))") }
    func duplicate(entry: FileEntry) async throws -> String { try note("duplicate \(entry.name)"); return entry.path + " 2" }
    func homePath() -> String { "/home" }
    func isAlive() -> Bool { alive }
    func isLocal() -> Bool { to.protocol == .local }
    func list(path: String) async throws -> [FileEntry] {
        try note("list \(path)")
        guard let f = folders[path] else { throw HopError.Remote(message: "no \(path)") }
        return f
    }
    func putBack(items: [PutBack]) async throws { try note("back \(items.map { "\($0.left.path) to \($0.to)" })") }
    func removeUntouched(made: FileEntry) async throws { try note("remove \(made.path)") }
    /// What is in an item, by its path; else just the item. One list per call while there are more.
    @Locked var inItems: [String: [[FileEntry]]] = [:]
    func contents(entry: FileEntry) async throws -> [FileEntry] {
        try note("contents \(entry.path)")
        guard let lists = inItems[entry.path], let first = lists.first else { return [entry] }
        if lists.count > 1 { inItems[entry.path] = Array(lists.dropFirst()) }
        return first
    }
    func planSync(localRoot: String, remoteRoot: String, options: SyncOptions) async throws -> SyncPlan {
        try note("plan \(localRoot) \(remoteRoot)")
        return SyncPlan(localRoot: localRoot, remoteRoot: remoteRoot, items: [], unchanged: 3)
    }
    func rename(entry: FileEntry, newName: String) async throws { try note("rename \(entry.name) \(newName)") }
    /// Paths that this server can only move by copying.
    @Locked var slow: Set<String> = []
    func movesSlowly(entry: FileEntry) -> Bool { slow.contains(entry.path) }
    func moveTo(entry: FileEntry, folder: String) async throws -> String {
        try note("move \(entry.path) to \(folder)")
        return FilePath.joined(folder, entry.name)
    }
    @Locked var chmodDelay: Duration = .zero
    @Locked var chmodError: HopError? = nil
    @Locked private var chmods = 0
    @Locked var mostAtOnce = 0
    func setPermissions(entry: FileEntry, mode: UInt32) async throws {
        chmods += 1
        mostAtOnce = max(mostAtOnce, chmods)
        defer { chmods -= 1 }
        if chmodDelay != .zero { try await Task.sleep(for: chmodDelay) }
        try note("chmod \(entry.name) \(String(mode, radix: 8))")
        if let chmodError { throw chmodError }
    }
    @Locked var inside = PermissionReport(done: 5, failed: 0, links: 0, reason: nil, stopped: false, total: 5)
    /// So many items inside, one after another, for as long as the watcher lets it.
    @Locked var slowly: UInt64? = nil
    func setPermissionsInside(folder: FileEntry, to: PermissionsInside, watcher: PermissionWatcher) async throws -> PermissionReport {
        try note("chmod inside \(folder.name) \(String(to.folders, radix: 8)) \(String(to.files, radix: 8)) \(String(to.keptInFiles, radix: 8))")
        if let chmodError { throw chmodError }
        if let slowly {
            for n in 0..<slowly {
                if !watcher.goesOn(progress: PermissionProgress(done: n, failed: 0, found: slowly, foundAll: true)) {
                    return PermissionReport(done: n, failed: 0, links: 0, reason: nil, stopped: true, total: slowly)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        return inside
    }
    /// How long each folder takes a search, and the folders it can't read.
    @Locked var searchDelay: Duration = .zero
    @Locked var closed: Set<String> = []
    @Locked var searches = 0
    @Locked var mostSearches = 0
    @Locked var searchError: HopError? = nil
    func searchInside(folder: String, hidden: Bool, watcher: SearchWatcher) async throws -> SearchReport {
        searches += 1
        mostSearches = max(mostSearches, searches)
        defer { searches -= 1 }
        try note("search \(folder)\(hidden ? " hidden" : "")")
        var report = SearchReport(folders: 0, unread: 0, reason: nil, end: nil), waiting = [folder]
        while !waiting.isEmpty {
            let next = waiting.removeFirst()
            if searchDelay != .zero { try await Task.sleep(for: searchDelay) }
            if closed.contains(next) {
                report.unread += 1
                report.reason = "Cannot open \(next): permission denied."
                continue
            }
            let list = (folders[next] ?? []).filter { hidden || !$0.name.hasPrefix(".") }
            report.folders += 1
            waiting += list.filter { $0.isDir && !$0.isSymlink }.map(\.path)
            let on = watcher.found(items: watcher.matching(names: list.map(\.name)).map { list[Int($0)] }, folders: report.folders)
            if let searchError { throw searchError }
            if !on, !waiting.isEmpty { report.end = .stopped; break }
        }
        return report
    }
    func site() -> Site { to }
    func stat(path: String) async throws -> FileEntry {
        try note("stat \(path)")
        guard let f = folders[FilePath.parent(of: path)]?.first(where: { $0.path == path }) else { throw HopError.Remote(message: "no \(path)") }
        return f
    }
}

final class FakeConnector: Connector {
    @Locked var make: (Site) throws -> FakeConnection = { FakeConnection($0, ["/home": []]) }
    @Locked var opened: [(site: Site, secret: String?, connection: FakeConnection?)] = []
    @Locked var settings: [String] = []
    /// How long a server takes to answer, even when nobody is waiting any more.
    @Locked var delay: Duration = .zero

    func connect(to site: Site, secret: String?) async throws -> ConnectionProtocol {
        let wait = delay
        if wait > .zero { await Task.detached { try? await Task.sleep(for: wait) }.value }
        do {
            let c = try make(site)
            opened.append((site, secret, c))
            return c
        } catch {
            opened.append((site, secret, nil))
            throw error
        }
    }
    func configure(timeout: UInt64, keepAlive: Bool) { settings.append("\(timeout) \(keepAlive)") }
    func last(_ id: String) -> FakeConnection? { opened.last { $0.site.id == id }?.connection }
}

final class FakeQueue: TransferQueueProtocol, @unchecked Sendable {
    var calls: [String] = []
    var options: [String: TransferOptions] = [:]
    var next: UInt64 = 1
    var canRetry = true

    private func id() -> UInt64 { defer { next += 1 }; return next }
    func cancel(id: UInt64) { calls.append("cancel \(id)") }
    func cancelAll() { calls.append("cancelAll") }
    func download(site: Site, secret: String?, entries: [FileEntry], localDir: String) -> [UInt64] {
        calls.append("download \(entries.map(\.path)) to \(localDir) \(secret ?? "-")")
        return entries.map { _ in id() }
    }
    func networkChanged(online: Bool) { calls.append("online \(online)") }
    func forget(id: UInt64) { calls.append("forget \(id)") }
    func pause(id: UInt64) { calls.append("pause \(id)") }
    func pauseAll() { calls.append("pauseAll") }
    func resume(id: UInt64) { calls.append("resume \(id)") }
    func resumeAll() { calls.append("resumeAll") }
    func retry(id: UInt64) -> UInt64? { calls.append("retry \(id)"); return canRetry ? self.id() + 100 : nil }
    func shutDown() { calls.append("shutDown") }
    func setMaxConcurrent(n: UInt32) { calls.append("max \(n)") }
    func setOptions(options: TransferOptions) { self.options[""] = options }
    func setSiteOptions(siteId: String, options: TransferOptions) { self.options[siteId] = options }
    func sync(site: Site, secret: String?, plan: SyncPlan, name: String) -> UInt64 { calls.append(name); return id() }
    func moveItem(site: Site, secret: String?, entry: FileEntry, to: String) -> UInt64 {
        calls.append("move \(entry.path) to \(to) \(secret ?? "-")")
        return id()
    }
    func duplicate(site: Site, secret: String?, entry: FileEntry) -> UInt64 {
        calls.append("duplicate \(entry.path) \(secret ?? "-")")
        return id()
    }
    func copyInto(site: Site, secret: String?, entry: FileEntry, folder: String) -> UInt64 {
        calls.append("copy \(entry.path) into \(folder) \(secret ?? "-")")
        return id()
    }
    func uploadEdited(site: Site, secret: String?, localPath: String, opened: FileEntry) -> UInt64 {
        calls.append("edited \(localPath) to \(opened.path) \(opened.size) \(secret ?? "-")")
        return id()
    }
    func upload(site: Site, secret: String?, localPaths: [String], remoteDir: String) -> [UInt64] {
        calls.append("upload \(localPaths) to \(remoteDir) \(secret ?? "-")")
        return localPaths.map { _ in id() }
    }
}

final class FakeServers: ServerStore {
    var saved: [Site] = []
    var data = ServerSidebarData()
    var sidebarError: HopError?
    func sidebar() -> ServerSidebarData { data }
    func saveSidebar(_ value: ServerSidebarData) throws {
        if let sidebarError { throw sidebarError }
        data = value
    }
    var files: [String: [Site]] = [:]
    var error: HopError?
    func all() throws -> [Site] { if let error { throw error }; return saved }
    func exported(at path: String) throws -> [Site] {
        guard let f = files[path] else { throw HopError.Local(message: "not a list") }
        return f
    }
    func replaceAll(_ sites: [Site]) throws { if let error { throw error }; saved = sites }
    func export(_ sites: [Site], to path: String) throws { files[path] = sites }
}

final class FakeSecrets: SecretStore {
    var saveError: HopError?
    var kept: [String: String] = [:]
    func secret(for siteID: String) throws -> String? { kept[siteID] }
    func save(_ secret: String, for siteID: String) throws {
        if let saveError { throw saveError }
        kept[siteID] = secret
    }
    func delete(for siteID: String) throws { kept[siteID] = nil }
}

/// Follows the engine's rules without its slow hash, and with waits of the test's choosing.
final class FakePasscode: PasscodeStore, @unchecked Sendable {
    let rules = PasscodeRules(minLength: 4, maxTries: 5, waitSecs: 60)
    @Locked var code: String?
    @Locked var tries = 0
    @Locked var waiting: UInt64 = 0
    @Locked var waitAfterTries: UInt64 = 60
    @Locked var error: HopError?
    func isSet() throws -> Bool { if let error { throw error }; return code != nil }
    func wait() throws -> UInt64 { waiting }
    func attempt(_ code: String) throws -> PasscodeAnswer {
        if let error { throw error }
        if code == self.code { tries = 0; return .right }
        tries += 1
        return tries % 5 == 0 ? .wait(secs: waitAfterTries) : .wrong
    }
    func save(_ code: String) throws { if let error { throw error }; self.code = code }
    func remove() throws { if let error { throw error }; code = nil }
}

@MainActor
final class FakeFingerprint: Fingerprint {
    var available = false
    var right = true
    var asked = 0
    var cancelled = 0
    /// Holds the answer back until this is set.
    var answers = true
    nonisolated init() {}
    func isAvailable() -> Bool { available }
    func ask() async -> Bool {
        asked += 1
        while !answers { try? await Task.sleep(for: .milliseconds(5)) }
        return right
    }
    func cancel() { cancelled += 1 }
}

@MainActor
final class FakePresence: Presence {
    var unused: TimeInterval = 0
    var sleeps: (@MainActor () -> Void)?
    var wakes: (@MainActor () -> Void)?
    nonisolated init() {}
    func idle() -> TimeInterval { unused }
    func watch(sleeps: @escaping @MainActor () -> Void, wakes: @escaping @MainActor () -> Void) { self.sleeps = sleeps; self.wakes = wakes }
}

/// Empties the pretend stores, as the engine empties the real ones.
final class FakeData: SavedData, @unchecked Sendable {
    @Locked var error: HopError?
    @Locked var wipe: () -> Void = {}
    func reset() throws { if let error { throw error }; wipe() }
}

/// Never touches this Mac.
final class FakeInstallation: Installation, @unchecked Sendable {
    @Locked var calls: [String] = []
    @Locked var dataError: HopError?
    @Locked var trashError: HopError?
    let canUninstall = true
    func removeData() throws { calls.append("data"); if let dataError { throw dataError } }
    func trashApp() throws { calls.append("trash"); if let trashError { throw trashError } }
    func cleanUpAfterQuitting() throws { calls.append("after") }
}

final class FakeKeys: KeyStore {
    var keys: [SshKeyInfo] = []
    var passphrases: [String?] = []
    func all() -> [SshKeyInfo] { keys }
    func generate(name: String, kind: KeyKind, passphrase: String?) throws -> SshKeyInfo {
        passphrases.append(passphrase)
        let k = SshKeyInfo(name: name, path: "/keys/\(name)", algorithm: "Ed25519", fingerprint: "SHA256:x", publicKey: "ssh-ed25519 AAAA", encrypted: passphrase != nil, managed: true)
        keys.append(k)
        return k
    }
    func importKey(at path: String) throws -> SshKeyInfo { try generate(name: FilePath.leaf(of: path), kind: .ed25519, passphrase: nil) }
    func remove(at path: String) throws { keys.removeAll { $0.path == path } }
}

final class FakeLog: LogStore {
    var kept = [LogLine(timeMs: 0, host: "h.test", level: .command, message: "List /"), LogLine(timeMs: 1, host: "h.test", level: .error, message: "no")]
    func lines() -> [LogLine] { kept }
    func clear() { kept = [] }
}

final class FakeRules: RuleStore {
    var kept: [Rule] = []
    func all() -> [Rule] { kept }
    func replaceAll(_ rules: [Rule]) { kept = rules }
}

final class FakeTags: TagFiles {
    var finder: [String: [TagColor]] = [:]
    var servers: [String: [TagColor]] = [:]
    func finderTags(at path: String) -> [TagColor] { finder[path] ?? [] }
    func serverTags() -> [String: [TagColor]] { servers }
    func setFinderTags(_ tags: [TagColor], at path: String) { finder[path] = tags }
    func saveServerTags(_ tags: [String: [TagColor]]) { servers = tags }
}

final class FakePreferences: Preferences {
    var transfers = TransferPreferences(conflict: .ask, skip: [".DS_Store"], keepDates: true, uploadLimit: 0, downloadLimit: 0, fileMode: 0o644, dirMode: 0o755, maxConcurrent: 4)
    var connectTimeout: UInt64 = 30
    var keepAlive = true
    var showHidden = false
    var askBeforeDelete = true
    var downloadsOnDoubleClick = false
    var notifyWhenDone = true
    var uploadsEdits = true
    var autoLock = AutoLock.standard
    var unlocksWithTouchID = false
    var asksForFolderAccess = true
    func setAsksForFolderAccess(_ on: Bool) { asksForFolderAccess = on }
    func setAutoLock(_ after: AutoLock) { autoLock = after }
    func setUnlocksWithTouchID(_ on: Bool) { unlocksWithTouchID = on }
    func setSkipPatterns(_ patterns: [String]) { transfers.skip = patterns }
    func resetWarnings() { askBeforeDelete = true; asksForFolderAccess = true }
}

@MainActor
final class FakeWorkspace: Workspace {
    var calls: [String] = []
    var trashError: Error?
    func apps(for path: String) -> [AppChoice] { [] }
    func trustedKeysFile() -> String? { nil }
    func open(_ path: String) { calls.append("open \(path)") }
    func open(_ path: String, with app: URL) { calls.append("open \(path) with \(app.path)") }
    func reveal(_ paths: [String]) { calls.append("reveal \(paths)") }
    /// What Quick Look shows; nil while it is closed.
    var previewed: [String]?
    private var previewClosed: (@MainActor () -> Void)?
    func preview(_ paths: [String], closed: @escaping @MainActor () -> Void) {
        calls.append("preview \(paths)")
        (previewed, previewClosed) = (paths, closed)
    }
    func closePreview() {
        guard previewed != nil else { return }
        previewed = nil
        let closed = previewClosed
        previewClosed = nil
        MainActor.assumeIsolated { closed?() }
    }
    func makeReadOnly(_ path: String) { calls.append("readonly \(path)") }
    /// Where trashed files go; nil when macOS doesn't say.
    var trashFolder: String? = "/trash"
    func trash(_ path: String) throws -> String? {
        calls.append("trash \(path)")
        if let trashError { throw trashError }
        return trashFolder.map { FilePath.joined($0, FilePath.leaf(of: path)) }
    }
    /// Whether what is placed stays on its disk.
    var oneDisk = true
    func place(_ paths: [String], in folder: String, moving: Bool) async throws -> Bool {
        calls.append("\(moving ? "move" : "copy") \(paths) to \(folder)")
        if let trashError { throw trashError }
        return oneDisk
    }
    func move(_ path: String, to target: String) async throws { calls.append("move \(path) to \(target)") }
    /// Full Disk Access as the test wants it; nil for unknown.
    var access: Bool?
    /// Holds the answer back while set.
    var holdsAccess = false
    func hasFolderAccess() async -> Bool? {
        while holdsAccess { try? await Task.sleep(for: .milliseconds(5)) }
        return access
    }
    func openFolderAccess() { calls.append("folderAccess") }
    func closePanels() { calls.append("closePanels") }
    func copy(_ text: String) { calls.append("copy \(text)") }
    /// Numbers the folders, for tests that look at what is deleted.
    var numbersFolders = false
    private var folders = 0
    func makeOpeningFolder() -> String {
        guard numbersFolders else { return "/opened" }
        folders += 1
        return "/opened/\(folders)"
    }
    func discardCopy(_ path: String) { calls.append("discard \(path)") }
}

@MainActor
final class FakeClipboard: FileClipboard {
    var files: [String] = []
    var text: String?
    nonisolated init() {}
    func hasFiles() -> Bool { !files.isEmpty || text != nil }
    func paths() -> [String] { files }
    func mark() -> String? { text }
    func copy(_ paths: [String]) { (files, text) = (paths, nil) }
    func copy(mark: String) { (files, text) = ([], mark) }
}

/// Copies as a table: the test "saves" one by giving it another version.
@MainActor
final class FakeCopies: OpenedCopies {
    var list: [OpenedFile] = []
    var versions: [String: CopyVersion] = [:]
    var removed: [String] = []
    var error: HopError?
    var changed: (@MainActor () -> Void)?
    nonisolated init() {}
    func saved() throws -> [OpenedFile] { if let error { throw error }; return list }
    func version(of path: String) -> CopyVersion? { versions[path] }
    func save(_ files: [OpenedFile]) throws { list = files }
    func makeFolder() -> String { "/opened" }
    func remove(_ copy: String) -> Bool { removed.append(copy); versions[copy] = nil; return true }
    func watch(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
    /// An app saves the copy.
    func edit(_ path: String, _ n: Int) {
        versions[path] = CopyVersion(size: UInt64(n), seconds: n, nanoseconds: 0)
        changed?()
    }
}

@MainActor
final class FakeNotifier: Notifier {
    var said: [String] = []
    var bodies: [String] = []
    func notify(_ title: String, _ body: String) { said.append(title); bodies.append(body) }
}

@MainActor
final class FakeNetwork: Hop.Network {
    var changed: (@MainActor (Bool) -> Void)?
    func watch(_ changed: @escaping @MainActor (Bool) -> Void) { self.changed = changed }
}

/// A whole app on pretend ports.
@MainActor
struct TestApp {
    let connector = FakeConnector(), queue = FakeQueue(), store = FakeServers(), secrets = FakeSecrets(), keys = FakeKeys()
    let rules = FakeRules(), tags = FakeTags(), preferences = FakePreferences(), workspace = FakeWorkspace(), notifier = FakeNotifier(), log = FakeLog()
    let network = FakeNetwork(), copies: FakeCopies, clipboard = FakeClipboard()
    let passcode = FakePasscode(), fingerprint = FakeFingerprint(), presence = FakePresence(), data = FakeData(), installation = FakeInstallation()
    let app: AppModel

    init(sites: [Site] = [], rules kept: [Rule] = [], passcode code: String? = nil, touchID: Bool = false, copies: FakeCopies = FakeCopies()) {
        self.copies = copies
        store.saved = sites
        rules.kept = kept
        passcode.code = code
        fingerprint.available = touchID
        preferences.unlocksWithTouchID = touchID
        let toasts = Toasts()
        let servers = ServerLibrary(store: store, secrets: secrets)
        let transfers = TransferCenter(queue: queue, toasts: toasts, notifier: notifier, workspace: workspace)
        let opened = OpenedFiles(copies: copies, transfers: transfers, servers: servers, workspace: workspace, preferences: preferences, toasts: toasts, notifier: notifier)
        opened.settling = .milliseconds(5)
        app = AppModel(servers: servers, transfers: transfers, opened: opened,
                       keys: KeyLibrary(store: keys), rules: RuleLibrary(store: rules), tags: TagLibrary(files: tags), log: log,
                       prompts: Prompts(), toasts: toasts, preferences: preferences, workspace: workspace, clipboard: clipboard, connector: connector, network: network,
                       lock: AppLock(store: passcode, fingerprint: fingerprint, presence: presence, preferences: preferences), savedData: data, installation: installation)
        data.wipe = { [store, secrets, keys, passcode] in
            store.saved = []
            secrets.kept = [:]
            keys.keys.removeAll { $0.managed }
            passcode.code = nil
        }
    }

    /// A tab with this Mac on the left, and `site` on the right when given.
    func browser(on site: Site? = nil, secret: String? = "pw") async -> BrowserModel {
        let b = BrowserModel(app: app)
        await eventually("this Mac opens") { b.local?.loading == false }
        if let site {
            b.connect(to: site, secret: secret)
            await eventually("the server opens") { b.remote?.loading == false }
        }
        return b
    }
}
