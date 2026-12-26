import Foundation
import Observation

/// The transfer list, and everything the user can do to it.
@MainActor
@Observable
final class TransferCenter {
    private(set) var all: [TransferUpdate] = []
    /// Files each running transfer has finished, in order, for the per-file list.
    private(set) var finishedFiles: [UInt64: [String]] = [:]
    /// Bumped whenever a transfer finishes, so panes can refresh.
    private(set) var completed = 0
    /// Downloads to open once they finish, by transfer id. Kept after a failure, for Retry.
    @ObservationIgnored private var openWhenDone: [UInt64: Opening] = [:]
    /// Uploads of edited files: transfer id to the copy on this Mac. Kept after a failure too.
    @ObservationIgnored private var edits: [UInt64: String] = [:]
    /// Edited files that reached their server, and finished duplicates, until the transfer's last update.
    @ObservationIgnored private var savedEdits: [UInt64: FileEntry] = [:]
    /// Moves on a server: what goes where. Kept after a failure too.
    @ObservationIgnored private var moves: [UInt64: Move] = [:]
    /// Copies into another folder of a server, which aren't called duplicates.
    @ObservationIgnored private var copies: Set<UInt64> = []
    /// Files on their way to Quick Look. They leave the list when they end, without a notice.
    @ObservationIgnored private var previews: Set<UInt64> = []
    /// Follows the files that were opened, and their edits.
    @ObservationIgnored weak var opened: OpenedFiles?

    private struct Move {
        let from: String
        let to: String
        let site: Site
        var isRename: Bool { FilePath.parent(of: from) == FilePath.parent(of: to) }
    }

    private struct Opening {
        let entry: FileEntry
        let copy: String
        let site: Site
        let secret: String?
    }

    /// Transfers that were removed while they ran; what they still report is ignored.
    @ObservationIgnored private var removed: Set<UInt64> = []
    /// Set while Hop is locked: notifications then leave out names, and files wait to be opened.
    @ObservationIgnored var isPrivate = false { didSet { if !isPrivate { openWaiting() } } }
    @ObservationIgnored private var waitingToOpen: [String] = []
    /// Whoever waits for a transfer to end, by its id.
    @ObservationIgnored private var waiting: [UInt64: CheckedContinuation<Bool, Error>] = [:]

    @ObservationIgnored private let queue: TransferQueueProtocol
    @ObservationIgnored private let toasts: Toasts
    @ObservationIgnored private let notifier: Notifier
    @ObservationIgnored private let workspace: Workspace

    init(queue: TransferQueueProtocol, toasts: Toasts, notifier: Notifier, workspace: Workspace) {
        self.queue = queue
        self.toasts = toasts
        self.notifier = notifier
        self.workspace = workspace
    }

    // MARK: Queries

    var active: [TransferUpdate] { all.filter { $0.state.isActive } }
    var finished: [TransferUpdate] { all.filter { !$0.state.isActive } }

    var allPaused: Bool {
        let active = active
        return !active.isEmpty && active.allSatisfy { if case .paused = $0.state { true } else { false } }
    }

    func host(of id: UInt64) -> String { all.first { $0.id == id }?.host ?? "" }

    /// What a transfer that may lose an access list is doing.
    func activity(of id: UInt64) -> AccessPrompt.Activity {
        if let copy = edits[id] { return .edit(copy) }
        return moves[id] != nil ? .move : .upload
    }

    // MARK: Commands: starting

    func upload(_ paths: [String], to folder: String, on site: Site, secret: String?) {
        guard haveOwnNames(paths.map(FilePath.leaf)) else { return }
        _ = queue.upload(site: site, secret: secret, localPaths: paths, remoteDir: folder)
    }

    /// Files from several folders can share a name, and in one folder the last would replace the first.
    private func haveOwnNames(_ names: [String]) -> Bool {
        var seen = Set<String>()
        guard let twice = names.first(where: { !seen.insert($0).inserted }) else { return true }
        toasts.show(.danger, "Nothing was copied", "Two of them are called “\(twice)”. Copy them one at a time, to different folders.")
        return false
    }

