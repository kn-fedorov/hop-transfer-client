import Foundation
import Observation

/// Why a connection attempt failed, kept whole so the alert can say the right thing.
struct ConnectFailure: Identifiable {
    let id = UUID()
    let site: Site
    let error: HopError?
    let text: String
}

/// A server that dropped the connection, and when Hop tries again.
struct LostConnection {
    let site: Site
    /// The folder the pane showed, reopened after reconnecting.
    let path: String
    var attempt = 0
    var retryAt: Date?
    var reconnecting = false
    var lastError: String?
}

/// One tab: this Mac on the left, a server (or nothing yet) on the right.
@MainActor
@Observable
final class BrowserModel: Identifiable {
    let id = UUID()
    let app: AppModel
    private(set) var leftServer: BrowserModel?
    /// This Mac, also while a server covers it.
    private(set) var macPane: PaneModel?
    /// What ⌘Z takes back. A server on the left shares it.
    let undo: UndoHistory
    var panes: [PaneModel] { [local, remote, leftServer == nil ? nil : macPane].compactMap { $0 } }
    func isLost(_ pane: PaneModel) -> Bool { pane === remote ? lost != nil : leftServer?.isLost(pane) ?? false }
    var local: PaneModel? { leftServer?.remote ?? (leftServer == nil ? macPane : nil) }
    /// Whether either pane shows this Mac, which gives both of them the row of quick locations.
    var showsThisMac: Bool { local?.isLocal == true || remote?.isLocal == true }
    var paired: Bool { leftServer != nil || remote?.isLocal == true }
    func chooseLeft(_ site: Site?, secret: String? = nil) {
        leftServer?.dispose()
        leftServer = nil
        guard let site else { return }
        let peer = BrowserModel(app: app, openMac: false, undo: undo)
        leftServer = peer
        if let secret { peer.connect(to: site, secret: secret) } else { peer.connect(to: site) }
    }

    private(set) var remote: PaneModel?
    private(set) var connectingTo: Site?
    /// The last server this tab was connected to, offered again on the empty pane.
    private(set) var lastSite: Site?
    var customTitle: String?
    private(set) var lastRemotePath: String?
    private var pendingLocalPath: String?
    private var disposed = false
    /// A favorite to show as soon as the place it is in is open.
    private var destination: Favorite?
    private var attemptID = UUID()
    var failure: ConnectFailure?
    var error: String?
    var passwordRequest: Site?
    /// Shows the sync sheet for the two folders on screen.
    var showSync = false
    /// Set while the server is unreachable; the remote pane shows a banner and Hop keeps retrying.
    private(set) var lost: LostConnection?

    enum Side { case local, remote }
    /// The pane keyboard commands (open, delete, transfer) act on.
    var activeSide: Side = .local
    var activePane: PaneModel? { activeSide == .local ? local : (remote ?? local) }

    /// The secret used for the current server, reused by its transfers.
    @ObservationIgnored private var secret: String?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?

    init(app: AppModel, bookmark: TabBookmark? = nil, openMac: Bool = true, undo: UndoHistory? = nil) {
        self.app = app
        self.undo = undo ?? UndoHistory()
        if let bookmark {
            lastSite = bookmark.serverID == Site.thisMac.id ? .thisMac : app.servers.site(id: bookmark.serverID)
            customTitle = bookmark.name
            pendingLocalPath = bookmark.localPath
            lastRemotePath = bookmark.remotePath
        }
        if let bookmark, let site = app.servers.site(id: bookmark.leftServerID) {
            let peer = BrowserModel(app: app, openMac: false, undo: undo)
            peer.lastSite = site
            peer.lastRemotePath = bookmark.leftRemotePath
            leftServer = peer
            if !site.needsSecret || app.servers.secret(for: site) != nil { peer.connect(to: site) }
        }
        if openMac { Task { await openLocal() } }
    }

