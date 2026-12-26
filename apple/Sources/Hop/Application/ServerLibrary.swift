import Foundation
import Observation

/// Saved servers, the folders they are grouped in, and their secrets.
@MainActor
@Observable
final class ServerLibrary {
    private(set) var sites: [Site] = []
    private(set) var loadError: String?
    private var sidebar: ServerSidebarData
    var session: [TabBookmark]? { sidebar.session }

    func remember(_ session: [TabBookmark]?) {
        guard sidebar.session != session else { return }
        var data = sidebar
        data.session = session
        _ = update(nil, data)
    }

    var pins: [String] { sidebar.pins }
    var pinnedServers: [Site] { pins.compactMap { site(id: $0) } }

    var favorites: [Favorite] { sidebar.favorites ?? [] }

    private(set) var lastRename: FolderRename?

    struct FolderRename: Equatable {
        let from: String
        /// Empty when the folder was deleted.
        let to: String
    }

    @ObservationIgnored private let store: ServerStore
    @ObservationIgnored private let secrets: SecretStore

    init(store: ServerStore, secrets: SecretStore) {
        self.store = store
        self.secrets = secrets
        sidebar = store.sidebar()
        do { sites = try store.all() } catch { loadError = describe(error) }
    }

    // MARK: Queries

    func site(id: String?) -> Site? { sites.first { $0.id == id } }

    func sites(in folder: String) -> [Site] { sites.filter { $0.folder == folder } }

    var rootItems: [ServerItem] {
        let roots = sites.filter { $0.folder.isEmpty }.map { ServerItem.server($0.id) }
        let names = (sites.map(\.folder) + sidebar.folders).filter { !$0.isEmpty }
        let available = roots + names.map(ServerItem.folder)
        var remaining = Set(available)
        return ((sidebar.rootOrder ?? []) + available).filter { remaining.remove($0) != nil }
    }

    var folders: [String] {
        rootItems.compactMap {
            guard case .folder(let name) = $0 else { return nil }
            return name
        }
    }

    func secret(for site: Site) -> String? {
        (try? secrets.secret(for: site.id)) ?? nil
    }

    func sites(using key: SshKeyInfo) -> [Site] {
        sites.filter { $0.uses(keyAt: key.path) }
    }

    // MARK: Commands

    enum SaveResult: Equatable {
        case saved
        case failed(String)
        case credentialFailed

        func check() throws {
            if case .failed(let message) = self { throw HopError.Local(message: message) }
        }
    }

    @discardableResult
    func save(_ site: Site, secret: String?) -> SaveResult {
        var updated = sites
        if let i = updated.firstIndex(where: { $0.id == site.id }) { updated[i] = site } else { updated.append(site) }
        let result = update(updated, sidebar)
        guard result == .saved else { return result }
        if let secret, !secret.isEmpty {
            do { try secrets.save(secret, for: site.id) }
            catch { return .credentialFailed }
        }
        return .saved
    }

    func delete(_ site: Site) {
        let remaining = sites.filter { $0.id != site.id }
        var data = sidebar
        data.pins.removeAll { $0 == site.id }
        data.session?.removeAll { $0.serverID == site.id }
        data.rootOrder?.removeAll { $0 == .server(site.id) }
        data.favorites?.removeAll { $0.serverID == site.id }
        guard update(remaining, data) == .saved else { return }
        try? secrets.delete(for: site.id)
    }

    /// Reads the list again after a reset.
    func reload() {
        loadError = nil
        lastRename = nil
        sidebar = ServerSidebarData()
        try? store.saveSidebar(sidebar)
        do { sites = try store.all() } catch { sites = []; loadError = describe(error) }
    }

    @discardableResult
    func addFolder(_ name: String) -> SaveResult {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !folders.contains(n) else { return .failed("Choose a different folder name.") }
        var data = sidebar
        data.folders.append(n)
        data.rootOrder = rootItems + [.folder(n)]
        let result = update(nil, data)
        // A folder may come back under a deleted name, and be deleted again.
        if result == .saved { lastRename = nil }
        return result
    }

