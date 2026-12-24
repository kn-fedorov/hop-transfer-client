import AppKit
import UniformTypeIdentifiers

/// Finder's own icons, looked up once per file type.
@MainActor
enum FileIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for entry: FileEntry) -> NSImage {
        let ext = entry.isDir ? "/folder" : (entry.name as NSString).pathExtension.lowercased()
        if let hit = cache[ext] { return hit }
        let type: UTType = entry.isDir ? .folder : (UTType(filenameExtension: ext) ?? .data)
        let image = NSWorkspace.shared.icon(for: type)
        image.size = NSSize(width: 32, height: 32)
        cache[ext] = image
        return image
    }

    static func icon(forName name: String, isDir: Bool) -> NSImage {
        icon(for: FileEntry(name: name, path: name, isDir: isDir, isSymlink: false, size: 0, modified: nil, permissions: nil))
    }

    static func kind(of entry: FileEntry) -> String {
        if entry.isDir { return "Folder" }
        let ext = (entry.name as NSString).pathExtension
        guard let d = UTType(filenameExtension: ext)?.localizedDescription, !d.isEmpty else { return "Document" }
        return d.prefix(1).uppercased() + d.dropFirst()
    }
}
