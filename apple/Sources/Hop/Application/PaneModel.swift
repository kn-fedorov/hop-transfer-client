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
    var showHidden: Bool { didSet { resort() } }
    var filter = "" { didSet { resort() } }
    private(set) var loading = false
    private(set) var pendingChanges = 0
    var error: String?
    /// Bumped by the Go to Folder command; the pane view switches its path bar to a text field.
    var pathEditRequest = 0
    /// Bumped by the New Folder command.
    var newFolderRequest = 0
    /// Bumped by the Search button; the pane focuses its filter field.
    var filterFocusRequest = 0
    /// Bumped by Rename; the pane opens the rename sheet for its selection.
    var renameRequest = 0
    var deleteRequest = 0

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

    var leaf: String { FilePath.leaf(of: path) }

    // MARK: Sorting

    private(set) var expanded: Set<String> = []
    private var children: [String: [FileEntry]] = [:]
    private var requests: [String: UUID] = [:]
    var sizeWidth: CGFloat = 80
    var dateWidth: CGFloat = 152

    func toggleFolder(_ entry: FileEntry) {
        guard entry.isDir, !entry.isSymlink else { return }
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
        visible.sort(using: sortOrder)
        // Folders stay on top, as in Finder's "Keep folders on top".
        return visible.filter(\.isDir) + visible.filter { !$0.isDir }
    }

    private func resort() {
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
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        do {
            let created = try await connection.createFolder(parent: path, name: name)
            refresh()
            selection = [created]
        } catch {
            if error.isConnectionLost { onConnectionLost?() }
            self.error = describe(error)
        }
    }

    func rename(_ entry: FileEntry, to name: String) async {
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        guard name != entry.name, !name.isEmpty else { return }
        do {
            try await connection.rename(entry: entry, newName: name)
            refresh()
        } catch {
            if error.isConnectionLost { onConnectionLost?() }
            self.error = describe(error)
        }
    }

    /// Renames several items; stops at the first failure and reports it.
    func renameMany(_ changes: [(FileEntry, String)]) async {
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        for (entry, name) in changes where name != entry.name {
            do {
                try await connection.rename(entry: entry, newName: name)
            } catch {
                if error.isConnectionLost { onConnectionLost?() }
                self.error = "Couldn’t rename “\(entry.name)”: \(describe(error))"
                break
            }
        }
        refresh()
    }

    func duplicate(_ items: [FileEntry]) async {
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        var made: [String] = []
        for item in items {
            do { made.append(try await connection.duplicate(entry: item)) } catch {
                if error.isConnectionLost { onConnectionLost?() }
                self.error = "Couldn’t duplicate “\(item.name)”: \(describe(error))"
                break
            }
        }
        refresh()
        if !made.isEmpty { selection = Set(made) }
    }

    func setPermissions(_ items: [FileEntry], mode: UInt32) async {
        _ = await changePermissions(items, mode: mode).value
    }

    /// Starts once every change asked for before it is done. Its value is whether it worked.
    @discardableResult
    func changePermissions(_ items: [FileEntry], mode: UInt32) -> Task<Bool, Never> {
        let before = permissionChange
        pendingChanges += 1
        let change = Task {
            _ = await before?.value
            defer { pendingChanges -= 1 }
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
        return failure == nil
    }

    /// Local items go to the Trash; remote items are deleted permanently.
    func delete(_ items: [FileEntry]) async {
        pendingChanges += 1
        defer { pendingChanges -= 1 }
        do {
            if isLocal {
                try app.workspace.trash(items.map(\.path))
            } else {
                try await connection.delete(entries: items)
            }
        } catch {
            if error.isConnectionLost { onConnectionLost?() }
            self.error = describe(error)
        }
        refresh()
    }
}
