import Foundation
import Observation

/// Server files opened in other apps. Each is a copy on this Mac; when it is saved, it goes
/// back to the server. A copy with changes the server doesn't have is never deleted.
@MainActor
@Observable
final class OpenedFiles {
    private(set) var all: [OpenedFile] = []

    /// How long a copy has to stay the same before it is uploaded: a save can take several steps.
    @ObservationIgnored var settling: Duration = .seconds(1)

    /// Servers used since Hop opened, by address, with secrets that may not be saved.
    @ObservationIgnored private var known: [String: (site: Site, secret: String?)] = [:]
    /// Uploads under way, by copy, with the version each of them sends.
    @ObservationIgnored private var running: [String: (id: UInt64, version: CopyVersion)] = [:]
    /// The last upload of a copy that failed, and what it signed in with.
    @ObservationIgnored private var failed: [String: (id: UInt64, version: CopyVersion)] = [:]
    @ObservationIgnored private var usedSecret: [String: String?] = [:]
    @ObservationIgnored private var waiting: Set<String> = []
    /// Copies the user was told can't be uploaded yet.
    @ObservationIgnored private var mentioned: Set<String> = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var watching = false
    @ObservationIgnored private var quitting = false

    @ObservationIgnored private let copies: OpenedCopies
    @ObservationIgnored private let transfers: TransferCenter
    @ObservationIgnored private let servers: ServerLibrary
    @ObservationIgnored private let workspace: Workspace
    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let toasts: Toasts
    @ObservationIgnored private let notifier: Notifier

    init(copies: OpenedCopies, transfers: TransferCenter, servers: ServerLibrary, workspace: Workspace, preferences: Preferences,
         toasts: Toasts, notifier: Notifier) {
        self.copies = copies
        self.transfers = transfers
        self.servers = servers
        self.workspace = workspace
        self.preferences = preferences
        self.toasts = toasts
        self.notifier = notifier
        transfers.opened = self
    }

    // MARK: Queries

    var isUploading: Bool { !running.isEmpty }

    /// How many copies have changes that aren't on their server.
    var edited: Int { all.filter(hasEdits).count }

    private func hasEdits(_ file: OpenedFile) -> Bool {
        copies.version(of: file.copy).map { $0 != file.uploaded } ?? false
    }

    /// Edited, and not kept back by the user.
    private func isDue(_ file: OpenedFile) -> Bool {
        guard let version = copies.version(of: file.copy) else { return false }
        return version != file.uploaded && version != file.leftAlone
    }

    /// The server a file came from, or nil when Hop can't sign in to it.
    private func way(to file: OpenedFile) -> (site: Site, secret: String?)? {
        if let saved = servers.site(id: file.siteID), saved.address == file.address {
            let secret = servers.secret(for: saved) ?? known[file.address]?.secret
            return saved.needsSecret && secret == nil ? nil : (saved, secret)
        }
        return known[file.address]
    }

    // MARK: Commands

    /// Carries on from the last time: uploads what was left, and clears copies nobody needs.
    func start() {
        guard !started else { return }
        started = true
        do { all = try copies.saved() } catch { toasts.show(.danger, "Couldn’t read the list of opened files", describe(error)) }
        guard !all.isEmpty else { return }
        clearOld()
        watch()
        check()
    }

    /// Opens a server file in its app. A copy with changes that aren't uploaded comes first.
    func open(_ entry: FileEntry, from site: Site, secret: String?) {
        known[site.address] = (site, secret)
        if let file = all.last(where: { $0.path == entry.path && $0.address == site.address && !$0.setAside && hasEdits($0) }) {
            workspace.open(file.copy)
            toasts.show(.info, "Opened your edited copy", "“\(file.name)” has changes that aren’t on the server.",
                        action: Toast.Action(title: "Open server version") { [weak self] in
                self?.update(file.copy) { $0.setAside = true }
                self?.download(entry, from: site, secret: secret)
            })
            return
        }
        download(entry, from: site, secret: secret)
    }

    private func download(_ entry: FileEntry, from site: Site, secret: String?) {
        transfers.open(entry, in: copies.makeFolder(), from: site, secret: secret)
    }

    /// Hop signed in to a server: edits that waited for it can go.
    func connected(to site: Site, secret: String?) {
        guard site.protocol != .local else { return }
        known[site.address] = (site, secret)
        check(andFailed: true)
    }

    /// Uploads edits without waiting for the copies to settle, as Hop is about to quit.
    func uploadNow() {
        for file in all where isDue(file) { upload(file.copy) }
    }

    /// Hop quits: stopped uploads stay due, for the next time it opens.
    func quit() { quitting = true }

    /// After a reset. Copies without changes go; the others stay where they are.
    func forgetAll() {
        for file in all where !hasEdits(file) { copies.remove(file.copy) }
        (all, known, running, failed, usedSecret, waiting, mentioned) = ([], [:], [:], [:], [:], [], [])
    }

    /// Says that a file changed on the server, as Hop's question may be behind other windows.
    func asked(about name: String) {
        notifier.notify("Replace the file on the server?", transfers.isPrivate ? "Unlock Hop to answer." : "“\(name)” changed there since you opened it.")
    }

    /// The same, for a file that others could no longer open.
    func askedAboutAccess(to name: String) {
        notifier.notify("Upload without the access list?", transfers.isPrivate ? "Unlock Hop to answer." : "Hop can’t keep who may open “\(name)”.")
    }

    // MARK: Events

