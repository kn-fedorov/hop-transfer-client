import Foundation
import Observation

/// Looking for a name in a folder and in every folder inside it: what was found so far, how far
/// it is, and the way to stop it.
@MainActor
@Observable
final class SubfolderSearch {
    let folder: String
    let text: String
    private(set) var results: [FileEntry] = []
    /// Folders looked into.
    private(set) var folders: UInt64 = 0
    private(set) var stopping = false
    /// Nil while it is under way.
    private(set) var ending: Ending?

    enum Ending: Equatable {
        case finished(unread: UInt64, reason: String?, left: Left?)
        case failed(String)
    }

    /// Why some folders weren't looked into.
    enum Left: Equatable { case stopped, tooManyFolders, tooManyResults }

    init(in folder: String, for text: String, results: [FileEntry] = [], folders: UInt64 = 0, ending: Ending? = nil) {
        (self.folder, self.text, self.results, self.folders, self.ending) = (folder, text, results, folders, ending)
    }

    @ObservationIgnored private lazy var watcher = Watcher(text)

    /// Finds what the filter would find in each folder. Ends by itself, by `stop`, or with an error.
    func run(on connection: ConnectionProtocol, hidden: Bool, found: @escaping @MainActor ([FileEntry]) -> Void) async -> Error? {
        watcher.told = { [weak self] in self?.take(found) }
        do {
            let report = try await connection.searchInside(folder: folder, hidden: hidden, watcher: watcher)
            take(found)
            folders = report.folders
            let left: Left? = switch report.end {
            case .stopped: .stopped
            case .tooManyFolders: .tooManyFolders
            case .tooManyResults: .tooManyResults
            case nil: nil
            }
            ending = .finished(unread: report.unread, reason: report.reason, left: left)
            return nil
        } catch {
            take(found)
            ending = .failed(describe(error))
            return error
        }
    }

    private func take(_ found: ([FileEntry]) -> Void) {
        let (items, looked) = watcher.take()
        guard ending == nil else { return }
        folders = max(folders, looked)
        results += items
        found(items)
    }

    func stop() {
        guard isRunning else { return }
        stopping = true
        watcher.stop()
    }

    /// After something was done with results: `gone` are their old paths, `now` what is there instead.
    func replace(_ gone: [String], with now: [FileEntry]) {
        let places = Set(gone), new = Set(now.map(\.path))
        results.removeAll { item in
            places.contains(item.path) || new.contains(item.path) || gone.contains { FilePath.contains($0, item.path) }
        }
        results += now
    }

    /// The engine calls this from its own threads, after every folder.
    private final class Watcher: SearchWatcher, @unchecked Sendable {
        private let text: String
        private let lock = NSLock()
        private var stopped = false
        private var waiting: [FileEntry] = []
        private var folders: UInt64 = 0
        private var last: ContinuousClock.Instant?
        @MainActor var told: () -> Void = {}

        init(_ text: String) { self.text = text }

        func stop() { lock.withLock { stopped = true } }

        func take() -> ([FileEntry], UInt64) {
            lock.withLock {
                defer { waiting = [] }
                return (waiting, folders)
            }
        }

        func matching(names: [String]) -> [UInt32] {
            names.indices.filter { names[$0].localizedCaseInsensitiveContains(text) }.map(UInt32.init)
        }

        func found(items: [FileEntry], folders: UInt64) -> Bool {
            let (on, tell) = lock.withLock {
                waiting += items
                self.folders = folders
                // Five times a second is enough to look at.
                let now = ContinuousClock.now, tell = last.map { now - $0 > .milliseconds(200) } ?? true
                if tell { last = now }
                return (!stopped, tell)
            }
            if tell { Task { @MainActor in told() } }
            return on
        }
    }

    var isRunning: Bool { ending == nil }

    /// Where a result is, seen from the folder that was searched.
    func place(of entry: FileEntry) -> String {
        let parent = FilePath.parent(of: entry.path), root = folder == "/" ? "/" : folder + "/"
        return parent.hasPrefix(root) && parent != "/" ? String(parent.dropFirst(root.count)) : FilePath.leaf(of: folder)
    }

    /// "12 found in 124 folders"
    var count: String {
        "\(results.count.formatted()) found in \(folders == 1 ? "1 folder" : "\(folders.formatted()) folders")"
    }

    var progress: String { stopping ? "Stopping…" : "Searching “\(FilePath.leaf(of: folder))”: \(count)" }

    /// What the results may lack, or nil when everything was looked at.
    var gap: String? {
        switch ending {
        case nil: return nil
        case .failed(let message): return "The search ended early, so there may be more. \(message)"
        case .finished(let unread, let reason, let left):
            var parts: [String] = []
            switch left {
            case .stopped: parts.append("Stopped, so there may be more.")
            case .tooManyFolders: parts.append("Hop stops after \(folders.formatted()) folders, so there may be more. Search from a folder further in.")
            case .tooManyResults: parts.append("These are the first \(results.count.formatted()). Type more of the name to find the others.")
            case nil: break
            }
            if unread > 0 {
                parts.append("\(unread == 1 ? "1 folder" : "\(unread.formatted()) folders") couldn’t be read. \(reason ?? "")")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
    }
}
