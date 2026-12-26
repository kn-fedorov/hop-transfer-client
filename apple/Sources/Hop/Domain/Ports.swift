import Foundation

// What the app needs from the outside. Infrastructure provides these; the
// application layer uses nothing else. In each port the queries come first.

enum ServerItem: Codable, Hashable {
    case server(String)
    case folder(String)
}

struct TabBookmark: Codable, Equatable {
    let serverID: String?
    let name: String?
    let localPath: String?
    let remotePath: String?
    let reconnect: Bool
    let selected: Bool
    var leftServerID: String?
    var leftRemotePath: String?
}

struct ServerSidebarData: Codable, Equatable {
    var folders: [String] = []
    var pins: [String] = []
    // Absent in libraries saved before manual sorting.
    var rootOrder: [ServerItem]?
    var session: [TabBookmark]?
    // Absent before Hop 0.2.
    var favorites: [Favorite]?
}

protocol ServerStore {
    func all() throws -> [Site]
    func exported(at path: String) throws -> [Site]
    func sidebar() -> ServerSidebarData

    func replaceAll(_ sites: [Site]) throws
    func export(_ sites: [Site], to path: String) throws
    func saveSidebar(_ data: ServerSidebarData) throws
}

protocol SecretStore {
    func secret(for siteID: String) throws -> String?

    func save(_ secret: String, for siteID: String) throws
    func delete(for siteID: String) throws
}

/// The passcode. Only a slow hash of it is kept, so trying and saving take a moment.
protocol PasscodeStore: Sendable {
    var rules: PasscodeRules { get }
    /// An error means it isn't known.
    func isSet() throws -> Bool
    /// Seconds until a passcode can be tried again; 0 for now.
    func wait() throws -> UInt64

    func attempt(_ code: String) throws -> PasscodeAnswer
    func save(_ code: String) throws
    func remove() throws
}

/// Everything Hop itself saved.
protocol SavedData: Sendable {
    /// Removes servers, passwords, Hop's own keys, trusted servers and the passcode. No other file.
    func reset() throws
}

/// This copy of Hop, and what macOS and Hop keep for it outside the engine.
protocol Installation: Sendable {
    /// Whether Hop can remove itself: it runs as an app, on its usual data.
    var canUninstall: Bool { get }

    /// Removes settings, copies of opened files, caches and crash reports.
    func removeData() throws
    /// Moves the app to the Trash.
    func trashApp() throws
    /// Once Hop has quit, removes what macOS writes while it quits.
    func cleanUpAfterQuitting() throws
}

protocol KeyStore {
    func all() -> [SshKeyInfo]

    func generate(name: String, kind: KeyKind, passphrase: String?) throws -> SshKeyInfo
    func importKey(at path: String) throws -> SshKeyInfo
    func remove(at path: String) throws
}

protocol LogStore {
    func lines() -> [LogLine]

    func clear()
}

protocol RuleStore {
    func all() -> [Rule]

    func replaceAll(_ rules: [Rule])
}

protocol TagFiles {
    /// Colours Finder shows for a file on this Mac.
    func finderTags(at path: String) -> [TagColor]
    /// Tags on server files, by "site id|path".
    func serverTags() -> [String: [TagColor]]

    func setFinderTags(_ tags: [TagColor], at path: String)
    func saveServerTags(_ tags: [String: [TagColor]])
}

protocol Preferences {
    var transfers: TransferPreferences { get }
    var connectTimeout: UInt64 { get }
    var keepAlive: Bool { get }
    var showHidden: Bool { get }
    var askBeforeDelete: Bool { get }
    var downloadsOnDoubleClick: Bool { get }
    var notifyWhenDone: Bool { get }
    /// Whether files opened from a server go back there when they are saved.
    var uploadsEdits: Bool { get }
    var autoLock: AutoLock { get }
    var unlocksWithTouchID: Bool { get }
    var asksForFolderAccess: Bool { get }

    func setSkipPatterns(_ patterns: [String])
    func setAutoLock(_ after: AutoLock)
    func setUnlocksWithTouchID(_ on: Bool)
    func setAsksForFolderAccess(_ on: Bool)
    func resetWarnings()
}