    @discardableResult
    func togglePin(_ serverID: String) -> SaveResult {
        var data = sidebar
        if let index = data.pins.firstIndex(of: serverID) {
            data.pins.remove(at: index)
        } else {
            guard site(id: serverID) != nil else { return .failed("This server is no longer saved.") }
            data.pins.append(serverID)
        }
        return update(nil, data)
    }

    // MARK: Favorite folders

    /// The favorite for this folder, if it is one.
    func favorite(_ path: String, on site: Site) -> Favorite? {
        let place = Favorite(path: path, on: site)
        return favorites.first { $0.isSamePlace(as: place) }
    }

    @discardableResult
    func addFavorite(_ path: String, on site: Site) -> SaveResult {
        let new = Favorite(path: path, on: site)
        if let known = favorite(path, on: site) { return .failed("“\(known.name)” is a favorite already.") }
        guard new.serverID == nil || self.site(id: new.serverID) != nil else {
            return .failed("Save “\(site.displayName)” first, so that Hop can connect to it again.")
        }
        return updateFavorites(favorites + [new])
    }

    /// Adds the folder, or takes it out if it is there.
    func toggleFavorite(_ path: String, on site: Site) -> SaveResult {
        if let known = favorite(path, on: site) { return removeFavorite(known.id) }
        return addFavorite(path, on: site)
    }