    func download(_ entries: [FileEntry], to folder: String, from site: Site, secret: String?) {
        guard haveOwnNames(entries.map(\.name)) else { return }
        _ = queue.download(site: site, secret: secret, entries: entries, localDir: folder)
    }

    /// Downloads a file to a private folder and opens it when it arrives.
    func open(_ entry: FileEntry, in folder: String, from site: Site, secret: String?) {
        let ids = queue.download(site: site, secret: secret, entries: [entry], localDir: folder)
        if let id = ids.first { openWhenDone[id] = Opening(entry: entry, copy: folder + "/" + entry.name, site: site, secret: secret) }
    }

    /// Puts an edited copy back in the place of the server file it came from.
    func uploadEdited(_ copy: String, of entry: FileEntry, on site: Site, secret: String?) -> UInt64 {
        let id = queue.uploadEdited(site: site, secret: secret, localPath: copy, opened: entry)
        edits[id] = copy
        return id
    }

    /// Moves or renames something that the server has to copy for it.
    func move(_ entry: FileEntry, to path: String, on site: Site, secret: String?) -> UInt64 {
        let id = queue.moveItem(site: site, secret: secret, entry: entry, to: path)
        moves[id] = Move(from: entry.path, to: path, site: site)
        return id
    }

    /// Copies something next to the original. The engine deletes a copy that isn't finished.
    func duplicate(_ entry: FileEntry, on site: Site, secret: String?) {
        _ = queue.duplicate(site: site, secret: secret, entry: entry)
    }

    /// Copies something into another folder of the same server, under its own name if that is free.
    func copy(_ entry: FileEntry, into folder: String, on site: Site, secret: String?) {
        copies.insert(queue.copyInto(site: site, secret: secret, entry: entry, folder: folder))
    }

    /// The same as `move`, and returns when it is done.
    func finishMove(_ entry: FileEntry, to path: String, on site: Site, secret: String?) async throws {
        try await waitForTransfer(move(entry, to: path, on: site, secret: secret))
    }

    /// Downloads an item into a folder and returns when it is there: false if some of it was left
    /// out or got another name.
    @discardableResult
    func fetch(_ entry: FileEntry, to folder: String, from site: Site, secret: String?) async throws -> Bool {
        let ids = queue.download(site: site, secret: secret, entries: [entry], localDir: folder)
        return try await waitForTransfer(ids.first)
    }

    /// The same for a file that is only looked at. Cancelling the task stops the download.
    func fetchForPreview(_ entry: FileEntry, to folder: String, from site: Site, secret: String?) async throws {
        try Task.checkCancellation()
        guard let id = queue.download(site: site, secret: secret, entries: [entry], localDir: folder).first else {
            throw HopError.Local(message: "The transfer could not be queued.")
        }
        previews.insert(id)
        let queue = queue
        try await withTaskCancellationHandler { try await waitForTransfer(id) } onCancel: { queue.cancel(id: id) }
    }

    /// The same for an upload.
    @discardableResult
    func uploadStaged(_ path: String, to folder: String, on site: Site, secret: String?) async throws -> Bool {
        let ids = queue.upload(site: site, secret: secret, localPaths: [path], remoteDir: folder)
        return try await waitForTransfer(ids.first)
    }

    @discardableResult
    private func waitForTransfer(_ id: UInt64?) async throws -> Bool {
        guard let id else { throw HopError.Local(message: "The transfer could not be queued.") }
        return try await withCheckedThrowingContinuation { waiting[id] = $0 }
    }

    func sync(_ plan: SyncPlan, on site: Site, secret: String?) {
        guard !plan.items.isEmpty else { return }
        _ = queue.sync(site: site, secret: secret, plan: plan, name: "Sync “\(FilePath.leaf(of: plan.localRoot))”")
    }

    // MARK: Commands: the list

    func cancel(_ transfer: TransferUpdate) { queue.cancel(id: transfer.id) }
    func cancelAll() { queue.cancelAll() }
    func pauseAll() { queue.pauseAll() }
    func networkChanged(online: Bool) { queue.networkChanged(online: online) }
    func resumeAll() { queue.resumeAll() }

