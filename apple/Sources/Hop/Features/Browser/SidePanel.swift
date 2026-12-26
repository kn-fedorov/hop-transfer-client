import SwiftUI

/// The card on the right: transfers in progress and recent ones, or details of the selection.
struct SidePanel: View {
    @Environment(WindowModel.self) private var window
    let browser: BrowserModel

    var body: some View {
        VStack(spacing: 0) {
            Text(window.panel == .info ? "Info" : "Transfers")
                .font(.windowTitle).accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).frame(height: DS.Height.bar)
            switch window.panel {
            case .transfers: TransfersPanel()
            case .info: InfoPanel(pane: browser.activePane)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: Transfers

struct TransfersPanel: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let active = app.transfers.active
        let finished = Array(app.transfers.finished.reversed())
        VStack(spacing: 0) {
            if active.isEmpty && finished.isEmpty {
                EmptyPane(title: "No transfers yet",
                          message: "Upload or download files to track their progress here.",
                          symbol: "arrow.up.arrow.down")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                history(active, finished)
            }
            HStack {
                Button("Open Queue") { openWindow(id: "transfers") }
                Spacer()
                Button("Clear Finished") { app.transfers.clearFinished() }.disabled(finished.isEmpty)
            }
            .buttonStyle(.link).font(.detail)
            .padding(.horizontal, 16).frame(height: DS.Height.side)
            .overlay(alignment: .top) { Divide() }
        }
    }

    private func history(_ active: [TransferUpdate], _ finished: [TransferUpdate]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Caption("In progress (\(active.count))").padding(.bottom, 12)
                if active.isEmpty {
                    Text("No active transfers.")
                        .font(.detail).foregroundStyle(DS.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 12)
                }
                ForEach(active, id: \.id) { t in
                    ActiveTransferRow(transfer: t, cancel: { app.transfers.cancel(t) },
                                      togglePause: { app.transfers.togglePause(t) })
                        .padding(.bottom, t.filesTotal > 1 ? 8 : 12)
                    if t.filesTotal > 1, case .running = t.state {
                        FileList(done: app.transfers.finishedFiles[t.id] ?? [], current: t.currentFile, next: t.nextFiles)
                            .padding(.bottom, 12)
                    }
                }
                Divide()
                Caption("Recent").padding(.top, 16).padding(.bottom, 4)
                if finished.isEmpty {
                    Text("Finished transfers show up here.").font(.detail).foregroundStyle(DS.muted)
                        .padding(.top, 4)
                }
                ForEach(finished.prefix(30), id: \.id) { t in
                    RecentTransferRow(transfer: t, remove: { app.transfers.remove(t) }, retry: { app.transfers.retry(t) })
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension TransferDirection {
    var symbol: String {
        switch self { case .upload: "arrow.up.circle"; case .download: "arrow.down.circle"; case .move: "arrow.right.circle"; case .duplicate: "plus.circle" }
    }
    var verb: String {
        switch self { case .upload: "Uploading"; case .download: "Downloading"; case .move: "Moving"; case .duplicate: "Duplicating" }
    }
    var past: String {
        switch self { case .upload: "Uploaded"; case .download: "Downloaded"; case .move: "Moved"; case .duplicate: "Duplicated" }
    }
}

/// A file or folder icon with a small direction badge.
struct TransferIcon: View {
    let transfer: TransferUpdate
    var badge = true
    var size: CGFloat = 32

    var body: some View {
        FileGlyph(name: transfer.name, isDir: transfer.filesTotal > 1, size: size)
            .frame(width: 32, height: size)
            .overlay(alignment: .bottomTrailing) {
                if badge {
                    Image(systemName: transfer.direction.symbol + ".fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.white, DS.accent)
                        .background(Circle().fill(DS.surface).padding(1))
                        .offset(x: 4, y: 4)
                }
            }
    }
}

struct ActiveTransferRow: View {
    let transfer: TransferUpdate
    let cancel: () -> Void
    var togglePause: () -> Void = {}

    private var paused: Bool { if case .paused = transfer.state { true } else { false } }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            TransferIcon(transfer: transfer)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 0) {
                    Text(transfer.name).font(.name).foregroundStyle(DS.text)
                        .lineLimit(1).truncationMode(.middle).help(transfer.name)
                    Spacer(minLength: 4)
                    Button(action: togglePause) { Icon(paused ? "play" : "pause") }
                        .buttonStyle(IconButtonStyle(small: true))
                        .help(paused ? "Resume" : "Pause").accessibilityLabel(paused ? "Resume" : "Pause")
                    Button(action: cancel) { Icon("xmark", size: 12) }
                        .buttonStyle(IconButtonStyle(small: true)).help("Stop").accessibilityLabel("Stop")
                }
                ProgressBar(value: fraction, color: paused || waiting != nil ? DS.slate : DS.accent)
                Text(detail).font(.detail).foregroundStyle(DS.muted).monospacedDigit()
                    .lineLimit(2).help(detail)
            }
        }
        .help(title)
    }

    /// Why the transfer is held up, if it is.
    private var waiting: String? { if case .waiting(let why) = transfer.state { why } else { nil } }
    private var verb: String { transfer.direction.verb }
    private var folder: String { (transfer.destination as NSString).lastPathComponent }

    private var title: String {
        if case .queued = transfer.state { return "Waiting: \(transfer.name)" }
        if paused { return "Paused: \(transfer.name)" }
        if waiting != nil { return "Waiting: \(transfer.name)" }
        if transfer.filesTotal > 1 {
            return "\(verb) \(min(transfer.filesDone + 1, transfer.filesTotal)) of \(transfer.filesTotal) to “\(folder)”"
        }
        return "\(verb) \(transfer.name)"
    }

    private var fraction: Double {
        transfer.bytesTotal > 0 ? min(1, Double(transfer.bytesDone) / Double(transfer.bytesTotal)) : 0
    }

    private var detail: String {
        if case .queued = transfer.state { return "Waiting for a free connection" }
        if let waiting { return waiting }
        let progress = "\(Format.bytes(transfer.bytesDone)) of \(Format.bytes(transfer.bytesTotal))"
        if paused { return "Paused · \(progress)" }
        let speed = transfer.bytesPerSecond > 0 ? " · \(Format.bytes(UInt64(transfer.bytesPerSecond)))/s" : ""
        return "\(progress)\(speed)"
    }
}

/// The files of a running folder transfer: the last few done, the one moving now, the next few.
struct FileList: View {
    let done: [String]
    let current: String
    let next: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(done.suffix(2).enumerated()), id: \.offset) { _, f in row(f, state: .done) }
            if !current.isEmpty { row(current, state: .now) }
            ForEach(Array(next.prefix(3).enumerated()), id: \.offset) { _, f in row(f, state: .waiting) }
        }
        .padding(.leading, 44)
    }

    private enum State { case done, now, waiting }

    private func row(_ path: String, state: State) -> some View {
        let name = (path as NSString).lastPathComponent
        return HStack(spacing: 8) {
            FileGlyph(name: name, isDir: false, size: 16)
            Text(name).font(.plain)
                .foregroundStyle(state == .waiting ? DS.muted : DS.text).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Group {
                switch state {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(DS.green)
                case .now: Image(systemName: "arrow.up.arrow.down.circle.fill").foregroundStyle(DS.accent)
                case .waiting: Image(systemName: "circle.dotted").foregroundStyle(DS.muted)
                }
            }
            .font(.plain).frame(width: 24, height: 16)
        }
        .frame(height: DS.Height.control)
        .help(path)
    }
}

