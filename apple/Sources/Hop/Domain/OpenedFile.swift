import Foundation

/// Tells one version of a copy on this Mac from another.
struct CopyVersion: Codable, Equatable {
    let size: UInt64
    let seconds: Int
    let nanoseconds: Int
}

/// A server file opened in another app, through a copy on this Mac.
struct OpenedFile: Codable, Equatable, Identifiable {
    /// Where the copy is.
    let copy: String
    let siteID: String
    /// Which server that was. A saved server can be changed to point somewhere else.
    let address: String
    let serverName: String

    // The server's file as it was when it was opened, or last uploaded.
    let path: String
    let name: String
    var size: UInt64
    var modified: Int64?
    var permissions: UInt32?

    /// The version of the copy that the server has.
    var uploaded: CopyVersion
    /// An edited version that stays on this Mac, because that was the user's choice.
    var leftAlone: CopyVersion?
    /// The user opened the server's version instead. The copy is kept, but not opened again.
    var setAside = false
    /// When it was opened or last uploaded.
    var used: Date

    var id: String { copy }

    init(copy: String, version: CopyVersion, of entry: FileEntry, on site: Site, now: Date) {
        self.copy = copy
        siteID = site.id
        address = site.address
        serverName = site.displayName
        path = entry.path
        name = entry.name
        size = entry.size
        modified = entry.modified
        permissions = entry.permissions
        uploaded = version
        used = now
    }

    var entry: FileEntry {
        FileEntry(name: name, path: path, isDir: false, isSymlink: false, size: size, modified: modified, permissions: permissions)
    }

    mutating func wasUploaded(_ version: CopyVersion, as entry: FileEntry, now: Date) {
        (size, modified, permissions) = (entry.size, entry.modified, entry.permissions)
        uploaded = version
        leftAlone = nil
        used = now
    }
}

extension Site {
    /// The same for two sites exactly when they sign in to the same place as the same person.
    var address: String { "\(self.protocol.label) \(username)@\(host):\(port)" }
}