    private func openLocal() async {
        do {
            let conn = try await app.connector.connect(to: .thisMac, secret: nil)
            guard !disposed else { await conn.close(); return }
            let pane = PaneModel(app: app, connection: conn, startPath: pendingLocalPath)
            pendingLocalPath = nil
            pane.history = undo
            macPane = pane
            pane.refresh()
            arrive()
        } catch {
            self.error = describe(error)
        }
    }

    /// Whether this Mac has a pane here, or gets one in a moment.
    var hasThisMac: Bool { leftServer == nil || remote?.isLocal == true }

    /// Shows a favorite, at once or when its server is connected. Doesn't connect by itself.
    func show(_ favorite: Favorite) {
        destination = favorite
        arrive()
    }

    private func arrive() {
        guard let favorite = destination else { return }
        let side: Side
        if favorite.serverID == nil {
            side = leftServer == nil ? .local : .remote
        } else {
            guard lost == nil, remote?.site.id == favorite.serverID else { return }
            side = .remote
        }
        guard let pane = side == .local ? local : remote, pane.isLocal == (favorite.serverID == nil) else { return }
        destination = nil
        activeSide = side
        Task { await pane.visit(favorite) }
    }

    var connectedSite: Site? { remote?.site }

    var sessionSite: Site? { connectedSite ?? connectingTo ?? passwordRequest ?? lastSite }
    var title: String {
        if let customTitle { return customTitle }
        if paired {
            let left = leftServer?.sessionSite?.displayName ?? macPane?.leaf ?? "This Mac"
            let right = remote?.isLocal == true ? remote?.leaf : sessionSite?.displayName
            return "\(left) ↔ \(right ?? "Choose location")"
        }
        return sessionSite?.displayName ?? "New Tab"
    }
    var isEmpty: Bool { leftServer == nil && sessionSite == nil }
    var savedLocalPath: String? { macPane?.path ?? pendingLocalPath }
    var savedRemotePath: String? { remote?.path ?? lastRemotePath }
    var tabHelp: String {
        [sessionSite?.summary, savedRemotePath, savedLocalPath.map { "Local: \($0)" }]
            .compactMap { $0 }.joined(separator: "\n")
    }

    func dispose() {
        disposed = true
        disconnect()
        leftServer?.dispose()
        macPane?.stopSearch()
        if let macPane { Task { await macPane.connection.close() } }
    }

    var leftLabel: String { local.map { FilePath.leaf(of: $0.path) } ?? "This Mac" }
    var rightLabel: String { remote?.site.displayName ?? connectingTo?.displayName ?? "Not connected" }

    // MARK: Connecting

    func connect(to site: Site) {
        let saved = app.servers.secret(for: site)
        if site.protocol != .local, site.needsSecret, saved == nil {
            passwordRequest = site
            return
        }
        connect(to: site, secret: saved)
    }

    func connect(to site: Site, secret: String?) {
        guard !disposed else { return }
        disconnect()
        if let id = destination?.serverID, id != site.id { destination = nil }
        let attempt = UUID()
        attemptID = attempt
        let resuming = lastSite?.id == site.id && lastRemotePath != nil
        if !resuming { lastRemotePath = nil }
        connectingTo = site
        lastSite = site
        failure = nil
        connectTask = Task {
            defer { if attemptID == attempt { connectingTo = nil } }
            do {
                let conn = try await app.connector.connect(to: site, secret: secret)
                guard !Task.isCancelled else { await conn.close(); return }
                self.secret = secret
                app.opened.connected(to: site, secret: secret)
                let pane = PaneModel(app: app, connection: conn, startPath: lastRemotePath)
                remote = pane
                activeSide = .remote
                watch(pane)
                pane.refresh()
                arrive()
                if site.protocol != .local && leftServer == nil && !resuming && !site.localPath.isEmpty {
                    let path = FilePath.expanded(site.localPath)
                    if let local { local.navigate(to: path) } else { pendingLocalPath = path }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let hop = error as? HopError
                if case .HostKeyRejected = hop { return }  // the user said no; nothing to report
                failure = ConnectFailure(site: site, error: hop, text: describe(error))
            }
        }
    }

    func cancelConnect() {
        connectTask?.cancel()
        connectingTo = nil
    }

    func disconnect() {
        cancelConnect()
        passwordRequest = nil
        reconnectTask?.cancel()
        watchTask?.cancel()
        lost = nil
        guard let pane = remote else { return }
        lastRemotePath = pane.path
        pane.stopSearch()
        remote = nil
        // Steps on a server that is only out of reach stay.
        if !pane.isLocal { undo.forget(pane.site.address) }
        secret = nil
        activeSide = .local
        Task { await pane.connection.close() }
    }

    // MARK: Lost connections

    /// Notices a dropped connection: from a failed operation, or (SFTP) the moment the server hangs up.
    private func watch(_ pane: PaneModel) {
        pane.secret = secret
        pane.history = undo
        pane.onConnectionLost = { [weak self, weak pane] in
            guard let self, let pane, self.remote === pane else { return }
            self.connectionLost()
        }
        watchTask?.cancel()
        guard !pane.isLocal else { return }
        watchTask = Task { [weak self, weak pane] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, let pane, self.remote === pane else { return }
                if self.lost == nil, !pane.connection.isAlive() { self.connectionLost() }
            }
        }
    }

