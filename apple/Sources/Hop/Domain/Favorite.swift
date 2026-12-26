import Foundation

/// A folder kept in the sidebar: where it is, and what to call it. Nothing secret.
struct Favorite: Codable, Hashable, Identifiable {
    var id = UUID().uuidString
    var name: String
    let path: String
    /// The saved server it is on; nil for this Mac.
    let serverID: String?

    init(name: String? = nil, path: String, on site: Site) {
        // "/shop/" is the same folder as "/shop".
        let path = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        self.path = path
        serverID = site.protocol == .local ? nil : site.id
        self.name = name ?? (path == "/" ? (site.protocol == .local ? "This Mac" : site.displayName) : FilePath.leaf(of: path))
    }

    func isSamePlace(as other: Favorite) -> Bool { path == other.path && serverID == other.serverID }
}
