import CoreServices
import Foundation

/// Copies of server files, each in a folder of its own. Not in Caches, which macOS may empty.
@MainActor
final class MacOpenedCopies: OpenedCopies {
    private let folder: URL
    private var stream: FSEventStreamRef?
    private var changed: (@MainActor () -> Void)?

    nonisolated init(folder: URL = SupportFolder.url.appendingPathComponent("Opened")) { self.folder = folder }

    func saved() throws -> [OpenedFile] {
        guard let data = try loadAppData(kind: .opened) else { return [] }
        return try JSONDecoder().decode([OpenedFile].self, from: data)
    }

    func version(of path: String) -> CopyVersion? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return CopyVersion(size: UInt64(info.st_size), seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    func save(_ files: [OpenedFile]) throws {
        try saveAppData(kind: .opened, data: JSONEncoder().encode(files))
    }

    func makeFolder() -> String {
        let new = folder.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return new.path
    }

    @discardableResult
    func remove(_ copy: String) -> Bool {
        let file = URL(fileURLWithPath: copy), its = file.deletingLastPathComponent()
        // Only a folder Hop made, and only when nothing else was saved in it.
        guard its.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL, UUID(uuidString: its.lastPathComponent) != nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: its.path),
              names.allSatisfy({ $0 == file.lastPathComponent || $0 == ".DS_Store" }) else { return false }
        return (try? FileManager.default.removeItem(at: its)) != nil
    }

    /// Tells about anything that happens in the folder, so that it doesn't matter how an app saves.
    func watch(_ changed: @escaping @MainActor () -> Void) {
        guard stream == nil else { return }
        self.changed = changed
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let tell: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let copies = Unmanaged<MacOpenedCopies>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { copies.changed?() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let new = FSEventStreamCreate(nil, tell, &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags) else { return }
        FSEventStreamSetDispatchQueue(new, .main)
        FSEventStreamStart(new)
        stream = new
    }

    func stopWatching() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
