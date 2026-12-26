import Foundation
import Observation

/// One file browser pane: a connection plus where it is and what it shows.
@MainActor
@Observable
final class PaneModel {
    let connection: ConnectionProtocol
    @ObservationIgnored private let app: AppModel
    let site: Site
    let isLocal: Bool

    private(set) var path: String
    private(set) var entries: [FileEntry] = []
    var selection: Set<FileEntry.ID> = []
    var sortOrder: [KeyPathComparator<FileEntry>] = [KeyPathComparator(\.name, comparator: .localizedStandard)] {
        didSet { resort() }
    }
    var showHidden: Bool {
        didSet {
            if search != nil, showHidden != oldValue { searchSubfolders() }
            resort()
        }
    }
    var filter = "" {
        didSet {
            // Whoever is still typing shouldn't start a search with every letter.
            if searchesSubfolders, filter != oldValue { searchSubfolders(after: .milliseconds(600)) }
            resort()
        }
    }
    /// Whether the filter looks into the folders inside this one too.
    var searchesSubfolders = false { didSet { if searchesSubfolders != oldValue { searchSubfolders() } } }
    /// What the filter found in this folder and those inside it. It takes the place of the list.
    var search: SubfolderSearch?
    @ObservationIgnored private var searching: Task<Void, Never>?
    /// An item to scroll to once it is listed.
    @ObservationIgnored var revealing: String?
    private(set) var loading = false
    private(set) var pendingChanges = 0
    var error: String?
    /// Bumped by the Go to Folder command; the pane view switches its path bar to a text field.
    var pathEditRequest = 0
    /// Bumped by the New Folder command.
    var newFolderRequest = 0
    /// Bumped by the New File command.
    var newFileRequest = 0
    /// Bumped by the Search button; the pane focuses its filter field.
    var filterFocusRequest = 0
    /// Bumped by Rename; the pane opens the rename sheet for its selection.
    var renameRequest = 0
    /// Bumped by Move to; the pane asks where its selection should go.
    var moveRequest = 0
    var deleteRequest = 0

    /// What the server was opened with, for work that goes through the transfer list.
    @ObservationIgnored var secret: String?
    /// Where steps that can be taken back are noted.
    @ObservationIgnored var history: UndoHistory?
    /// Called when an operation fails because the server went away.
    @ObservationIgnored var onConnectionLost: (() -> Void)?

    @ObservationIgnored private var all: [FileEntry] = []
    @ObservationIgnored private var back: [String] = []
    @ObservationIgnored private var forward: [String] = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var permissionChange: Task<Bool, Never>?