struct RecentTransferRow: View {
    let transfer: TransferUpdate
    let remove: () -> Void
    var retry: () -> Void = {}

    private var canRetry: Bool {
        switch transfer.state { case .failed, .cancelled: true; default: false }
    }

    var body: some View {
        HStack(spacing: 12) {
            TransferIcon(transfer: transfer, badge: false, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(transfer.name).font(.name).foregroundStyle(DS.text).lineLimit(1)
                Text(subtitle).font(.detail).foregroundStyle(subtitleColor).lineLimit(1)
            }
            Spacer(minLength: 0)
            if canRetry {
                Button(action: retry) { Icon("arrow.clockwise") }
                    .buttonStyle(IconButtonStyle(small: true)).help("Try again")
            }
            Button(action: remove) { Icon("xmark", size: 12) }
                .buttonStyle(IconButtonStyle(small: true)).help("Remove from the list")
        }
        .padding(.vertical, 8)
        .help(subtitle)
    }

    private var subtitle: String {
        let items = transfer.filesDone == 1 ? "1 item" : "\(transfer.filesDone) items"
        switch transfer.state {
        case .done: return transfer.direction.past + " " + items
        case .failed(let message): return "Failed: \(message)"
        case .cancelled: return "Stopped"
        default: return ""
        }
    }

    private var subtitleColor: Color {
        if case .failed = transfer.state { return DS.bad }
        return DS.muted
    }
}

/// A thin rounded progress bar.
struct ProgressBar: View {
    let value: Double
    var color: Color = DS.accent
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(DS.track)
                Capsule().fill(color).frame(width: max(0, geo.size.width * value))
            }
        }
        .frame(height: 4)
        .animation(still ? nil : .linear(duration: 0.15), value: value)
    }
}

// MARK: Info

struct InfoPanel: View {
    @Environment(AppModel.self) private var app
    let pane: PaneModel?

