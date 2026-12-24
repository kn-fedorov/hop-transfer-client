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
        bridge.ask = { [weak transfers] conflict, answer in
            prompts.ask(about: conflict, host: transfers?.host(of: conflict.transferId) ?? "", answer: answer)
        }
        return AppModel(
            servers: ServerLibrary(store: EngineServers(), secrets: EngineSecrets()),
            transfers: transfers,
            keys: KeyLibrary(store: EngineKeys()),
            rules: RuleLibrary(store: SavedRules()),
            tags: TagLibrary(files: SavedTags()),
            log: EngineLog(),
            prompts: prompts,
            toasts: toasts,
            preferences: preferences,
            workspace: workspace,
            connector: EngineConnector(verifier: HostKeyBridge { await prompts.askToTrust($0) }),
            network: MacNetwork(),
            lock: AppLock(store: EnginePasscode(), fingerprint: TouchID(), presence: MacPresence(), preferences: preferences),
            savedData: EngineData(),
            installation: MacInstallation(driftID: OldSettings.driftID))
    }
}
