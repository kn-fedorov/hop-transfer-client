import Foundation
import Observation

/// One window: its tabs and which side panel shows.
@MainActor
@Observable
final class WindowModel {
    let app: AppModel
    var tabs: [BrowserModel]
    var selectedTab: UUID
    enum Panel { case info, transfers }
    var panel: Panel = .transfers
    var showConnect = false
    /// The tab the user is asked about before it closes.
    var closing: BrowserModel?
    var renaming: BrowserModel?
    /// Bumped by Get Info; the window opens its side panel.
    private(set) var infoRequests = 0
    /// Pre-selects a server when the Connect window opens.
    var connectSiteID: String?
    private(set) var connectSide: BrowserModel.Side?
    private(set) var connectFolder = ""
    var isFirst: Bool { app.firstWindow === self }
    /// Whether something has, or is waiting for, this window's one sheet.
    var wantsSheet: Bool {
        showConnect || renaming != nil || closing != nil || browser.passwordRequest != nil || browser.failure != nil || (Feature.sync && browser.showSync)
            || browser.leftServer?.passwordRequest != nil || app.prompts.hostKey != nil || app.prompts.conflict != nil || app.prompts.access != nil || app.prompts.confirmQuit
    }

    init(app: AppModel, restore: Bool = false) {
        self.app = app
        let saved = restore && !app.lock.isLocked ? (app.servers.session ?? []) : []
        let valid = saved.filter { $0.serverID == nil || $0.serverID == Site.thisMac.id || app.servers.site(id: $0.serverID) != nil }
        let restored = valid.map { BrowserModel(app: app, bookmark: $0) }
        let initial = restored.isEmpty ? [BrowserModel(app: app)] : restored
        tabs = initial
        selectedTab = initial[valid.firstIndex(where: \.selected) ?? 0].id
        for (tab, entry) in zip(restored, valid) where entry.reconnect {
            guard let site = tab.lastSite else { continue }
            let secret = app.servers.secret(for: site)
            // A launch should never produce a stack of password prompts.
            if site.protocol == .local || !site.needsSecret || secret != nil { tab.connect(to: site, secret: secret) }
        }
    }

    var bookmarks: [TabBookmark] {
        tabs.compactMap { tab in
            let site = tab.connectedSite ?? tab.connectingTo ?? tab.lastSite
            if let site, site.protocol != .local, app.servers.site(id: site.id) == nil { return nil }
            return TabBookmark(serverID: site?.id, name: tab.customTitle, localPath: tab.savedLocalPath,
                               remotePath: tab.savedRemotePath, reconnect: tab.remote != nil || tab.connectingTo != nil,
                               selected: tab.id == selectedTab, leftServerID: tab.leftServer?.sessionSite?.id,
                               leftRemotePath: tab.leftServer?.savedRemotePath)
        }
    }

    var connectedIDs: Set<String> {
        let endpoints = tabs + tabs.compactMap(\.leftServer)
        return Set(endpoints.compactMap { endpoint in
            guard endpoint.lost == nil, let site = endpoint.connectedSite, site.protocol != .local else { return nil }
            return site.id
        })
    }

    func canClose(_ tab: BrowserModel) -> Bool { tabs.count > 1 || !tab.isEmpty || tab.customTitle != nil }

    var browser: BrowserModel { tabs.first { $0.id == selectedTab } ?? tabs[0] }

    func title(for tab: BrowserModel) -> String {
        let same = tabs.filter { $0.title == tab.title }
        guard same.count > 1, let n = same.firstIndex(where: { $0 === tab }) else { return tab.title }
        return "\(tab.title) \(n + 1)"
    }

    @discardableResult
    func newTab() -> BrowserModel {
        let tab = BrowserModel(app: app)
        tabs.append(tab)
        selectedTab = tab.id
        return tab
    }

    func selectTab(at index: Int) {
        if tabs.indices.contains(index) { selectedTab = tabs[index].id }
    }

    func moveTab(_ id: UUID, relativeTo target: UUID, after: Bool) {
        guard id != target, let source = tabs.firstIndex(where: { $0.id == id }),
              tabs.contains(where: { $0.id == target }) else { return }
        var order = tabs
        let tab = order.remove(at: source)
        guard let index = order.firstIndex(where: { $0.id == target }) else { return }
        order.insert(tab, at: index + (after ? 1 : 0))
        tabs = order
    }

    /// Prefer a live session over a disconnected duplicate. Never replace another server.
    func openServer(_ site: Site, secret: String? = nil, newSession: Bool = false, fromForm: Bool = false, at favorite: Favorite? = nil) {
        let candidates = ([browser] + tabs.filter { $0 !== browser }).filter { tab in
            guard !tab.paired, let current = tab.sessionSite, current.id == site.id else { return false }
            return !fromForm || (current.formKey == site.formKey && current.port == site.port && current.auth == site.auth)
        }
        let active = candidates.first { $0.remote != nil && $0.lost == nil }
            ?? candidates.first { $0.connectingTo != nil || $0.remote != nil }
        if !newSession, let live = active {
            selectedTab = live.id
            if let favorite { live.show(favorite) }
            if live.lost != nil { live.reconnectNow() }
            return
        }
        let tab: BrowserModel
        if newSession { tab = newTab() }
        else if let previous = candidates.first { tab = previous }
        else if browser.isEmpty { tab = browser }
        else if let blank = tabs.first(where: { $0.isEmpty && $0.customTitle == nil }) { tab = blank }
        else { tab = newTab() }
        selectedTab = tab.id
        if let favorite { tab.show(favorite) }
        if let secret, !secret.isEmpty { tab.connect(to: site, secret: secret) }
        else { tab.connect(to: site) }
    }

    /// Shows a favorite folder, and connects to its server first if needed.
    func openFavorite(_ favorite: Favorite, inNewTab: Bool = false) {
        guard let id = favorite.serverID else {
            (inNewTab || !browser.hasThisMac ? newTab() : browser).show(favorite)
            return
        }
        guard let site = app.servers.site(id: id) else {
            app.toasts.show(.danger, "Couldn’t open “\(favorite.name)”", "Its server is no longer saved.")
            return
        }
        openServer(site, newSession: inNewTab, at: favorite)
    }

    func reconnect(_ tab: BrowserModel) {
        guard let last = tab.lastSite else { return }
        selectedTab = tab.id
        if tab.lost != nil { tab.reconnectNow() }
        else { tab.connect(to: app.servers.site(id: last.id) ?? last) }
    }

    // Transfers run independently of the tab. Only an in-flight file change needs a warning.
    func requestClose(_ tab: BrowserModel) {
        guard canClose(tab) else { return }
        if (tab.remote?.pendingChanges ?? 0) > 0 || (tab.local?.pendingChanges ?? 0) > 0 { closing = tab }
        else { close(tab) }
    }

    func showInfo() {
        panel = .info
        infoRequests += 1
    }

    func close(_ tab: BrowserModel) {
        guard let i = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tab.dispose()
        if tabs.count == 1 {
            let empty = BrowserModel(app: app)
            tabs = [empty]
            selectedTab = empty.id
            return
        }
        tabs.remove(at: i)
        if selectedTab == tab.id { selectedTab = tabs[min(i, tabs.count - 1)].id }
    }

    func openConnect(_ site: Site? = nil, in folder: String = "", side: BrowserModel.Side? = nil) {
        connectSide = side
        connectSiteID = site?.id
        connectFolder = folder
        showConnect = true
    }
}
