import AppKit
import SwiftUI

// Sheets in the design's alert pattern.

/// Ask for one name: new folder or rename.
struct NameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let message: String
    let symbol: String
    let initial: String
    let action: String
    var fileName = true
    let commit: (String) throws -> Void
    @State private var failure: String?
    @State private var name = ""

    var body: some View {
        HopAlert(tone: .info, symbol: symbol, title: title, message: message) {
            DSField(placeholder: "Name", text: $name, error: problem, eager: true)
                .onSubmit(submit)
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button(action, action: submit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || problem != nil)
        }
        .onAppear { name = initial }
        .onChange(of: name) { failure = nil }
    }

    private var problem: String? {
        guard fileName else { return failure }
        if name.contains("/") { return "Names can’t contain “/”." }
        if name == "." || name == ".." { return "Pick a different name." }
        return failure
    }

    private func submit() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, problem == nil else { return }
        do {
            try commit(n)
            dismiss()
        } catch { failure = describe(error) }
    }
}

/// Chooses the folder on the server that items move to.
struct MoveSheet: View {
    @Environment(\.dismiss) private var dismiss
    let pane: PaneModel
    let items: [FileEntry]
    @State var folder: String
    let commit: (String) -> Void
    @State private var folders: [FileEntry] = []
    @State private var loading = true
    @State private var problem: String?

    private var reason: String? { pane.whyNotMove(items, into: folder) }