    var body: some View {
        let items = pane?.selectedEntries ?? []
        ScrollView {
            VStack(spacing: 0) {
                if items.count == 1, let entry = items.first, let pane {
                    single(entry, pane: pane)
                } else if let pane, !items.isEmpty {
                    several(items, pane: pane)
                } else {
                    Text("Select an item to see its details.").font(.detail).foregroundStyle(DS.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func single(_ entry: FileEntry, pane: PaneModel) -> some View {
        heading(entry.name, FileIcons.kind(of: entry)) { FileGlyph(name: entry.name, isDir: entry.isDir, size: 88) }
        let tags = app.tags.tags(entry, site: pane.site)
        VStack(spacing: 0) {
            row("Where", place(FilePath.parent(of: entry.path), in: pane))
            if !entry.isDir {
                Divide()
                row("Size", Format.bytes(entry.size), help: "\(entry.size.formatted()) bytes")
            }
            if let date = entry.modifiedDate {
                Divide()
                row("Modified", Format.date.string(from: date))
            }
            if entry.isSymlink {
                Divide()
                row("Link", "Symbolic link")
            }
            if !tags.isEmpty {
                Divide()
                line("Tags") { TagNames(tags: tags) }
            }
        }
        .box()
        if entry.permissions != nil {
            // One for each file: a change belongs to the file it was made for.
            ItemPermissions(entry: entry, pane: pane).id([entry.path, "\(ObjectIdentifier(pane))"])
        }
    }

    @ViewBuilder
    private func several(_ items: [FileEntry], pane: PaneModel) -> some View {
        heading("\(items.count) items", nil) {
            Image(systemName: "doc.on.doc").font(.system(size: 56, weight: .light)).foregroundStyle(DS.muted)
                .frame(width: 88, height: 88)
        }
        VStack(spacing: 0) {
            row("Where", place(pane.path, in: pane))
            Divide()
            row("Size", Format.bytes(items.reduce(0) { $0 + $1.size }) + (items.contains(where: \.isDir) ? " + folders" : ""))
        }
        .box()
    }

    private func place(_ folder: String, in pane: PaneModel) -> String { pane.isLocal ? folder : "\(pane.site.host):\(folder)" }

    private func heading(_ title: String, _ kind: String?, @ViewBuilder icon: () -> some View) -> some View {
        VStack(spacing: 0) {
            icon().shadow(color: DS.floating.opacity(0.8), radius: 6, y: 3)
            Text(title).font(.sheetTitle).foregroundStyle(DS.text).textSelection(.enabled).padding(.top, 12)
            if let kind { Text(kind).font(.detail).foregroundStyle(DS.muted).padding(.top, 4) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 20)
    }

    private func row(_ label: String, _ value: String, help: String? = nil) -> some View {
        line(label) {
            Text(value).foregroundStyle(DS.text).textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(help ?? value)
        }
    }

    private func line(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(label).foregroundStyle(DS.muted).fixedSize()
            value().frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.detail)
        .padding(.horizontal, 12).frame(height: DS.Height.side)
    }
}

/// A coloured dot and a name for each tag, or only the dots when the names don't fit.
private struct TagNames: View {
    let tags: [TagColor]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                ForEach(tags) { tag in
                    HStack(spacing: 4) {
                        TagDots(tags: [tag])
                        Text(tag.finderName).foregroundStyle(DS.text)
                    }
                }
            }
            TagDots(tags: tags)
        }
        .accessibilityElement().accessibilityLabel(names).help(names)
    }

    private var names: String { tags.map(\.finderName).joined(separator: ", ") }
}

/// The permissions of the selected file. Changes are saved at once, to that file only.
private struct ItemPermissions: View {
    let entry: FileEntry
    let pane: PaneModel
    @State private var editor: PermissionEditor

    init(entry: FileEntry, pane: PaneModel) {
        self.entry = entry
        self.pane = pane
        _editor = State(initialValue: PermissionEditor(entry, in: pane))
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Caption("Permissions")
                Spacer(minLength: 0)
                Text(Format.permissions(editor.mode)).font(.code).foregroundStyle(DS.muted)
                PermissionNumberField(mode: $editor.mode, height: DS.Height.small, done: editor.save)
            }
            PermissionTable(mode: $editor.mode, rowHeight: DS.Height.side, columnWidth: 44, clicked: editor.save).font(.detail)
        }
        .padding(.top, 20)
        .onChange(of: entry.permissions) { _, now in if let now { editor.listed(now) } }
        // A server may say yes and still keep the old ones.
        .onChange(of: pane.loading) { _, loading in
            if !loading, FilePath.parent(of: entry.path) == pane.path, let now = entry.permissions { editor.listed(now) }
        }
        // Another file was picked while the number still had the keyboard.
        .onDisappear(perform: editor.save)
    }
}