    @discardableResult
    func renameFavorite(_ id: String, to name: String) -> SaveResult {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .failed("Choose a name.") }
        guard let index = favorites.firstIndex(where: { $0.id == id }) else { return .failed("This favorite no longer exists.") }
        var all = favorites
        all[index].name = name
        return updateFavorites(all)
    }

    /// Only takes it out of the sidebar. The folder stays.
    @discardableResult
    func removeFavorite(_ id: String) -> SaveResult { updateFavorites(favorites.filter { $0.id != id }) }

    @discardableResult
    func placeFavorite(_ id: String, relativeTo target: String, after: Bool) -> SaveResult {
        guard id != target else { return .saved }
        var all = favorites
        guard let from = all.firstIndex(where: { $0.id == id }) else { return .failed("This favorite no longer exists.") }
        let moved = all.remove(at: from)
        guard let to = all.firstIndex(where: { $0.id == target }) else { return .failed("This favorite no longer exists.") }
        all.insert(moved, at: to + (after ? 1 : 0))
        return updateFavorites(all)
    }

    private func updateFavorites(_ all: [Favorite]) -> SaveResult {
        var data = sidebar
        data.favorites = all
        return update(nil, data)
    }

    // MARK: Server folders

    func renameFolder(_ old: String, to name: String) -> SaveResult {
        let new = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard folders.contains(old) else { return .failed("This folder no longer exists.") }
        guard new != old else { return .saved }
        guard !new.isEmpty, !folders.contains(new) else { return .failed("Choose a different folder name.") }
        var updated = sites
        for index in updated.indices where updated[index].folder == old { updated[index].folder = new }
        var data = sidebar
        if let index = data.folders.firstIndex(of: old) { data.folders[index] = new }
        else { data.folders.append(new) }
        data.rootOrder = rootItems.map { $0 == .folder(old) ? .folder(new) : $0 }
        let result = update(updated == sites ? nil : updated, data)
        if result == .saved { lastRename = FolderRename(from: old, to: new) }
        return result
    }

    /// Removes only the folder. Its servers stay, in the folder's place in the list.
    func deleteFolder(_ name: String) -> SaveResult {
        let roots = rootItems
        guard roots.contains(.folder(name)) else { return .failed("This folder no longer exists.") }
        let members = sites(in: name).map { ServerItem.server($0.id) }
        var updated = sites
        for index in updated.indices where updated[index].folder == name { updated[index].folder = "" }
        var data = sidebar
        data.folders.removeAll { $0 == name }
        data.rootOrder = roots.flatMap { $0 == .folder(name) ? members : [$0] }
        let result = update(members.isEmpty ? nil : updated, data)
        if result == .saved { lastRename = FolderRename(from: name, to: "") }
        return result
    }

    /// Keep the two persisted lists in sync when a folder or pinned server changes.
    private func update(_ updated: [Site]?, _ data: ServerSidebarData) -> SaveResult {
        do {
            if let updated { try store.replaceAll(updated) }
            do {
                if data != sidebar { try store.saveSidebar(data) }
            } catch {
                if updated != nil { try store.replaceAll(sites) }
                throw error
            }
            if let updated { sites = updated }
            if data != sidebar { sidebar = data }
            loadError = nil
            return .saved
        } catch {
            loadError = describe(error)
            return .failed(describe(error))
        }
    }

    enum Placement { case before, after, inside }

    /// Root entries can interleave folders and servers. Folder members use the
    /// saved site order, and pinned shortcuts have an independent order.
    func place(_ item: ServerItem, relativeTo target: ServerItem, at edge: Placement,
               pinned: Bool = false) -> SaveResult {
        guard item != target else { return .saved }
        let invalid = SaveResult.failed("That sidebar item is no longer available.")
        var data = sidebar
        if pinned {
            guard case .server(let id) = item, case .server(let anchor) = target,
                  edge != .inside, data.pins.contains(id) else { return invalid }
            data.pins.removeAll { $0 == id }
            guard let index = data.pins.firstIndex(of: anchor) else { return invalid }
            data.pins.insert(id, at: index + (edge == .after ? 1 : 0))
            return update(nil, data)
        }

        var roots = rootItems
        if case .folder = item, !roots.contains(item) { return invalid }
        var updated = sites
        var parent = ""
        switch target {
        case .folder(let name):
            guard roots.contains(target) else { return invalid }
            if edge == .inside {
                guard case .server = item else { return invalid }
                parent = name
            }
        case .server(let id):
            guard edge != .inside, let other = site(id: id) else { return invalid }
            parent = other.folder
            if case .folder = item, !parent.isEmpty { return invalid }
        }
        roots.removeAll { $0 == item }
        if parent.isEmpty {
            guard let index = roots.firstIndex(of: target) else { return invalid }
            roots.insert(item, at: index + (edge == .after ? 1 : 0))
        }
        if case .server(let id) = item {
            guard let index = updated.firstIndex(where: { $0.id == id }) else { return invalid }
            var moved = updated.remove(at: index)
            moved.folder = parent
            if case .server(let other) = target, !parent.isEmpty,
               let position = updated.firstIndex(where: { $0.id == other }) {
                updated.insert(moved, at: position + (edge == .after ? 1 : 0))
            } else if edge == .inside {
                updated.append(moved)
            } else {
                updated.insert(moved, at: index)
            }
        }
        data.rootOrder = roots
        data.folders = folders
        return update(updated == sites ? nil : updated, data)
    }

    /// A drag or open menu may outlive an edit. Only update the stored folder.
    @discardableResult
    func move(_ site: Site, toFolder folder: String) -> SaveResult {
        guard var current = self.site(id: site.id) else { return .failed("This server is no longer saved.") }
        guard current.folder != folder else { return .saved }
        current.folder = folder
        return save(current, secret: nil)
    }

    func export(to path: String) throws {
        try store.export(sites, to: path)
    }

    /// Adds servers from an exported file; ones already here (same id) are kept as they are.
    func importServers(from path: String) throws {
        let known = Set(sites.map(\.id))
        let merged = sites + (try store.exported(at: path)).filter { !known.contains($0.id) }
        try store.replaceAll(merged)
        sites = merged
    }
}