    var body: some View {
        HopAlert(tone: .info, symbol: "folder", title: items.count == 1 ? "Move “\(items[0].name)”" : "Move \(items.count) items",
                 message: "Open the folder on \(pane.site.displayName) that \(items.count == 1 ? "it" : "they") should go to.") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    Button { folder = FilePath.parent(of: folder) } label: { Icon("arrow.up") }
                        .buttonStyle(IconButtonStyle(small: true)).disabled(folder == "/")
                        .help("Enclosing folder").accessibilityLabel("Enclosing folder")
                    Text(folder).font(.code).foregroundStyle(DS.text).lineLimit(1).truncationMode(.head).help(folder)
                    Spacer(minLength: 0)
                    if loading { ProgressView().controlSize(.small) }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(folders) { row($0) }
                    }
                    .padding(4)
                }
                .frame(height: 192)
                .overlay {
                    if let problem { note(problem) } else if folders.isEmpty && !loading { note("No folders in here") }
                }
                .background(DS.field.opacity(0.45)).box()
                Text(reason ?? " ").font(.detail).foregroundStyle(DS.muted)
            }
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Move here") { commit(folder); dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(reason != nil || problem != nil)
        }
        .task(id: folder) { await load() }
    }

    private func load() async {
        loading = true
        do {
            let found = try await pane.folders(in: folder)
            guard !Task.isCancelled else { return }
            (folders, problem) = (found, nil)
        } catch {
            guard !Task.isCancelled else { return }
            (folders, problem) = ([], describe(error))
        }
        loading = false
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.detail).foregroundStyle(DS.muted).multilineTextAlignment(.center).padding(16)
    }

    private func row(_ entry: FileEntry) -> some View {
        Button { folder = entry.path } label: {
            HStack(spacing: 8) {
                FileGlyph(name: entry.name, isDir: true, size: 16)
                Text(entry.name).font(.plain).foregroundStyle(DS.text).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Icon("chevron.right", size: 12).foregroundStyle(DS.muted)
            }
            .padding(.horizontal, 8).frame(height: DS.Height.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A folder can't go into itself.
        .disabled(items.contains { $0.path == entry.path })
        .opacity(items.contains { $0.path == entry.path } ? 0.5 : 1)
    }
}

/// "Delete 3 items from Production?"
struct DeleteSheet: View {
    @Environment(\.dismiss) private var dismiss
    let items: [FileEntry]
    let place: String
    let commit: () -> Void

    var body: some View {
        HopAlert(tone: .danger, symbol: "trash", title: title,
                   message: "This permanently deletes \(items.count == 1 ? "the item" : "these items") from the server.") {
            if items.count > 1 {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(items.prefix(5)) { item in
                        HStack(spacing: 8) {
                            FileGlyph(name: item.name, isDir: item.isDir, size: 16)
                            Text(item.name).font(.plain).lineLimit(1).truncationMode(.middle).help(item.name)
                        }
                        .frame(height: DS.Height.control)
                    }
                    if items.count > 5 {
                        Text("And \(items.count - 5) more").font(.detail).foregroundStyle(DS.muted)
                            .frame(height: DS.Height.control)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background(DS.field.opacity(0.45)).box()
            }
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Delete") { commit(); dismiss() }.buttonStyle(.borderedProminent).tint(.red).keyboardShortcut(.defaultAction)
        }
    }

    private var title: String {
        items.count == 1 ? "Delete “\(items[0].name)” from \(place)?" : "Delete \(items.count) items from \(place)?"
    }
}

/// "Check this server's identity": first connection to an SSH server.
struct HostKeySheet: View {
    let prompt: HostKeyPrompt

    var body: some View {
        HopAlert(tone: .info, symbol: "checkmark.shield", title: "Check this server’s identity",
                   message: "This is your first connection to \(prompt.key.host). Make sure this fingerprint matches the one from your host. Hop will remember it and refuse to connect if it ever changes.") {
            DetailBox(text: "\(prompt.key.keyType.uppercased().replacingOccurrences(of: "SSH-", with: ""))  ·  \(prompt.key.fingerprint)")
        } actions: {
            Button("Cancel") { prompt.answer(false) }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Connect") { prompt.answer(true) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .interactiveDismissDisabled()
    }
}

/// Ask for a password (or a key's passphrase) before connecting.
struct PasswordSheet: View {
    @Environment(\.dismiss) private var dismiss
    let site: Site
    let onConnect: (String, Bool) -> Void
    @State private var password = ""
    @State private var remember = true

    private var isKey: Bool { if case .privateKey = site.auth { true } else { false } }

    var body: some View {
        HopAlert(tone: .info, symbol: "key",
                   title: isKey ? "Unlock your key" : "Sign in to \(site.displayName)",
                   message: isKey ? "Enter the passphrase for this key to sign in to \(site.displayName)."
                                  : "Enter the password for \(site.username)@\(site.host).") {
            VStack(alignment: .leading, spacing: 12) {
                DSField(placeholder: isKey ? "Passphrase" : "Password", text: $password, secure: true, eager: true)
                    .onSubmit(submit)
                Toggle("Save in Keychain", isOn: $remember).toggleStyle(.checkbox)
            }
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button(isKey ? "Unlock" : "Connect", action: submit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }

    private func submit() {
        onConnect(password, remember)
        dismiss()
    }
}

/// Why a connection failed, said the way the design says it.
struct FailureSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let failure: ConnectFailure
    let retry: () -> Void
    let edit: () -> Void
    let askPassword: () -> Void

    var body: some View {
        switch failure.error {
        case .HostKeyChanged(let host, let fingerprint, let file, let line):
            HopAlert(tone: .danger, symbol: "exclamationmark.shield", title: "Server identity has changed",
                       message: "The key for \(host) doesn’t match the one you trusted before. The server may have been reinstalled, or someone may be intercepting the connection.") {
                VStack(alignment: .leading, spacing: 8) {
                    DetailBox(text: "New key  \(fingerprint)")
                    Text("If your host confirms the change, remove line \(line) from \(file) and connect again.")
                        .font(.detail).foregroundStyle(DS.muted).paragraph()
                }
            } actions: {
                Button("Show file") {
                    app.workspace.reveal([file])
                }
                .buttonStyle(.bordered)
                Button("Disconnect") { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        case .Authentication:
            HopAlert(tone: .danger, symbol: "key.fill", title: "Sign-in failed", message: authMessage) {
                DetailBox(text: failure.text)
            } actions: {
                Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                Button("Edit server…") { dismiss(); edit() }.buttonStyle(.bordered)
                if isPassword {
                    Button("Enter password…") { dismiss(); askPassword() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                } else {
                    Button("Try again") { dismiss(); retry() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
        default:
            HopAlert(tone: .danger, symbol: "exclamationmark.triangle", title: "Couldn’t connect to \(failure.site.displayName)",
                       message: "\(failure.site.host) didn’t answer on port \(failure.site.port). Check the address, and that the server is online.") {
                DetailBox(text: failure.text)
            } actions: {
                Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                Button("Edit server…") { dismiss(); edit() }.buttonStyle(.bordered)
                Button("Try again") { dismiss(); retry() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
    }

    private var isPassword: Bool { if case .password = failure.site.auth { true } else { false } }

    private var authMessage: String {
        let s = failure.site
        switch s.auth {
        case .password: return "\(s.displayName) didn’t accept the password for the user \(s.username)."
        case .privateKey(let path): return "\(s.displayName) didn’t accept the key “\((path as NSString).lastPathComponent)” for the user \(s.username)."
        case .agent: return "\(s.displayName) didn’t accept any key from your SSH agent for the user \(s.username)."
        }
    }
}

// MARK: Batch rename

struct BatchRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let items: [FileEntry]
    /// Names already in the folder, to catch clashes with files that aren't being renamed.
    let existing: Set<String>
    let commit: ([(FileEntry, String)]) -> Void

    @State private var plan = BatchRename()

    var body: some View {
        let changes = plan.changes(items)
        let clashes = changes.filter { plan.clashes($0.1, in: changes, existing: existing) }.count
        let changing = changes.filter { $0.1 != $0.0.name }.count
        FormSheet(title: "Rename \(items.count) items") {
            Seg(selection: $plan.mode, options: [.init(value: .replace, title: "Replace text"),
                                                 .init(value: .add, title: "Add text"),
                                                 .init(value: .number, title: "Number")])
        } content: {
            VStack(spacing: 12) {
                switch plan.mode {
                case .replace:
                    FormRow(label: "Find") { DSField(placeholder: "Text to find", text: $plan.find) }
                    FormRow(label: "Replace with") { DSField(placeholder: "", text: $plan.replace) }
                    FormRow(label: "") {
                        HStack(spacing: 16) {
                            Toggle("Match case", isOn: $plan.matchCase).toggleStyle(.checkbox)
                            Toggle("Regular expression", isOn: $plan.regex).toggleStyle(.checkbox)
                        }
                    }
                case .add:
                    FormRow(label: "Add text") { DSField(placeholder: "Text to add", text: $plan.addText) }
                    FormRow(label: "Where") {
                        Seg(selection: $plan.position, options: [.init(value: .before, title: "Before name"),
                                                            .init(value: .after, title: "After name")])
                    }
                case .number:
                    FormRow(label: "New name") { DSField(placeholder: "photo", text: $plan.baseName) }
                    FormRow(label: "Start at") { DSField(placeholder: "1", text: $plan.start).frame(width: 80) }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Caption("Preview")
                    .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    .background(DS.field)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(changes.enumerated()), id: \.offset) { _, change in
                            let clash = plan.clashes(change.1, in: changes, existing: existing)
                            HStack(spacing: 8) {
                                Text(change.0.name).foregroundStyle(DS.muted).lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Icon("arrow.right", size: 12).foregroundStyle(DS.muted).frame(width: 16)
                                Text(change.1).fontWeight(.medium).foregroundStyle(clash ? DS.bad : DS.text).lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.plain)
                            .padding(.horizontal, 12).frame(height: 28)
                            .background(clash ? DS.redSoft : .clear)
                            .overlay(alignment: .top) { Divide() }
                        }
                    }
                }
                .frame(height: min(252, CGFloat(changes.count) * 28))
            }
            .box()
            if clashes > 0 { Problem("\(clashes) files would get the same name. Add a number to keep them apart.") }
        } actions: {
                Text("\(changing) of \(items.count) names will change").font(.detail).foregroundStyle(DS.muted)
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                Button(changing == 0 ? "Rename" : "Rename \(changing) item\(changing == 1 ? "" : "s")") { commit(changes); dismiss() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(changing == 0 || clashes > 0)
        }
        .onAppear {
            plan.baseName = BatchRename.suggestedBase(for: items)
        }
    }
}

/// "Quit while 3 transfers are running?"
struct QuitSheet: View {
    let count: Int
    /// Whether some of them upload edited files.
    var edits = false
    let answer: (Bool) -> Void

    var body: some View {
        HopAlert(tone: .warning, symbol: "power",
                   title: "Quit while \(count) transfer\(count == 1 ? " is" : "s are") running?",
                   message: "Quitting stops active transfers. You’ll need to restart any unfinished transfers.\(edits ? " Edited files stay on this Mac, and Hop uploads them the next time it opens." : "")") {
            Button("Cancel") { answer(false) }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Quit") { answer(true) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .interactiveDismissDisabled()
    }
}

/// Asks before quitting, over the one window that should.
struct AsksToQuit: ViewModifier {
    @Environment(AppModel.self) private var app
    let here: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { app.prompts.confirmQuit && here }, set: { _ in })) {
            QuitSheet(count: max(app.transfers.active.count, 1), edits: app.opened.isUploading) { quit in
                app.prompts.confirmQuit = false
                if quit { AppDelegate.quit(app) } else { NSApp.reply(toApplicationShouldTerminate: false) }
            }
        }
    }
}

/// "Give Hop access to your files": Full Disk Access, which macOS never asks about itself.
struct FolderAccessSheet: View {
    let answer: (_ openSettings: Bool, _ neverAgain: Bool) -> Void
    @State private var neverAgain = false

    var body: some View {
        HopAlert(tone: .info, symbol: "internaldrive", title: "Give Hop access to your files",
                 message: "Without Full Disk Access, macOS asks about each folder and keeps some closed. Turn on Hop in System Settings, then reopen Hop. If Hop isn’t in the list, add it with the +\u{00A0}button.") {
            Toggle("Don’t ask again", isOn: $neverAgain).toggleStyle(.checkbox).font(.plain)
        } actions: {
            Button("Not now") { answer(false, neverAgain) }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Open System Settings") { answer(true, neverAgain) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .interactiveDismissDisabled()
    }
}

/// Asks for Full Disk Access over the first window, and gives way to every other sheet.
struct AsksForFolderAccess: ViewModifier {
    @Environment(AppModel.self) private var app
    let window: WindowModel
    @State private var showing = false
    /// Any sheet is on the window, this one included.
    @State private var occupied = false

    private var wanted: Bool { app.folderAccess.asks && window.isFirst && !window.wantsSheet }

    func body(content: Content) -> some View {
        content
            .background(SheetWatch(occupied: $occupied))
            .onChange(of: wanted, initial: true) { decide() }
            .onChange(of: occupied) { decide() }
            .sheet(isPresented: Binding(get: { showing && wanted }, set: { _ in })) {
                FolderAccessSheet { app.folderAccess.answer(openSettings: $0, neverAgain: $1) }
                    .onAppear { app.folderAccess.wasShown() }
            }
    }

    private func decide() {
        if !wanted { showing = false } else if !occupied { showing = true }
    }
}

/// Knows when a window has a sheet, also one that only some view inside it knows about.
private struct SheetWatch: NSViewRepresentable {
    @Binding var occupied: Bool
    func makeNSView(context: Context) -> Probe { Probe { occupied = $0 } }
    func updateNSView(_ nsView: Probe, context: Context) {}

    final class Probe: NSView {
        private let changed: (Bool) -> Void
        private var tokens: [NSObjectProtocol] = []

        init(_ changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let window else { return }
            for (name, up) in [(NSWindow.willBeginSheetNotification, true), (NSWindow.didEndSheetNotification, false)] {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.changed(up) }
                })
            }
        }
    }
}

/// "Go on without the access list of “logo.png”?"
struct AccessSheet: View {
    let prompt: AccessPrompt

    var body: some View {
        HopAlert(tone: .info, symbol: "person.2", title: "Go on without the access list of “\(FilePath.leaf(of: prompt.file))”?", message: prompt.message) {
            Text(consequence)
                .font(.detail).foregroundStyle(DS.muted).fixedSize(horizontal: false, vertical: true)
        } actions: {
            Button(stop) { prompt.answer(false) }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Go on without") { prompt.answer(true) }.buttonStyle(.bordered)
        }
    }

    private var stop: String {
        switch prompt.activity {
        case .move: "Stop moving"
        case .upload: "Stop uploading"
        case .edit: "Don’t upload"
        }
    }

    private var consequence: String {
        switch prompt.activity {
        case .move: "If you go on, the same goes for everything else in this move. If you stop, no original is deleted."
        case .upload: "If you go on, the same goes for everything else in this upload. If you stop, the file on the server stays as it is."
        case .edit: "If you go on, Hop won’t ask this again for this file until you quit Hop. If you don’t, your edited copy stays on this Mac."
        }
    }
}

/// "“index.html” already exists on Production": compare the two and pick what happens.
struct ConflictSheet: View {
    let prompt: ConflictPrompt
    @State private var forAll = false

    private var c: TransferConflict { prompt.conflict }
    private var uploading: Bool { c.direction == .upload }
    private var sourcePlace: String { uploading ? "On your Mac" : "On \(prompt.host)" }
    private var targetPlace: String { uploading ? "On \(prompt.host)" : "On your Mac" }

    var body: some View {
        HopAlert(tone: .info, symbol: "doc.on.doc", title: c.changedSinceOpened ? "“\(c.name)” changed on the server" : "“\(c.name)” already exists",
                   message: c.changedSinceOpened ? "It isn’t the version you opened: someone changed it, or an upload was cut off. Replace it with your edited copy?"
                                      : uploading ? "\(prompt.host) already has a file with this name. Replace it with the one from your Mac?"
                                      : "This folder already has a file with this name. Replace it with the one from \(prompt.host)?") {
            VStack(spacing: 0) {
                row(place: sourcePlace, size: c.sourceSize, date: c.sourceModified, newer: newer(c.sourceModified, than: c.targetModified))
                Divide()
                row(place: targetPlace, size: c.targetSize, date: c.targetModified, newer: newer(c.targetModified, than: c.sourceModified))
            }
            .box()
            if !c.changedSinceOpened {
                Toggle("Do this for every conflict in this transfer", isOn: $forAll)
                    .toggleStyle(.checkbox).font(.plain)
            }
        } actions: {
            Button(c.changedSinceOpened ? "Don’t upload" : "Skip") { answer(.skip) }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            if !c.changedSinceOpened { Button("Keep both") { answer(.keepBoth) }.buttonStyle(.bordered) }
            Button("Replace") { answer(.replace) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }

    private func row(place: String, size: UInt64, date: Int64?, newer: Bool) -> some View {
        HStack(spacing: 12) {
            FileGlyph(name: c.name, isDir: false, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(place).font(.name).foregroundStyle(DS.text)
                    if newer {
                        Text("Newer").font(.section).foregroundStyle(DS.accentText)
                            .padding(.horizontal, 8).padding(.vertical, 1)
                            .background(Capsule().fill(DS.accentSoft))
                    }
                }
                Text("\(Format.bytes(size)) · \(date.map { Format.date.string(from: Date(timeIntervalSince1970: TimeInterval($0))) } ?? "date unknown")")
                    .font(.detail).foregroundStyle(DS.muted).monospacedDigit()
            }
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func newer(_ a: Int64?, than b: Int64?) -> Bool {
        guard let a, let b else { return false }
        return a > b + 2
    }

    private func answer(_ action: ConflictAction) {
        prompt.answer(ConflictReply(action: action, applyToAll: forAll))
    }
}

/// "Download “film.mov” to look at it?"
struct PreviewSheet: View {
    let files: [FileEntry]
    let size: UInt64
    let answer: (Bool) -> Void

    var body: some View {
        HopAlert(tone: .info, symbol: "eye", title: "Download \(name) to look at \(files.count == 1 ? "it" : "them")?",
                 message: "Quick Look needs a copy on this Mac, which takes a download of \(Format.bytes(size)). Hop asks from \(Format.bytes(Previews.large)), and deletes the copy after you close Quick Look.") {
            Button("Cancel") { answer(false) }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Download") { answer(true) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }

    private var name: String { files.count == 1 ? "“\(files[0].name)”" : "\(files.count) files" }
}

/// Read / write / run for owner, group and everyone, with the number beside it.
struct PermissionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let items: [FileEntry]
    let place: String
    /// The permissions, and those for files when everything inside gets them too.
    let commit: (UInt32, FilePermissions?) -> Void
    @State private var mode: UInt32 = 0o644
    @State private var files = FilePermissions(besideFolders: 0o755)
    @State var everything = false

    var body: some View {
        HopAlert(tone: .info, symbol: "lock", title: title, message: "On \(place). Enable Run to allow opening folders.") {
            if hasFolder {
                Toggle("Apply to everything inside", isOn: $everything).toggleStyle(.checkbox).font(.plain)
            }
            if everything { Text("Folders").font(.name) }
            table($mode)
            if everything {
                Text("Files").font(.name)
                table(Binding(get: { files.mode }, set: { files.set($0) }), files: $files)
                Text(files.kept == 0 ? "Links are left alone, with what they lead to."
                                     : "A dash leaves Run as each file has it. Links are left alone, with what they lead to.").font(.detail).foregroundStyle(DS.muted)
            }
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Apply") { commit(mode, everything ? files : nil); dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .onAppear {
            // With both, the table starts out as the one for folders.
            let first = items.first { $0.isDir } ?? items.first
            mode = (first?.permissions ?? (first?.isDir == true ? 0o755 : 0o644)) & PermissionNumber.bits
            files = FilePermissions(besideFolders: mode)
        }
    }

    private var hasFolder: Bool { items.contains { $0.isDir && !$0.isSymlink } }

    @ViewBuilder
    private func table(_ mode: Binding<UInt32>, files: Binding<FilePermissions>? = nil) -> some View {
        PermissionTable(mode: mode, files: files).font(.plain)
        HStack(spacing: 8) {
            Text("Number").font(.plain).foregroundStyle(DS.muted)
            PermissionNumberField(mode: mode)
            // Letters would say that nobody can run them.
            if files == nil || files?.wrappedValue.kept == 0 {
                Text(Format.permissions(mode.wrappedValue)).font(.code).foregroundStyle(DS.muted)
            }
        }
    }

    private var title: String {
        items.count == 1 ? "Permissions for “\(items[0].name)”" : "Permissions for \(items.count) items"
    }
}

/// Compare this Mac's folder with the server folder, show what would change, then run it.
struct SyncSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let browser: BrowserModel
    @AppStorage(Pref.syncDirection) private var direction = "upload"
    @AppStorage(Pref.syncCompare) private var compare = "dateAndSize"
    @AppStorage(Pref.syncDeleteMissing) private var deleteMissing = false
    @State private var plan: SyncPlan?
    @State private var working = false
    @State private var error: String?

    private var host: String { browser.connectedSite?.displayName ?? "" }
    private var deletions: Int { plan?.items.filter { $0.action == .deleteRemote || $0.action == .deleteLocal }.count ?? 0 }

    var body: some View {
        FormSheet(title: "Sync folders") {
            VStack(spacing: 0) {
                location("laptopcomputer", "This Mac", browser.local?.path ?? "")
                Divide()
                location("server.rack", host, browser.remote?.path ?? "")
            }
            .background(DS.field.opacity(0.45)).box()
            VStack(spacing: 12) {
                FormRow(label: "Direction") {
                    Seg(selection: $direction, options: [.init(value: "upload", title: "Upload"), .init(value: "download", title: "Download"),
                                                         .init(value: "mirror", title: "Mirror")])
                }
                FormRow(label: "Compare") {
                    Seg(selection: $compare, options: [.init(value: "dateAndSize", title: "Date and size"), .init(value: "size", title: "Size")])
                }
                FormRow(label: "") {
                    Toggle(direction == "download" ? "Delete files on this Mac that the server doesn’t have"
                                                   : "Delete files on the server that this Mac doesn’t have",
                           isOn: Binding(get: { deleteMissing || direction == "mirror" }, set: { deleteMissing = $0 }))
                        .toggleStyle(.checkbox).disabled(direction == "mirror")
                }
            }
            .onChange(of: direction) { plan = nil }
            .onChange(of: compare) { plan = nil }
            .onChange(of: deleteMissing) { plan = nil }

            if let plan { review(plan) }
            if let error { Problem(error) }
        } actions: {
                if working { StatusMessage(state: .working, text: "Comparing…") }
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                if let plan, !plan.items.isEmpty {
                    Button(deletions > 0 ? "Sync and delete \(deletions)" : "Sync \(plan.items.count) item\(plan.items.count == 1 ? "" : "s")") {
                        browser.runSync(plan)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent).tint(deletions > 0 ? .red : .accentColor).keyboardShortcut(.defaultAction)
                } else {
                    Button("Compare", action: run).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(working)
                }
        }
    }

    private func location(_ icon: String, _ name: String, _ path: String) -> some View {
        HStack(spacing: 8) {
            Icon(icon).foregroundStyle(DS.accentText)
            Text(name).font(.name).help(name)
            Spacer(minLength: 8)
            Text(path).font(.code).foregroundStyle(DS.muted).help(path).textSelection(.enabled)
        }
        .lineLimit(1).truncationMode(.middle)
        .frame(height: DS.Height.side).padding(.horizontal, 12)
    }

    private func review(_ plan: SyncPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(plan.items.isEmpty ? "Everything matches. \(plan.unchanged) file\(plan.unchanged == 1 ? " is" : "s are") the same on both sides."
                                    : "\(plan.items.count) to change · \(plan.unchanged) already the same")
                .font(.name)
            if !plan.items.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(plan.items.enumerated()), id: \.offset) { _, item in
                            HStack(spacing: 8) {
                                Image(systemName: icon(item.action)).foregroundStyle(color(item.action)).frame(width: 16)
                                Text(item.path).font(.detail).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 8)
                                Text(item.reason).font(.detail).foregroundStyle(DS.muted)
                                Text(Format.bytes(item.size)).font(.detail).foregroundStyle(DS.muted).monospacedDigit()
                                    .frame(width: 70, alignment: .trailing)
                            }
                            .padding(.horizontal, 12).frame(height: 28)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 220)
                .box()
                if deletions > 0 {
                    Problem("\(deletions) file\(deletions == 1 ? "" : "s") will be deleted. Files deleted on a server can’t be recovered.")
                }
            }
        }
    }

    private func icon(_ a: SyncAction) -> String {
        switch a {
        case .upload: "arrow.up.circle.fill"
        case .download: "arrow.down.circle.fill"
        case .deleteRemote, .deleteLocal: "minus.circle.fill"
        }
    }

    private func color(_ a: SyncAction) -> Color {
        switch a {
        case .upload, .download: DS.accent
        case .deleteRemote, .deleteLocal: DS.red
        }
    }

    private func run() {
        guard let site = browser.connectedSite else { return }
        let options = SyncOptions(
            direction: direction == "download" ? .download : direction == "mirror" ? .mirror : .upload,
            compare: compare == "size" ? .size : .dateAndSize,
            deleteMissing: deleteMissing || direction == "mirror",
            skip: app.syncSkip(for: site))
        working = true
        error = nil
        Task {
            do { plan = try await browser.planSync(options) } catch { self.error = describe(error) }
            working = false
        }
    }
}