    private func connectionLost() {
        guard lost == nil, let remote else { return }
        lost = LostConnection(site: remote.site, path: remote.path)
        scheduleReconnect()
    }

    /// Waits 5 s, then 10, 20 and 30 s between attempts.
    private func scheduleReconnect() {
        guard var l = lost else { return }
        let delay = [5, 10, 20, 30][min(l.attempt, 3)]
        l.retryAt = Date().addingTimeInterval(TimeInterval(delay))
        lost = l
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.attemptReconnect()
        }
    }

    /// This Mac changed networks or woke up: a tab without its server tries again at once,
    /// and one that still has it finds out whether that's true.
    func networkChanged(online: Bool) {
        leftServer?.networkChanged(online: online)
        guard online else { return }
        if lost != nil { reconnectNow() } else { remote?.refresh() }
    }

    func reconnectNow() {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in await self?.attemptReconnect() }
    }

    private func attemptReconnect() async {
        guard var l = lost, !l.reconnecting else { return }
        l.reconnecting = true
        l.retryAt = nil
        lost = l
        do {
            let conn = try await app.connector.connect(to: l.site, secret: secret)
            guard !Task.isCancelled, lost != nil else { await conn.close(); return }
            let old = remote
            let pane = PaneModel(app: app, connection: conn, startPath: l.path)
            remote = pane
            lost = nil
            app.opened.connected(to: l.site, secret: secret)
            watch(pane)
            pane.refresh()
            arrive()
            if let old { Task { await old.connection.close() } }
            app.toasts.show(.ok, "Reconnected to \(l.site.displayName)", l.site.hostLine)
        } catch {
            guard !Task.isCancelled, var l = lost else { return }
            let hop = error as? HopError
            switch hop {
            case .Authentication?, .HostKeyRejected?, .HostKeyChanged?:
                // Retrying won't help; say what happened instead.
                let site = l.site
                disconnect()
                failure = ConnectFailure(site: site, error: hop, text: describe(error))
                return
            default:
                l.reconnecting = false
                l.attempt += 1
                l.lastError = describe(error)
                lost = l
                scheduleReconnect()
            }
        }
    }

    // MARK: Transfers

    func upload(_ items: [FileEntry]) {
        if let leftServer, let remote {
            guard leftServer.remote != nil else { return }
            copyFromServer(items, source: leftServer, destination: remote)
            return
        }
        upload(paths: items.map(\.path))
    }

    func upload(paths: [String]) {
        guard let remote, !paths.isEmpty else { return }
        if remote.isLocal {
            copyLocal(paths, to: remote)
            return
        }
        app.transfers.upload(paths, to: remote.path, on: remote.site, secret: secret)
    }

    func download(_ items: [FileEntry], to folder: String? = nil) {
        guard let remote, let local, !items.isEmpty else { return }
        if folder == nil, leftServer != nil {
            if remote.isLocal { leftServer?.upload(paths: items.map(\.path)) }
            else { leftServer?.copyFromServer(items, source: self, destination: local) }
            return
        }
        if remote.isLocal { copyLocal(items.map(\.path), to: local, folder: folder); return }
        app.transfers.download(items, to: folder ?? local.path, from: remote.site, secret: secret)
    }

    func downloadToMac(_ items: [FileEntry], folder: String) {
        guard let remote, !remote.isLocal else { return }
        app.transfers.download(items, to: folder, from: remote.site, secret: secret)
    }

    /// Copies or moves files on this Mac into a folder of a pane that shows it.
    func place(_ paths: [String], in folder: String, moving: Bool, on pane: PaneModel) async throws {
        let stayed = try await app.workspace.place(paths, in: folder, moving: moving)
        pane.refresh()
        guard moving else { return }
        await pane.remember("Move", moved: stayed ? paths.map { ($0, FilePath.joined(folder, FilePath.leaf(of: $0))) } : nil)
    }

    private func copyLocal(_ paths: [String], to pane: PaneModel, folder: String? = nil) {
        let target = folder ?? pane.path
        Task {
            do { try await place(paths, in: target, moving: false, on: pane) }
            catch { app.toasts.show(.danger, "Copy failed", describe(error)) }
        }
    }

    func copyFromServer(_ items: [FileEntry], source: BrowserModel, destination: PaneModel, folder: String? = nil) {
        guard let origin = source.remote else { return }
        let path = folder ?? destination.path
        if destination.isLocal {
            app.transfers.download(items, to: path, from: origin.site, secret: source.secret)
            return
        }
        let fromSecret = source.secret, toSecret = secret
        Task {
            do {
                for entry in items {
                    guard entry.name == FilePath.leaf(of: entry.path), ![".", "..", ""].contains(entry.name) else {
                        throw HopError.Local(message: "Invalid file name.")
                    }
                    let staging = app.workspace.makeOpeningFolder()
                    try await app.transfers.fetch(entry, to: staging, from: origin.site, secret: fromSecret)
                    let stagedItem = URL(fileURLWithPath: staging).appendingPathComponent(entry.name)
                    try await app.transfers.uploadStaged(stagedItem.path, to: path, on: destination.site, secret: toSecret)
                    app.workspace.discardCopy(stagedItem.path)
                }
            } catch { app.toasts.show(.danger, "Copy failed", describe(error)) }
        }
    }

    /// Compares this Mac's folder with the server folder on screen.
    func planSync(_ options: SyncOptions) async throws -> SyncPlan {
        guard !paired, let local, let remote else { throw HopError.Local(message: "Sync requires a local and a server pane.") }
        return try await remote.connection.planSync(localRoot: local.path, remoteRoot: remote.path, options: options)
    }

    func runSync(_ plan: SyncPlan) {
        guard let remote else { return }
        app.transfers.sync(plan, on: remote.site, secret: secret)
    }

    /// Opens a server file by downloading it to a private folder first.
    func openRemote(_ entry: FileEntry) {
        guard let remote, !entry.isDir else { return }
        let (site, secret) = (remote.site, secret)
        Task {
            // The list may be old, and edits are compared with the file as it is now.
            var entry = entry
            if let now = try? await remote.connection.stat(path: entry.path) {
                (entry.size, entry.modified) = (now.size, now.modified)
                entry.permissions = now.permissions ?? entry.permissions
            }
            app.opened.open(entry, from: site, secret: secret)
        }
    }

    /// Downloads one item to exactly this path, and returns when it is there.
    func download(_ entry: FileEntry, as path: String) async throws {
        guard let remote else { throw HopError.Local(message: "Connect to a server first.") }
        if FilePath.leaf(of: path) == entry.name {
            try await app.transfers.fetch(entry, to: FilePath.parent(of: path), from: remote.site, secret: secret)
        } else {
            // Finder picked another name, as this one was taken there.
            let folder = app.workspace.makeOpeningFolder()
            try await app.transfers.fetch(entry, to: folder, from: remote.site, secret: secret)
            try await app.workspace.move(folder + "/" + entry.name, to: path)
        }
    }

    // MARK: Drag and drop

    /// What dropping these files into `folder` would do, or nil when it can't be done.
    func effect(of files: DroppedFiles, on side: Side, into folder: String, copying: Bool) -> DropEffect? {
        if side == .local, let leftServer { return leftServer.effect(of: files, on: .remote, into: folder, copying: copying) }
        if side == .remote, remote?.isLocal == true {
            switch files {
            case .here(let paths, let own):
                guard !paths.isEmpty, paths.allSatisfy({ FilePath.parent(of: $0) != folder && $0 != folder && !folder.hasPrefix($0 + "/") }) else { return nil }
                return own && !copying ? .move : .copy
            case .onServer(let items, _): return items.isEmpty ? nil : .copy
            }
        }
        switch (files, side) {
        case (.here(let paths, _), .remote):
            return remote == nil || lost != nil || paths.isEmpty ? nil : .copy
        case (.here(let paths, let fromHop), .local):
            // Not into itself, something inside it, or the folder it is in already.
            let fits = paths.allSatisfy { FilePath.parent(of: $0) != folder && folder != $0 && !folder.hasPrefix($0 + "/") }
            return paths.isEmpty || !fits ? nil : fromHop && !copying ? .move : .copy
        case (.onServer(let items, let from), .local):
            return items.isEmpty || from.remote == nil ? nil : .copy
        case (.onServer(let items, let source), .remote):
            guard remote != nil, !items.isEmpty else { return nil }
            guard source === self else { return .copy }
            // Within the server only moving is possible, so nothing happens when ⌥ asks for a copy.
            return !copying && lost == nil && FilePath.canMove(items.map(\.path), into: folder) ? .move : nil
        }
    }

    func drop(_ files: DroppedFiles, on side: Side, into folder: String, effect: DropEffect) {
        if side == .local, let leftServer { leftServer.drop(files, on: .remote, into: folder, effect: effect); return }
        if side == .remote, let remote, remote.isLocal, case .here(let paths, _) = files {
            Task {
                do { try await place(paths, in: folder, moving: effect == .move, on: remote) }
                catch { app.toasts.show(.danger, "Copy failed", describe(error)) }
            }
            return
        }
        switch (files, side) {
        case (.here(let paths, _), .remote):
            guard let remote else { return }
            app.transfers.upload(paths, to: folder, on: remote.site, secret: secret)
        case (.here(let paths, _), .local):
            guard let local else { return }
            Task {
                do { try await place(paths, in: folder, moving: effect == .move, on: local) }
                catch { local.error = describe(error) }
            }
        case (.onServer(let items, let from), .local):
            if let local { copyFromServer(items, source: from, destination: local, folder: folder) }
        case (.onServer(let items, let source), .remote):
            guard let remote else { return }
            if source !== self { copyFromServer(items, source: source, destination: remote, folder: folder) }
            else if effect == .move { Task { await remote.move(items, into: folder) } }
        }
    }

    func transfersFinished() {
        local?.refresh()
        remote?.refresh()
    }

    /// Sends the active pane's selection to the other pane.
    func transferSelection() {
        switch activeSide {
        case .local: upload(local?.selectedEntries ?? [])
        case .remote: download(remote?.selectedEntries ?? [])
        }
    }

    /// "sftp://user@host/path" for a server item.
    func url(for entry: FileEntry) -> String? {
        remote?.site.url(forPath: entry.path)
    }
}

/// Files let go over a pane.
enum DroppedFiles {
    /// Paths on this Mac, dragged from Hop or from another app.
    case here([String], fromHop: Bool)
    /// Items on the server of another pane.
    case onServer([FileEntry], BrowserModel)
}

enum DropEffect { case copy, move }
