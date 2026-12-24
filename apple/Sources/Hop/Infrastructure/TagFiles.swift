import Foundation

/// Hop's folder in Application Support, or `HOP_HOME` for tests.
enum SupportFolder {
    static var isElsewhere: Bool { ProcessInfo.processInfo.environment["HOP_HOME"] != nil }

    static var url: URL {
        if let home = ProcessInfo.processInfo.environment["HOP_HOME"] { return URL(fileURLWithPath: home) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Hop")
    }
}

/// Finder tags on this Mac's files, and Hop's own list for server files.
struct SavedTags: TagFiles {
    func finderTags(at path: String) -> [TagColor] {
        guard !Self.asksFirst(path) else { return [] }
        return names(URL(fileURLWithPath: path)).compactMap(TagColor.init(finderName:))
    }

    func serverTags() -> [String: [TagColor]] {
        Kept.load([String: [TagColor]].self, .tags) ?? [:]
    }

    /// Keeps the file's other, colourless tags.
    func setFinderTags(_ tags: [TagColor], at path: String) {
        let url = URL(fileURLWithPath: path)
        let others = names(url).filter { TagColor(finderName: $0) == nil }
        try? (url as NSURL).setResourceValue(others + tags.map(\.finderName), forKey: .tagNamesKey)
    }

    func saveServerTags(_ tags: [String: [TagColor]]) {
        Kept.save(tags, .tags)
    }

    /// Folders macOS guards with a question. Even their tags count as looking inside, so just showing
    /// the folder around them would ask about each. The question belongs to opening one.
    static func asksFirst(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let parent = FilePath.parent(of: path)
        return ["Desktop", "Documents", "Downloads"].contains { path == home + "/" + $0 }
            || ["/Library/Containers", "/Library/Group Containers", "/Library/CloudStorage"].contains { parent == home + $0 }
            || parent == "/Volumes"
    }

    private func names(_ url: URL) -> [String] {
        (try? url.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []
    }
}
