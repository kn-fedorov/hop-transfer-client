import Foundation
import Observation

/// The application: one place to reach each part of it. Views get this and nothing below it.
@MainActor
@Observable
final class AppModel {
    let servers: ServerLibrary
    let transfers: TransferCenter
    let opened: OpenedFiles
    let keys: KeyLibrary
    let rules: RuleLibrary
    let tags: TagLibrary
    let log: LogStore
    let prompts: Prompts
    let toasts: Toasts
    let preferences: Preferences
    let workspace: Workspace
    let copied: CopiedFiles
    let connector: Connector
    let lock: AppLock
    let folderAccess: FolderAccess
    let previews: Previews
    @ObservationIgnored private let savedData: SavedData
    @ObservationIgnored private let installation: Installation
    /// Bumped when Hop was reset, so windows start over.
    private(set) var resets = 0
    private(set) var online = true
    /// Bumped on every change, so tabs can check their server.
    private(set) var networkChanges = 0
    /// The browser window that asks the quit question.
    @ObservationIgnored weak var firstWindow: WindowModel?

    init(servers: ServerLibrary, transfers: TransferCenter, opened: OpenedFiles, keys: KeyLibrary, rules: RuleLibrary, tags: TagLibrary, log: LogStore,
         prompts: Prompts, toasts: Toasts, preferences: Preferences, workspace: Workspace, clipboard: FileClipboard, connector: Connector, network: Network,
         lock: AppLock, savedData: SavedData, installation: Installation) {
        self.servers = servers
        self.transfers = transfers
        self.opened = opened
        self.keys = keys
        self.rules = rules
        self.tags = tags
        self.log = log
        self.prompts = prompts
        self.toasts = toasts
        self.preferences = preferences
        self.workspace = workspace
        copied = CopiedFiles(clipboard: clipboard)
        self.connector = connector
        self.lock = lock
        folderAccess = FolderAccess(workspace: workspace, preferences: preferences)
        let previews = Previews(transfers: transfers, workspace: workspace, toasts: toasts)
        self.previews = previews
        self.savedData = savedData
        self.installation = installation
        transfers.isPrivate = lock.isLocked
        lock.changed = { locked in
            transfers.isPrivate = locked
            if locked {
                previews.closeAndClear()
                workspace.closePanels()
            } else { opened.start() }
        }
        applySettings()
        // While Hop is locked, edits from last time wait until it isn't.
        if !lock.isLocked { opened.start() }
        network.watch { [weak self] in self?.networkChanged(online: $0) }
    }

    /// Transfers and tabs that lost their server go on at once when the network is back.
    private func networkChanged(online: Bool) {
        self.online = online
        networkChanges += 1
        transfers.networkChanged(online: online)
    }

    /// The way in for someone who forgot the passcode: removes everything Hop saved and
    /// opens it as new. Throws, and stays locked, when something can't be removed.
    func reset() async throws {
        previews.closeAndClear()
        transfers.removeAll()
        prompts.withdrawAll()
        let data = savedData
        try await Task.detached { try data.reset() }.value
        servers.reload()
        opened.forgetAll()
        copied.forget()
        tags.removeServerTags()
        saveRules(Rule.starter)
        toasts.dismissAll()
        firstWindow = nil
        folderAccess.hopWasReset()
        resets += 1
        lock.passcodeRemoved()
    }

    var canUninstall: Bool { installation.canUninstall }

    /// Removes everything Hop saved on this Mac and moves the app to the Trash; quit right
    /// after it. Throws when some data can't be removed, and then Hop stays. Returns false
    /// when only the app is left, because macOS wouldn't move it.
    func uninstall() async throws -> Bool {
        await transfers.shutDown()
        try await reset()
        let installation = installation
        try await Task.detached { try installation.removeData() }.value
        let trashed = await Task.detached { (try? installation.trashApp()) != nil }.value
        try? installation.cleanUpAfterQuitting()
        return trashed
    }

    /// Sends the current settings and rules to the engine.
    func applySettings() {
        transfers.configure(preferences.transfers, rules: rules.all, sites: servers.sites)
        connector.configure(timeout: preferences.connectTimeout, keepAlive: preferences.keepAlive)
    }

    func saveRules(_ rules: [Rule]) {
        self.rules.replaceAll(rules)
        applySettings()
    }

    /// Patterns a sync with this server leaves out.
    func syncSkip(for site: Site) -> [String] {
        preferences.transfers.syncSkip(rules: rules.all, siteID: site.id)
    }
}