    /// A copy arrived and is about to be opened.
    func arrived(_ entry: FileEntry, at copy: String, from site: Site, secret: String?) {
        guard let version = copies.version(of: copy) else { return }
        known[site.address] = (site, secret)
        all.removeAll { $0.copy == copy }
        all.append(OpenedFile(copy: copy, version: version, of: entry, on: site, now: Date()))
        save()
        watch()
    }

    func began(_ copy: String, id: UInt64) {
        guard let version = copies.version(of: copy) else { return }
        running[copy] = (id, version)
        failed[copy] = nil
    }

    /// An upload ended. `saved` is the file on the server, or nil when it was left alone.
    func ended(_ copy: String, _ transfer: TransferUpdate, saved: FileEntry?) {
        guard let sent = running.removeValue(forKey: copy)?.version, !quitting,
              let file = all.first(where: { $0.copy == copy }) else { return }
        let folder = FilePath.leaf(of: transfer.destination)
        switch transfer.state {
        case .done:
            if let saved {
                update(copy) { $0.wasUploaded(sent, as: saved, now: Date()) }
                toasts.show(.ok, "Uploaded “\(file.name)”", "To \(folder) on \(file.serverName)")
                notifier.notify("Edited file uploaded", transfers.isPrivate ? "1 file" : "“\(file.name)” to \(folder) on \(file.serverName)")
            } else {
                update(copy) { $0.leftAlone = sent }
                toasts.show(.info, "“\(file.name)” wasn’t uploaded", "Your edited copy stays on this Mac.")
            }
        case .failed(let message):
            failed[copy] = (transfer.id, sent)
            toasts.show(.danger, "Couldn’t upload “\(file.name)”", "\(message) Your edited copy stays on this Mac.",
                        action: Toast.Action(title: "Try again") { [weak self] in self?.upload(copy) })
            notifier.notify("Edited file not uploaded", transfers.isPrivate ? "Unlock Hop to see why." : "\(file.name): \(message)")
            return // Try again, or the next save.
        default:
            update(copy) { $0.leftAlone = sent }
        }
        // It may have been saved again meanwhile.
        check()
    }

    /// Hop moved or renamed something on a server: edits of files in there follow it.
    func moved(_ from: String, to: String, on site: Site) {
        for file in all where file.address == site.address && FilePath.contains(from, file.path) {
            update(file.copy) {
                $0.path = to + $0.path.dropFirst(from.count)
                $0.name = FilePath.leaf(of: $0.path)
            }
        }
    }

    /// Uploads were taken off the list without an end.
    func transfersRemoved() {
        for (copy, upload) in running { update(copy) { $0.leftAlone = upload.version } }
        (running, failed) = ([:], [:])
    }

    // MARK: Watching

    private func watch() {
        guard !watching else { return }
        watching = true
        copies.watch { [weak self] in self?.check() }
    }

    /// Looks for copies that were saved. Many apps replace the file, so only its place counts.
    /// One that failed waits for the user, a newer save or its server.
    private func check(andFailed: Bool = false) {
        for file in all where isDue(file) && running[file.copy] == nil && !waiting.contains(file.copy) {
            if !andFailed, let failed = failed[file.copy], failed.version == copies.version(of: file.copy) { continue }
            waiting.insert(file.copy)
            Task { [weak self] in await self?.uploadOnceSettled(file.copy) }
        }
    }

    private func uploadOnceSettled(_ copy: String) async {
        var last: CopyVersion?
        repeat {
            last = copies.version(of: copy)
            try? await Task.sleep(for: settling)
        } while copies.version(of: copy) != last
        waiting.remove(copy)
        if let file = all.first(where: { $0.copy == copy }), isDue(file) { upload(copy) }
    }

    private func upload(_ copy: String) {
        guard !quitting, running[copy] == nil, let file = all.first(where: { $0.copy == copy }), let version = copies.version(of: copy) else { return }
        guard preferences.uploadsEdits else { return update(copy) { $0.leftAlone = version } }
        guard let (site, secret) = way(to: file) else {
            if mentioned.insert(copy).inserted {
                toasts.show(.info, "“\(file.name)” isn’t uploaded yet", "Connect to \(file.serverName) to upload your changes.")
            }
            return
        }
        mentioned.remove(copy)
        if let id = failed[copy]?.id, let old = transfers.all.first(where: { $0.id == id }) {
            // Carries on from what already made it, unless it has to sign in differently now.
            if usedSecret[copy] == .some(secret) { transfers.retry(old) }
            if running[copy] != nil { return }
            transfers.remove(old)
        }
        usedSecret[copy] = .some(secret)
        began(copy, id: transfers.uploadEdited(copy, of: file.entry, on: site, secret: secret))
    }

    // MARK: Keeping the list

    /// A week after a copy was last opened or uploaded, unless it has changes the server doesn't.
    private func clearOld() {
        all.removeAll { file in
            guard let version = copies.version(of: file.copy) else { return true }
            guard version == file.uploaded, Date().timeIntervalSince(file.used) > 7 * 24 * 3600 else { return false }
            return copies.remove(file.copy)
        }
        save()
    }

    private func update(_ copy: String, _ change: (inout OpenedFile) -> Void) {
        guard let i = all.firstIndex(where: { $0.copy == copy }) else { return }
        change(&all[i])
        save()
    }

    private func save() {
        do { try copies.save(all) } catch { toasts.show(.danger, "Couldn’t save the list of opened files", describe(error)) }
    }
}
