import AppKit
import Quartz
@preconcurrency import UserNotifications

/// Finder, the other apps on this Mac and the clipboard.
struct MacWorkspace: Workspace {
    func apps(for path: String) -> [AppChoice] {
        let url = URL(fileURLWithPath: path)
        let preferred = NSWorkspace.shared.urlForApplication(toOpen: url)
        return NSWorkspace.shared.urlsForApplications(toOpen: url).prefix(12).map {
            AppChoice(url: $0, name: FileManager.default.displayName(atPath: $0.path), isDefault: $0 == preferred)
        }
    }

    func trustedKeysFile() -> String? {
        let path = SupportFolder.url.appendingPathComponent("known_hosts").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    func open(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func open(_ path: String, with app: URL) {
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    func reveal(_ paths: [String]) {
        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
    }

    func preview(_ paths: [String], closed: @escaping @MainActor () -> Void) {
        QuickLook.show(paths.map { URL(fileURLWithPath: $0) }, closed: closed)
    }

    func closePreview() { QuickLook.hide() }

    func trash(_ path: String) throws -> String? {
        var place: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &place)
        return place?.path
    }

    /// Off the main thread: another disk can be slow.
    func place(_ paths: [String], in folder: String, moving: Bool) async throws -> Bool {
        try await Task.detached {
            let into = URL(fileURLWithPath: folder)
            let pairs = paths.map { (URL(fileURLWithPath: $0), into.appendingPathComponent(FilePath.leaf(of: $0))) }
            let destination = into.standardizedFileURL.resolvingSymlinksInPath().path
            for (source, _) in pairs {
                let path = source.standardizedFileURL.resolvingSymlinksInPath().path
                if destination == path || destination.hasPrefix(path.hasSuffix("/") ? path : path + "/") {
                    throw HopError.Local(message: "Choose a destination outside the source folder.")
                }
            }
            // Looked at first, so a clash stops it before anything has moved.
            if let taken = pairs.first(where: { (try? $0.1.checkResourceIsReachable()) == true }) {
                throw HopError.Local(message: "“\(taken.1.lastPathComponent)” is already in “\(into.lastPathComponent)”.")
            }
            let disk = Self.disk(of: into.resolvingSymlinksInPath())
            let stays = disk != nil && pairs.allSatisfy { Self.disk(of: $0.0) == disk }
            for (from, to) in pairs {
                if moving { try FileManager.default.moveItem(at: from, to: to) } else { try FileManager.default.copyItem(at: from, to: to) }
            }
            return stays
        }.value
    }

    nonisolated private static func disk(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemNumber] as? Int
    }

    func move(_ path: String, to target: String) async throws {
        try await Task.detached { try FileManager.default.moveItem(atPath: path, toPath: target) }.value
    }

    /// macOS has no call for this and no question of its own, so Hop opens a file that only Full Disk
    /// Access opens, and closes it unread. Trying also puts Hop in the list in System Settings.
    func hasFolderAccess() async -> Bool? {
        await Task.detached {
            Self.access(to: [NSHomeDirectory() + Self.privacyList, Self.privacyList]) { path in
                let file = Darwin.open(path, O_RDONLY | O_CLOEXEC)
                guard file >= 0 else { return errno }
                close(file)
                return 0
            }
        }.value
    }

    nonisolated private static let privacyList = "/Library/Application Support/com.apple.TCC/TCC.db"

    /// `opening` returns 0 for a file that opened, or why it didn't.
    nonisolated static func access(to files: [String], opening: (String) -> Int32) -> Bool? {
        for file in files {
            switch opening(file) {
            case 0: return true
            case EPERM: return false
            default: continue // not there, or closed for another reason
            }
        }
        return nil
    }

    func openFolderAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
    }

    func closePanels() {
        // An open panel is a kind of save panel.
        for case let panel as NSSavePanel in NSApp.windows { panel.cancel(nil) }
        QuickLook.hide()
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func makeOpeningFolder() -> String {
        let dir = Self.opened.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.path
    }

    func makeReadOnly(_ path: String) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: path)
    }

    func discardCopy(_ path: String) { try? FileManager.default.removeItem(atPath: path) }

    nonisolated private static let opened = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Hop/Opened")

    /// Deletes what was left here more than a week ago: files on their way between servers, and
    /// copies Hop 0.1 opened. Files opened since are in `MacOpenedCopies`.
    static func clearOldOpenedFiles(in folder: URL = opened, now: Date = Date()) {
        let copies = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
        for copy in copies ?? [] {
            // Only folders Hop made, and none with something in it that was saved since.
            guard UUID(uuidString: copy.lastPathComponent) != nil else { continue }
            let inside = (try? FileManager.default.contentsOfDirectory(at: copy, includingPropertiesForKeys: nil)) ?? []
            let used = ([copy] + inside).compactMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
                .flatMap { [$0[.modificationDate], $0[.creationDate]].compactMap { $0 as? Date } }.max()
            if let used, now.timeIntervalSince(used) > 7 * 24 * 3600 { try? FileManager.default.removeItem(at: copy) }
        }
    }
}

/// Files on the clipboard: as links to files, which Finder pastes too, or as a mark for Hop alone.
struct MacClipboard: FileClipboard {
    static let mark = NSPasteboard.PasteboardType("app.hop.server-files")
    var board = NSPasteboard.general

    func hasFiles() -> Bool { board.availableType(from: [Self.mark, .fileURL]) != nil }

    func paths() -> [String] {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.map(\.path)
    }

    func mark() -> String? {
        board.availableType(from: [Self.mark]) == nil ? nil : board.string(forType: Self.mark)
    }

    func copy(_ paths: [String]) {
        board.clearContents()
        board.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
    }

    /// Not for the user's other devices, where nothing could come of it.
    func copy(mark: String) {
        board.prepareForNewContents(with: .currentHostOnly)
        board.setString(mark, forType: Self.mark)
    }
}

/// System notifications, only when Hop isn't the front app and the user wants them.
struct SystemNotifier: Notifier {
    let preferences: Preferences

    func notify(_ title: String, _ body: String) {
        guard !NSApp.isActive, preferences.notifyWhenDone else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}

/// Shows files in the system Quick Look panel.
@MainActor
final class QuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLook()
    private var urls: [URL] = []
    private var closed: (@MainActor () -> Void)?
    /// The window it was opened from. Its list still gets the up and down arrows.
    private weak var window: NSWindow?

    static func show(_ urls: [URL], closed: @escaping @MainActor () -> Void) {
        guard let panel = QLPreviewPanel.shared() else { return }
        shared.urls = urls
        shared.closed = closed
        panel.dataSource = shared
        panel.delegate = shared
        panel.reloadData()
        guard !panel.isVisible else { return }
        shared.window = NSApp.keyWindow
        panel.makeKeyAndOrderFront(nil)
    }

    static func hide() {
        shared.urls = []
        if QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared()?.orderOut(nil) }
    }

    /// Called however the panel closes: with its button, with Space or by Hop.
    func windowWillClose(_ notification: Notification) {
        let closed = closed
        self.closed = nil
        closed?()
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        MainActor.assumeIsolated {
            guard event.type == .keyDown, let key = event.specialKey, key == .upArrow || key == .downArrow,
                  let list = window?.firstResponder as? NSTableView else { return false }
            list.keyDown(with: event)
            return true
        }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { urls.indices.contains(index) ? urls[index] as NSURL : nil }
    }
}
