import Foundation
import Observation

/// Quick Look for both sides. Server files are downloaded for it to copies of their own, which are
/// read-only, never uploaded, and deleted when Quick Look closes.
@MainActor
@Observable
final class Previews {
    /// From this size on Hop asks before it downloads files only to show them.
    static let large: UInt64 = 20_000_000
    /// Of more selected server files, only the first ones are shown.
    static let most = 20

    /// "Download “film.mov” to look at it?"
    struct Question: Identifiable {
        let id = UUID()
        let files: [FileEntry]
        let size: UInt64
        weak var pane: PaneModel?
    }

    /// One version of a server file.
    private struct Version: Hashable {
        let site: String, path: String, size: UInt64, modified: Int64?
        @MainActor init(_ file: FileEntry, in pane: PaneModel) {
            (site, path, size, modified) = (pane.site.address, file.path, file.size, file.modified)
        }
    }

    private(set) var question: Question?
    private(set) var isOpen = false
    /// How long the selection has to rest before something is downloaded.
    @ObservationIgnored var settling: Duration = .milliseconds(250)
    /// How long copies stay after Quick Look closes: its Open With button may just have used one.
    @ObservationIgnored var keeping: Duration = .seconds(60)
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var copies: [Version: String] = [:]
    /// The private folders that copies are in, until they are deleted.
    @ObservationIgnored private var folders: Set<String> = []

    @ObservationIgnored private let transfers: TransferCenter
    @ObservationIgnored private let workspace: Workspace
    @ObservationIgnored private let toasts: Toasts

    init(transfers: TransferCenter, workspace: Workspace, toasts: Toasts) {
        self.transfers = transfers
        self.workspace = workspace
        self.toasts = toasts
    }

    // MARK: What the user does

    /// Space: shows what is selected, or closes Quick Look.
    func toggle(in pane: PaneModel) {
        if isOpen { close() } else { open(pane.selectedEntries, in: pane) }
    }

    func open(_ items: [FileEntry], in pane: PaneModel) {
        guard !items.isEmpty else { return }
        if !pane.isLocal, items.allSatisfy(\.isDir) {
            toasts.show(.info, "Quick Look can’t show folders on a server", "Select a file instead.")
            return
        }
        show(items, in: pane, moving: false, asked: false)
    }

    /// Another selection, on either side: Quick Look follows it.
    func selectionChanged(in pane: PaneModel) {
        if isOpen { show(pane.selectedEntries, in: pane, moving: true, asked: false) }
    }

    func answer(_ download: Bool) {
        guard let asked = question else { return }
        question = nil
        if download, let pane = asked.pane { show(asked.files, in: pane, moving: false, asked: true) }
    }

    func close() {
        guard isOpen else { return }
        stop()
        let old = folders, keeping = keeping
        Task { [weak self] in
            try? await Task.sleep(for: keeping)
            self?.discard(old)
        }
    }

    /// Closes it and deletes every copy now: Hop locks, starts over or quits.
    func closeAndClear() {
        stop()
        discard(folders)
    }

    // MARK: Showing

    private func stop() {
        loading?.cancel()
        loading = nil
        question = nil
        copies = [:]
        if isOpen {
            isOpen = false
            workspace.closePreview()
        }
    }

    private func discard(_ old: Set<String>) {
        for folder in old where folders.remove(folder) != nil { workspace.discardCopy(folder) }
    }

    private func present(_ paths: [String]) {
        workspace.preview(paths) { [weak self] in self?.close() }
    }

    private func show(_ items: [FileEntry], in pane: PaneModel, moving: Bool, asked: Bool) {
        loading?.cancel()
        loading = nil
        isOpen = true
        if pane.isLocal { present(items.map(\.path)); return }
        let files = Array(items.filter { !$0.isDir }.prefix(Self.most))
        let missing = files.filter { copies[Version($0, in: pane)] == nil }
        if missing.isEmpty { present(files.compactMap { copies[Version($0, in: pane)] }); return }
        loading = Task { [weak self, weak pane] in
            if moving, let wait = self?.settling { try? await Task.sleep(for: wait) }
            guard let self, let pane, !Task.isCancelled else { return }
            let size = missing.reduce(0) { $0 + $1.size }
            if size >= Self.large, !asked {
                close()
                question = Question(files: files, size: size, pane: pane)
                return
            }
            // What it showed until now isn't what is selected.
            if moving { present([]) }
            await load(missing, in: pane)
            guard !Task.isCancelled, isOpen else { return }
            let here = files.compactMap { self.copies[Version($0, in: pane)] }
            if here.isEmpty { close() } else { present(here) }
        }
    }

    private func load(_ files: [FileEntry], in pane: PaneModel) async {
        for file in files {
            let folder = workspace.makeOpeningFolder()
            folders.insert(folder)
            do {
                try await transfers.fetchForPreview(file, to: folder, from: pane.site, secret: pane.secret)
                try Task.checkCancellation()
                let copy = FilePath.joined(folder, file.name)
                workspace.makeReadOnly(copy)
                copies[Version(file, in: pane)] = copy
            } catch {
                // Also when it was discarded already: the download may have written to it since.
                folders.remove(folder)
                workspace.discardCopy(folder)
                // Stopped, by another selection or in the transfer list.
                if error is CancellationError { return }
                toasts.show(.danger, "Couldn’t show “\(file.name)”", describe(error))
            }
        }
    }
}