    func togglePause(_ transfer: TransferUpdate) {
        if case .paused = transfer.state { queue.resume(id: transfer.id) } else { queue.pause(id: transfer.id) }
    }

    /// Starts a failed or stopped transfer again; its row is replaced by the new one.
    func retry(_ transfer: TransferUpdate) {
        guard let newID = queue.retry(id: transfer.id) else { return }
        if let opening = openWhenDone.removeValue(forKey: transfer.id) { openWhenDone[newID] = opening }
        if let move = moves.removeValue(forKey: transfer.id) { moves[newID] = move }
        if copies.remove(transfer.id) != nil { copies.insert(newID) }
        if let copy = edits.removeValue(forKey: transfer.id) {
            edits[newID] = copy
            opened?.began(copy, id: newID)
        }
        finishedFiles[transfer.id] = nil
        all.removeAll { $0.id == transfer.id }
    }

    func retryAllFailed() {
        for t in all {
            switch t.state { case .failed, .cancelled: retry(t); default: break }
        }
    }

    func remove(_ transfer: TransferUpdate) {
        guard !transfer.state.isActive else { return }
        openWhenDone[transfer.id] = nil
        edits[transfer.id] = nil
        moves[transfer.id] = nil
        copies.remove(transfer.id)
        finishedFiles[transfer.id] = nil
        queue.forget(id: transfer.id)
        all.removeAll { $0.id == transfer.id }
    }

    /// Stops everything and empties the list.
    func removeAll() {
        queue.cancelAll()
        for t in all {
            // The engine lets go of a running transfer only once it has stopped.
            if t.state.isActive { removed.insert(t.id) } else { queue.forget(id: t.id) }
        }
        openWhenDone = [:]
        (edits, savedEdits, moves, previews, copies) = ([:], [:], [:], [], [])
        opened?.transfersRemoved()
        waitingToOpen = []
        waiting.values.forEach { $0.resume(throwing: CancellationError()) }
        waiting = [:]
        finishedFiles = [:]
        all = []
    }

    /// Ends everything before Hop quits, leaving no unfinished files here or on servers.
    func shutDown() async {
        let queue = queue
        await Task.detached { queue.shutDown() }.value
    }

    func clearFinished() {
        for t in finished {
            openWhenDone[t.id] = nil
            edits[t.id] = nil
            moves[t.id] = nil
            copies.remove(t.id)
            finishedFiles[t.id] = nil
            queue.forget(id: t.id)
        }
        all.removeAll { !$0.state.isActive }
    }

    // MARK: Commands: settings

    func configure(_ preferences: TransferPreferences, rules: [Rule], sites: [Site]) {
        queue.setOptions(options: preferences.options(rules: rules))
        for site in sites { queue.setSiteOptions(siteId: site.id, options: preferences.options(rules: rules, siteID: site.id)) }
        queue.setMaxConcurrent(n: preferences.maxConcurrent)
    }

    // MARK: Events from the engine

    func apply(_ update: TransferUpdate) {
        if removed.contains(update.id) {
            if !update.state.isActive {
                removed.remove(update.id)
                queue.forget(id: update.id)
            }
            return
        }
        if let i = all.firstIndex(where: { $0.id == update.id }) {
            let previous = all[i].currentFile
            if !previous.isEmpty, previous != update.currentFile || !update.state.isActive {
                if finishedFiles[update.id]?.last != previous { finishedFiles[update.id, default: []].append(previous) }
            }
            let wasActive = all[i].state.isActive
            all[i] = update
            if wasActive && !update.state.isActive {
                if endedPreview(update) { return }
                completed += 1
                tellWaiting(update)
                finished(update)
            }
        } else {
            all.append(update)
            if !update.state.isActive, !endedPreview(update) { tellWaiting(update) }
        }
    }

    /// An edited file is on its server, and looks like this there now.
    func saved(_ id: UInt64, as file: FileEntry) { savedEdits[id] = file }

