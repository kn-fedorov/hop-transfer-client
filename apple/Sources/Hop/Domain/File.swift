import Foundation

extension FileEntry: Identifiable {
    public var id: String { path }
    var modifiedDate: Date? { modified.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    var sortSize: UInt64 { isDir ? 0 : size }
    var sortModified: Int64 { modified ?? 0 }
}

/// Rules about "/"-separated paths, the same on this Mac and on servers.
enum FilePath {
    static func leaf(of path: String) -> String {
        path == "/" ? "/" : (path as NSString).lastPathComponent
    }

    static func joined(_ folder: String, _ name: String) -> String { (folder.hasSuffix("/") ? folder : folder + "/") + name }

    static func parent(of path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let i = trimmed.lastIndex(of: "/"), i != trimmed.startIndex else { return "/" }
        return String(trimmed[..<i])
    }

    /// Whether all of these can go into `folder`: not where they are already, nor into themselves.
    static func canMove(_ paths: [String], into folder: String) -> Bool {
        !paths.isEmpty && paths.allSatisfy { parent(of: $0) != folder && !contains($0, folder) }
    }

    /// Whether `path` is `folder` or somewhere inside it.
    static func contains(_ folder: String, _ path: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }

    static func expanded(_ path: String) -> String { (path as NSString).expandingTildeInPath }
}

extension [FileEntry] {
    /// Without what is inside a folder that is here too: it goes wherever the folder goes.
    var topmost: [FileEntry] {
        filter { item in !contains { $0.isDir && $0.path != item.path && FilePath.contains($0.path, item.path) } }
    }

    /// Whether a copy has everything the original has, in the same sizes. Both start with the item
    /// itself. What macOS keeps in .DS_Store doesn't count.
    func holdAll(of original: [FileEntry]) -> Bool {
        guard let root = first, let from = original.first else { return false }
        var sizes: [String: UInt64?] = [:]
        for entry in self { sizes[String(entry.path.dropFirst(root.path.count))] = .some(entry.isDir ? nil : entry.size) }
        return original.allSatisfy { entry in
            entry.name == ".DS_Store" || sizes[String(entry.path.dropFirst(from.path.count))] == .some(entry.isDir ? nil : entry.size)
        }
    }
}

extension SshKeyInfo: Identifiable {
    public var id: String { path }
}