protocol Connector {
    func connect(to site: Site, secret: String?) async throws -> ConnectionProtocol
    func configure(timeout: UInt64, keepAlive: Bool)
}

/// This Mac's connection to the network.
@MainActor
protocol Network {
    /// Calls `changed` when this Mac goes online or offline, joins another network, or
    /// wakes up, with whether it is online. Open connections may be dead by then.
    func watch(_ changed: @escaping @MainActor (Bool) -> Void)
}

/// Whether someone is using this Mac.
@MainActor
protocol Presence {
    /// Seconds since the keyboard, mouse or trackpad was last used, in any app.
    func idle() -> TimeInterval
    /// Calls `sleeps` just before the Mac sleeps and `wakes` after it.
    func watch(sleeps: @escaping @MainActor () -> Void, wakes: @escaping @MainActor () -> Void)
}

/// Touch ID.
@MainActor
protocol Fingerprint {
    /// False on a Mac without it, or while its lid is closed.
    func isAvailable() -> Bool

    /// Asks for a finger; true when it is the owner's.
    func ask() async -> Bool
    /// Takes the question back.
    func cancel()
}

/// An app that can open a file.
struct AppChoice: Identifiable {
    let url: URL
    let name: String
    let isDefault: Bool
    var id: URL { url }
}

/// This Mac: its files, its other apps and its clipboard.
@MainActor
protocol Workspace {
    func apps(for path: String) -> [AppChoice]
    /// Hop's own list of trusted servers, once there is one.
    func trustedKeysFile() -> String?

    func open(_ path: String)
    func open(_ path: String, with app: URL)
    func reveal(_ paths: [String])
    /// Shows files in Quick Look, also when it is open already. `closed` is called when it closes.
    func preview(_ paths: [String], closed: @escaping @MainActor () -> Void)
    func closePreview()
    /// Returns where in the Trash it is now, if macOS says so.
    func trash(_ path: String) throws -> String?
    /// Copies or moves files into a folder on this Mac. Never replaces anything. Returns whether
    /// it all stayed on one disk, from where it can simply go back.
    @discardableResult func place(_ paths: [String], in folder: String, moving: Bool) async throws -> Bool
    /// Moves one file to an exact path.
    func move(_ path: String, to target: String) async throws
    /// Whether Hop has Full Disk Access; nil when there is no telling. Never makes macOS ask.
    func hasFolderAccess() async -> Bool?
    /// Shows where macOS lets the user give Hop every folder at once.
    func openFolderAccess()
    /// Closes file panels and previews, which float over Hop's own windows.
    func closePanels()
    func copy(_ text: String)
    /// Makes a private folder for a file on its way to somewhere else, and returns its path.
    func makeOpeningFolder() -> String
    /// Keeps other apps from saving into a copy that goes nowhere.
    func makeReadOnly(_ path: String)
    /// Removes a copy Hop made in such a folder, once it is no longer needed.
    func discardCopy(_ path: String)
}

/// The clipboard, as far as files go.
@MainActor
protocol FileClipboard {
    /// Whether there are files to paste. Doesn't read them, as macOS may ask the user about that.
    func hasFiles() -> Bool
    /// Files on this Mac, copied in Hop or in another app.
    func paths() -> [String]
    /// What Hop left there for files on a server.
    func mark() -> String?

    func copy(_ paths: [String])
    func copy(mark: String)
}

/// Copies of server files opened in other apps, and the list of them.
@MainActor
protocol OpenedCopies {
    /// The list as it was last saved. An error means it isn't known.
    func saved() throws -> [OpenedFile]
    /// Nil when there is no such file.
    func version(of path: String) -> CopyVersion?

    func save(_ files: [OpenedFile]) throws
    /// Makes a private folder for one copy, and returns its path.
    func makeFolder() -> String
    /// Removes a copy and its folder, unless something else is in there. Returns whether it did.
    @discardableResult func remove(_ copy: String) -> Bool
    /// Calls `changed` when a copy may have been saved.
    func watch(_ changed: @escaping @MainActor () -> Void)
}

@MainActor
protocol Notifier {
    /// Tells the user something finished, if they are looking at another app.
    func notify(_ title: String, _ body: String)
}