    init(app: AppModel, connection: ConnectionProtocol, startPath: String? = nil) {
        self.app = app
        self.connection = connection
        self.showHidden = app.preferences.showHidden
        self.site = connection.site()
        self.isLocal = connection.isLocal()
        self.path = startPath.flatMap { $0.isEmpty ? nil : $0 } ?? connection.homePath()
    }

    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }
    var canGoUp: Bool { path != "/" }

    var selectedEntries: [FileEntry] { entries.filter { selection.contains($0.id) } }

    // MARK: Navigation

    func navigate(to newPath: String, recordHistory: Bool = true) {
        let target = newPath.isEmpty ? "/" : newPath
        if recordHistory && target != path {
            back.append(path)
            forward.removeAll()
        }
        if target != path {
            expanded = []
            children = [:]
            requests = [:]
            leaveSearch()
        }
        path = target
        selection.removeAll()
        refresh()
    }

    /// A folder that lists fine clears the last error, except right after a command that failed.
    func refresh(keepingError: Bool = false) {
        loadTask?.cancel()
        loading = true
        let requested = path
        loadTask = Task {
            do {
                let list = try await connection.list(path: requested)
                guard !Task.isCancelled, requested == path else { return }
                all = list
                for folder in expanded { loadChildren(folder) }
                if !keepingError { error = nil }
                if isLocal { app.tags.loadFinderTags(list) }
                resort()
            } catch {
                if error.isConnectionLost { onConnectionLost?() }
                guard !Task.isCancelled else { return }
                self.error = describe(error)
            }
            loading = false
        }
    }

    /// The folder that Add to Favorites is about: the selected one, else the one on screen.
    var folderForFavorites: String {
        let chosen = selectedEntries
        return chosen.count == 1 && chosen[0].isDir ? chosen[0].path : path
    }

    func toggleFavorite(_ folder: String) {
        if case .failed(let message) = app.servers.toggleFavorite(folder, on: site) {
            app.toasts.show(.danger, "Couldn’t change favorites", message)
        }
    }

    /// Goes to a favorite if it is still there, and otherwise stays and says so.
    func visit(_ favorite: Favorite) async {
        let start = path
        do {
            // S3 lists a folder that doesn't exist as an empty one.
            if try await connection.list(path: favorite.path).isEmpty, favorite.path != "/" {
                guard try await connection.stat(path: favorite.path).isDir else { throw HopError.Local(message: "It isn’t a folder any more.") }
            }
            // The user may have gone elsewhere meanwhile.
            if path == start { navigate(to: favorite.path) }
        } catch {
            if error.isConnectionLost { onConnectionLost?(); return }
            let servers = app.servers
            app.toasts.show(.danger, "Couldn’t open “\(favorite.name)”",
                            "\(favorite.path) on \(isLocal ? "this Mac" : site.displayName) may have been moved, renamed or deleted. \(describe(error))",
                            action: Toast.Action(title: "Remove favorite") { servers.removeFavorite(favorite.id) })
        }
    }

    func goBack() {
        guard let p = back.popLast() else { return }
        forward.append(path)
        navigate(to: p, recordHistory: false)
    }

    func goForward() {
        guard let p = forward.popLast() else { return }
        back.append(path)
        navigate(to: p, recordHistory: false)
    }

    func goUp() {
        navigate(to: FilePath.parent(of: path))
    }

    func open(_ entry: FileEntry) {
        if entry.isDir {
            navigate(to: entry.path)
        } else if isLocal {
            app.workspace.open(entry.path)
        }
    }

    // MARK: Searching subfolders

    /// Starts over with what the filter says now. Never two at once: the one before stops first.
    private func searchSubfolders(after delay: Duration = .zero) {
        search?.stop()
        guard searchesSubfolders, !filter.isEmpty else {
            search = nil
            resort()
            return
        }
        let next = SubfolderSearch(in: path, for: filter), before = searching, hidden = showHidden
        search = next
        selection.removeAll()
        resort()
        searching = Task {
            await before?.value
            if delay != .zero { try? await Task.sleep(for: delay) }
            guard search === next else { return }
            let failure = await next.run(on: connection, hidden: hidden) { [weak self] items in
                guard let self, search === next else { return }
                if isLocal { app.tags.loadFinderTags(items) }
                resort()
            }
            if let failure, failure.isConnectionLost, search === next { onConnectionLost?() }
        }
    }

    func stopSearch() { search?.stop() }

    /// Back to the plain list of the folder.
    func leaveSearch() {
        guard searchesSubfolders else { return }
        searchesSubfolders = false
        filter = ""
    }

    /// Reads the folder again, and searches again if that is what is on screen.
    func reload() {
        if search != nil { searchSubfolders() }
        refresh()
    }

    /// Goes to the folder that has this item, and selects it there.
    func reveal(_ entry: FileEntry) {
        leaveSearch()
        navigate(to: FilePath.parent(of: entry.path))
        selection = [entry.path]
        revealing = entry.path
    }

    /// Results that were changed from here show what they are now, without another search.
    private func updateResults(_ items: [FileEntry], now paths: [String]) async {
        guard let search, !items.isEmpty else { return }
        var now: [FileEntry] = []
        for path in paths { if let entry = try? await connection.stat(path: path) { now.append(entry) } }
        search.replace(items.map(\.path), with: now)
        resort()
    }

    var leaf: String { FilePath.leaf(of: path) }

    // MARK: Sorting

    private(set) var expanded: Set<String> = []
    private var children: [String: [FileEntry]] = [:]
    private var requests: [String: UUID] = [:]
    var sizeWidth: CGFloat = 80
    var dateWidth: CGFloat = 152

    func toggleFolder(_ entry: FileEntry) {
        guard entry.isDir, !entry.isSymlink, search == nil else { return }
        if expanded.remove(entry.path) != nil {
            requests[entry.path] = nil
            resort()
            selection.formIntersection(entries.map(\.id))
            return
        }
        expanded.insert(entry.path)
        loadChildren(entry.path)
    }

    private func loadChildren(_ folder: String) {
        let token = UUID()
        requests[folder] = token
        Task {
            do {
                let items = try await connection.list(path: folder)
                guard requests[folder] == token else { return }
                children[folder] = items
                if isLocal { app.tags.loadFinderTags(items) }
            } catch {
                guard requests[folder] == token else { return }
                expanded.remove(folder)
                self.error = describe(error)
            }
            requests[folder] = nil
            resort()
        }
    }

    private func ordered(_ all: [FileEntry]) -> [FileEntry] {
        var visible = showHidden ? all : all.filter { !$0.name.hasPrefix(".") }
        if !filter.isEmpty {
            visible = visible.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        }
        return sorted(visible)
    }

    private func sorted(_ list: [FileEntry]) -> [FileEntry] {
        let visible = list.sorted(using: sortOrder)
        // Folders stay on top, as in Finder's "Keep folders on top".
        return visible.filter(\.isDir) + visible.filter { !$0.isDir }
    }

    private func resort() {
        if let search {
            entries = sorted(search.results)
            return
        }
        var rows: [FileEntry] = []
        var seen = Set<String>()
        func append(_ list: [FileEntry]) {
            for entry in ordered(list) where seen.insert(entry.path).inserted {
                rows.append(entry)
                if expanded.contains(entry.path) { append(children[entry.path] ?? []) }
            }
        }
        append(all)
        entries = rows
    }

    // MARK: File operations

    func createFolder(named name: String) async {
        await create("New Folder") { try await $0.createFolder(parent: $1, name: name) }
    }

    /// An empty file. It never replaces one.
    func createFile(named name: String) async {
        await create("New File") { try await $0.createFile(parent: $1, name: name) }
    }

    private func create(_ what: String, _ make: (ConnectionProtocol, String) async throws -> String) async {
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        do {
            let created = try await make(connection, path)
            refresh()
            selection = [created]
            if history != nil, let made = try? await connection.stat(path: created) { note(what, .remove(made)) }
        } catch {
            if error.isConnectionLost { onConnectionLost?() }
            self.error = describe(error)
        }
    }

    // MARK: Undo

    private func note(_ name: String, _ work: UndoStep.Work) { history?.add(UndoStep(name: name, work: work, address: site.address)) }

    /// The way back for something that is at `now`, or nil when nobody says what is there.
    private func wayBack(from now: String, to before: String) async -> PutBack? {
        guard history != nil else { return nil }
        return (try? await connection.stat(path: now)).map { PutBack(left: $0, to: before) }
    }

    /// Notes moves as one step, in the order they were made. All of them or none can be undone;
    /// nil stands for one that can't.
    private func note(_ name: String, _ moves: [PutBack?]) {
        guard !moves.isEmpty else { return }
        let known = moves.compactMap { $0 }
        if known.count == moves.count { note(name, .putBack(known.reversed())) } else { history?.clear() }
    }

    /// The same for files that were moved on this Mac; nil when they can't simply go back.
    func remember(_ name: String, moved: [(from: String, to: String)]?) async {
        guard let moved else { history?.clear(); return }
        var back: [PutBack?] = []
        for (from, to) in moved { back.append(await wayBack(from: to, to: from)) }
        note(name, back)
    }

    // MARK: Renaming and moving

    func rename(_ entry: FileEntry, to name: String) async {
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        guard name != entry.name, !name.isEmpty else { return }
        let to = renamed(entry, name)
        if connection.movesSlowly(entry: entry) {
            history?.clear()
            _ = app.transfers.move(entry, to: to, on: site, secret: secret)
            return
        }
        do {
            try await connection.rename(entry: entry, newName: name)
            app.opened.moved(entry.path, to: to, on: site)
            refresh()
            await updateResults([entry], now: [to])
            note("Rename", [await wayBack(from: to, to: entry.path)])
        } catch where error.isAboutAccess {
            history?.clear()
            _ = app.transfers.move(entry, to: to, on: site, secret: secret)
        } catch {
            if error.isConnectionLost { onConnectionLost?() }
            self.error = describe(error)
        }
    }

    private func renamed(_ entry: FileEntry, _ name: String) -> String {
        FilePath.joined(FilePath.parent(of: entry.path), name)
    }

    /// Moves items into another folder on the same server, never over something else. What takes
    /// the server long goes through the transfer list. Stops at the first failure.
    func move(_ items: [FileEntry], into folder: String) async {
        // What is inside a folder that moves comes along with it.
        let items = items.topmost
        guard !isLocal, !items.isEmpty else { return }
        if let reason = whyNotMove(items, into: folder) { error = reason; return }
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        var moved = 0, failure: String?, back: [PutBack?] = [], there: [(from: FileEntry, to: String)] = []
        for item in items {
            let to = FilePath.joined(folder, FilePath.leaf(of: item.path))
            if connection.movesSlowly(entry: item) {
                _ = app.transfers.move(item, to: to, on: site, secret: secret)
                back.append(nil)
                continue
            }
            do {
                let now = try await connection.moveTo(entry: item, folder: folder)
                app.opened.moved(item.path, to: now, on: site)
                moved += 1
                there.append((item, now))
                back.append(await wayBack(from: now, to: item.path))
            } catch where error.isAboutAccess {
                back.append(nil)
                _ = app.transfers.move(item, to: to, on: site, secret: secret)
            } catch {
                if error.isConnectionLost { onConnectionLost?() }
                failure = "Couldn’t move “\(item.name)”: \(describe(error))"
                break
            }
        }
        note("Move", back)
        if moved > 0 {
            app.toasts.show(.ok, moved == 1 ? "Moved 1 item" : "Moved \(moved) items", "To \(FilePath.leaf(of: folder)) on \(site.displayName)")
        }
        if let failure { error = failure }
        refresh(keepingError: failure != nil)
        // One that left the folder that was searched is no result any more.
        await updateResults(there.map(\.from), now: there.map(\.to).filter { FilePath.contains(path == "/" ? "" : path, $0) })
    }

    /// Why these items can't go into `folder`, or nil when nothing here speaks against it.
    func whyNotMove(_ items: [FileEntry], into folder: String) -> String? {
        if items.contains(where: { FilePath.contains($0.path, folder) }) { return "A folder can’t be moved into itself." }
        if !FilePath.canMove(items.map(\.path), into: folder) { return items.count == 1 ? "It is in this folder already." : "Some of them are in this folder already." }
        var names: Set<String> = []
        if let twice = items.first(where: { !names.insert($0.name).inserted }) { return "Two of them are called “\(twice.name)”." }
        return nil
    }

    /// The folders in a folder, for choosing one.
    func folders(in folder: String) async throws -> [FileEntry] {
        try await connection.list(path: folder)
            .filter { $0.isDir && (showHidden || !$0.name.hasPrefix(".")) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Renames several items; stops at the first failure and reports it.
    func renameMany(_ changes: [(FileEntry, String)]) async {
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        var back: [PutBack?] = [], done: [(from: FileEntry, to: String)] = []
        for (entry, name) in changes where name != entry.name {
            do {
                // One after another, as one may take the name another gives up.
                if connection.movesSlowly(entry: entry) {
                    back.append(nil)
                    try await app.transfers.finishMove(entry, to: renamed(entry, name), on: site, secret: secret)
                } else {
                    do {
                        try await connection.rename(entry: entry, newName: name)
                        app.opened.moved(entry.path, to: renamed(entry, name), on: site)
                        back.append(await wayBack(from: renamed(entry, name), to: entry.path))
                        done.append((entry, renamed(entry, name)))
                    } catch where error.isAboutAccess {
                        back.append(nil)
                        try await app.transfers.finishMove(entry, to: renamed(entry, name), on: site, secret: secret)
                    }
                }
            } catch is CancellationError {
                break
            } catch {
                if error.isConnectionLost { onConnectionLost?() }
                self.error = "Couldn’t rename “\(entry.name)”: \(describe(error))"
                break
            }
        }
        refresh()
        note("Rename", back)
        await updateResults(done.map(\.from), now: done.map(\.to))
    }

    /// From this size a file's copy shows in the transfer list, where it can be stopped.
    static let slowCopy: UInt64 = 16 * 1024 * 1024

    /// Copies items next to the originals. Folders and large files go through the transfer list.
    func duplicate(_ items: [FileEntry]) async {
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        var made: [String] = []
        // What is inside a folder that is copied is in its copy.
        let items = items.topmost
        let isSlow = { (e: FileEntry) in e.isDir || e.size >= Self.slowCopy }
        for item in items where isSlow(item) { app.transfers.duplicate(item, on: site, secret: secret) }
        for item in items where !isSlow(item) {
            do { made.append(try await connection.duplicate(entry: item)) } catch {
                if error.isConnectionLost { onConnectionLost?() }
                self.error = "Couldn’t duplicate “\(item.name)”: \(describe(error))"
                break
            }
        }
        refresh()
        if !made.isEmpty { selection = Set(made) }
    }

    /// Permissions being given to everything inside folders, once that takes a moment.
    private(set) var permissionRun: PermissionRun?

    /// With `filesInside`, everything in the folders changes too: folders get `mode`, files that.
    func setPermissions(_ items: [FileEntry], mode: UInt32, filesInside: FilePermissions? = nil) async {
        _ = await changePermissions(items, mode: mode, filesInside: filesInside).value
    }

    /// Starts once every change asked for before it is done. Its value is whether it worked.
    @discardableResult
    func changePermissions(_ items: [FileEntry], mode: UInt32, filesInside: FilePermissions? = nil) -> Task<Bool, Never> {
        let before = permissionChange
        pendingChanges += 1
        let change = Task {
            _ = await before?.value
            defer { pendingChanges -= 1 }
            if let filesInside { return await writePermissions(inside: items, folders: mode, files: filesInside) }
            return await writePermissions(items, mode: mode)
        }
        permissionChange = change
        return change
    }

    /// Each item keeps its own setuid, setgid and sticky bits.
    private func writePermissions(_ items: [FileEntry], mode: UInt32) async -> Bool {
        var failure: String?
        for item in items {
            let own = (item.permissions ?? 0) & ~PermissionNumber.bits
            do { try await connection.setPermissions(entry: item, mode: own | mode & PermissionNumber.bits) } catch {
                if error.isConnectionLost { onConnectionLost?() }
                failure = "Couldn’t change permissions of “\(item.name)”: \(describe(error))"
                break
            }
        }
        if let failure { error = failure }
        refresh(keepingError: failure != nil)
        await updateResults(items, now: items.map(\.path))
        return failure == nil
    }

    /// Goes on after a failure, and then says how many there were.
    private func writePermissions(inside items: [FileEntry], folders: UInt32, files: FilePermissions) async -> Bool {
        // What is inside a folder is changed with it.
        let items = items.filter { item in !items.contains { $0.isDir && !$0.isSymlink && $0.path != item.path && FilePath.contains($0.path, item.path) } }
        var all = PermissionReport(done: 0, failed: 0, links: 0, reason: nil, stopped: false, total: 0), lost: String?
        let run = PermissionRun(), to = PermissionsInside(folders: folders, files: files.mode, keptInFiles: files.kept)
        // Not for the blink of an eye that a small folder takes.
        let showing = Task {
            try await Task.sleep(for: .milliseconds(400))
            permissionRun = run
        }
        defer {
            showing.cancel()
            permissionRun = nil
        }
        for item in items {
            if run.watcher.isStopped {
                // How much is in the rest isn't known.
                (all.stopped, all.total) = (true, nil)
                break
            }
            if item.isSymlink { all.links += 1; continue }
            do {
                if item.isDir {
                    run.enter(item.name, before: (all.done, all.failed))
                    let report = try await connection.setPermissionsInside(folder: item, to: to, watcher: run.watcher)
                    all.done += report.done
                    all.failed += report.failed
                    all.links += report.links
                    all.reason = all.reason ?? report.reason
                    all.stopped = report.stopped
                    all.total = all.total.flatMap { sum in report.total.map { sum + $0 } }
                } else {
                    guard let mode = files.mode(for: item) else {
                        throw HopError.Local(message: "The server doesn’t say who can run “\(item.name)”, so Hop can’t leave that as it is.")
                    }
                    try await connection.setPermissions(entry: item, mode: mode)
                    all.done += 1
                    all.total = all.total.map { $0 + 1 }
                }
            } catch where error.isConnectionLost {
                onConnectionLost?()
                lost = "Couldn’t change all permissions of “\(item.name)”: \(describe(error))"
                break
            } catch {
                all.failed += 1
                all.total = all.total.map { $0 + 1 }
                all.reason = all.reason ?? describe(error)
            }
        }
        let failure = lost ?? (all.failed == 0 ? nil
            : "\(all.stopped ? "Stopped. \(Self.changed(all)) " : "")Couldn’t change permissions of \(all.failed) of \(all.done + all.failed) items. \(all.reason ?? "")")
        if let failure { error = failure } else if all.stopped {
            app.toasts.show(.info, "Stopped changing permissions", Self.changed(all))
        } else {
            let links = all.links == 0 ? "" : all.links == 1 ? ". 1 link was left alone" : ". \(all.links) links were left alone"
            app.toasts.show(.ok, "Permissions changed", "\(all.done == 1 ? "1 item" : "\(all.done) items") on \(isLocal ? "this Mac" : site.displayName)\(links)")
        }
        refresh(keepingError: failure != nil)
        return failure == nil
    }

    /// "40 of 102 items were changed."
    private static func changed(_ all: PermissionReport) -> String {
        if all.done == 0 { return "Nothing was changed." }
        if let total = all.total { return "\(all.done) of \(total) items \(all.done == 1 ? "was" : "were") changed." }
        return all.done == 1 ? "1 item was changed." : "\(all.done) items were changed."
    }

    /// Local items go to the Trash; remote items are deleted permanently.
    func delete(_ items: [FileEntry]) async {
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        var trashed: [PutBack?] = [], failed = false
        do {
            if isLocal {
                for item in items.topmost {
                    let place = try app.workspace.trash(item.path)
                    if let place { trashed.append(await wayBack(from: place, to: item.path)) } else { trashed.append(nil) }
                }
            } else {
                // Gone for good, even if only some of it.
                history?.clear()
                try await connection.delete(entries: items)
            }
        } catch {
            if error.isConnectionLost { onConnectionLost?() }
            self.error = describe(error)
            failed = true
        }
        refresh()
        note("Move to Trash", trashed)
        // Without an error nothing is left to look up.
        await updateResults(items, now: failed ? items.map(\.path) : [])
    }
}
