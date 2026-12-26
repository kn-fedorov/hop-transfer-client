import Foundation

extension AppModel {
    /// The app wired to the real engine and this Mac: the one place that picks what sits behind each port.
    static func live() -> AppModel {
        let preferences = UserPreferences()
        let workspace = MacWorkspace()
        Task.detached(priority: .background) { await MacWorkspace.clearOldOpenedFiles() }
        let prompts = Prompts()
        let toasts = Toasts()
        let bridge = TransferBridge()
        let transfers = TransferCenter(
            queue: TransferQueue(observer: bridge, maxConcurrent: preferences.transfers.maxConcurrent),
            toasts: toasts, notifier: SystemNotifier(preferences: preferences), workspace: workspace)
        bridge.update = { [weak transfers] update in
            transfers?.apply(update)
            if !update.state.isActive { prompts.withdraw(transfer: update.id) }
        }
        let servers = ServerLibrary(store: EngineServers(), secrets: EngineSecrets())
        let opened = OpenedFiles(copies: MacOpenedCopies(), transfers: transfers, servers: servers, workspace: workspace,
                                 preferences: preferences, toasts: toasts, notifier: SystemNotifier(preferences: preferences))
        bridge.saved = { [weak transfers] id, file in transfers?.saved(id, as: file) }
        bridge.ask = { [weak transfers] conflict, answer in
            if conflict.changedSinceOpened { opened.asked(about: conflict.name) }
            prompts.ask(about: conflict, host: transfers?.host(of: conflict.transferId) ?? "", answer: answer)
        }
        bridge.askAboutAccess = { [weak transfers] id, file, message, answer in
            let activity = transfers?.activity(of: id) ?? .upload
            let asks = prompts.ask(aboutAccessTo: file, message: message, transfer: id, during: activity, answer: answer)
            if asks, case .edit = activity { opened.askedAboutAccess(to: FilePath.leaf(of: file)) }
        }
        return AppModel(
            servers: servers,
            transfers: transfers,
            opened: opened,
            keys: KeyLibrary(store: EngineKeys()),
            rules: RuleLibrary(store: SavedRules()),
            tags: TagLibrary(files: SavedTags()),
            log: EngineLog(),
            prompts: prompts,
            toasts: toasts,
            preferences: preferences,
            workspace: workspace,
            clipboard: MacClipboard(),
            connector: EngineConnector(verifier: HostKeyBridge { await prompts.askToTrust($0) }),
            network: MacNetwork(),
            lock: AppLock(store: EnginePasscode(), fingerprint: TouchID(), presence: MacPresence(), preferences: preferences),
            savedData: EngineData(),
            installation: MacInstallation(driftID: OldSettings.driftID))
    }
}