    private func endedPreview(_ t: TransferUpdate) -> Bool {
        guard previews.remove(t.id) != nil else { return false }
        remove(t)
        tellWaiting(t)
        return true
    }

    private func tellWaiting(_ t: TransferUpdate) {
        guard let continuation = waiting.removeValue(forKey: t.id) else { return }
        switch t.state {
        case .done: continuation.resume(returning: t.whole)
        case .failed(let message): continuation.resume(throwing: HopError.Local(message: message))
        default: continuation.resume(throwing: CancellationError())
        }
    }

    private func finished(_ t: TransferUpdate) {
        if let copy = edits[t.id] {
            if t.state == .done { edits[t.id] = nil }
            opened?.ended(copy, t, saved: savedEdits.removeValue(forKey: t.id))
            return
        }
        if let move = moves[t.id], movedOrStopped(t, move) { return }
        if t.direction == .duplicate, duplicated(t) { return }
        let folder = (t.destination as NSString).lastPathComponent
        let files = t.filesTotal == 1 ? "1 file" : "\(t.filesDone) files"
        switch t.state {
        case .done:
            if let file = openWhenDone.removeValue(forKey: t.id) {
                opened?.arrived(file.entry, at: file.copy, from: file.site, secret: file.secret)
                if isPrivate { waitingToOpen.append(file.copy) } else { workspace.open(file.copy) }
                return
            }
            let title = t.direction == .upload ? "Upload complete" : "Download complete"
            let detail = t.direction == .upload ? "\(files) to \(folder) on \(t.host)" : "\(files) to \(folder)"
            toasts.show(.ok, title, detail)
            notifier.notify(title, isPrivate ? files : detail)
        case .failed(let message):
            toasts.show(.danger, "1 transfer failed", "\(t.name) · \(message)",
                  action: Toast.Action(title: "Retry") { [weak self] in self?.retry(t) })
            notifier.notify("Transfer failed", isPrivate ? "Unlock Hop to see why." : "\(t.name): \(message)")
        default:
            break
        }
    }

    /// Tells how a move on a server ended. Failures are told like those of any transfer.
    private func movedOrStopped(_ t: TransferUpdate, _ move: Move) -> Bool {
        switch t.state {
        case .done:
            moves[t.id] = nil
            opened?.moved(move.from, to: move.to, on: move.site)
            let title = move.isRename ? "Rename complete" : "Move complete"
            let detail = move.isRename ? "“\(t.name)” is now “\(FilePath.leaf(of: move.to))”"
                : "“\(t.name)” to \(FilePath.leaf(of: t.destination)) on \(move.site.displayName)"
            toasts.show(.ok, title, detail)
            notifier.notify(title, isPrivate ? "1 item" : detail)
        case .cancelled:
            toasts.show(.info, "Stopped moving “\(t.name)”", "Nothing is lost, but some of it may be in both places now.",
                        action: Toast.Action(title: "Finish") { [weak self] in self?.retry(t) })
        default:
            return false
        }
        return true
    }

    private func duplicated(_ t: TransferUpdate) -> Bool {
        let copy = savedEdits.removeValue(forKey: t.id)
        let elsewhere = copies.contains(t.id)
        switch t.state {
        case .done:
            copies.remove(t.id)
            let title = elsewhere ? "Copy complete" : "Duplicate complete"
            var detail = copy.flatMap { $0.name == t.name ? nil : "“\(t.name)” to “\($0.name)”" } ?? "“\(t.name)”"
            if elsewhere { detail += " in \(FilePath.leaf(of: t.destination)) on \(t.host)" }
            toasts.show(.ok, title, detail)
            notifier.notify(title, isPrivate ? "1 item" : detail)
        case .cancelled:
            toasts.show(.info, "Stopped \(elsewhere ? "copying" : "duplicating") “\(t.name)”", "The unfinished copy was deleted.")
        default:
            return false
        }
        return true
    }

    private func openWaiting() {
        waitingToOpen.forEach(workspace.open)
        waitingToOpen = []
    }
}
