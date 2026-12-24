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

    static func parent(of path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let i = trimmed.lastIndex(of: "/"), i != trimmed.startIndex else { return "/" }
        return String(trimmed[..<i])
    }

    static func expanded(_ path: String) -> String { (path as NSString).expandingTildeInPath }
}

extension SshKeyInfo: Identifiable {
    public var id: String { path }
}
