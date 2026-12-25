import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings uses the same navigation and row rhythm as the file browser.
struct SettingsView: View {
    static let height: CGFloat = 584

    enum Tab: String, CaseIterable, Identifiable {
        case general, transfers, sync, keys, rules, passcode, advanced
        /// The pages there are now.
        static var shown: [Tab] { allCases.filter { $0 != .sync || Feature.sync } }
        /// This page, or General when it is one that is left out.
        var page: Tab { Self.shown.contains(self) ? self : .general }
        var id: String { rawValue }
        var title: String { self == .keys ? "SSH Keys" : rawValue.capitalized }
        var icon: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .transfers: "arrow.up.arrow.down"
            case .sync: "arrow.triangle.2.circlepath"
            case .keys: "key"
            case .rules: "line.3.horizontal"
            case .passcode: "lock"
            case .advanced: "chevron.left.forwardslash.chevron.right"
            }
        }
    }

    @Environment(AppModel.self) private var app
    @AppStorage(Pref.settingsTab) private var tab: Tab = .general

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Color.clear.frame(height: DS.Height.bar).background(WindowDragArea())
                Caption("Settings").padding(.horizontal, 8).padding(.bottom, 6)
                ForEach(Tab.shown) { item in
                    SidebarRow(title: item.title, selected: item == tab.page) {
                        Icon(item.icon, size: 18)
                    } action: { tab = item }
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(width: 190)
            .sidebarBackground()
            Divide(vertical: true)
            ScrollView {
                Group {
                    switch tab.page {
                    case .general: GeneralSettings()
                    case .transfers: TransferSettings()
                    case .sync: SyncSettings()
                    case .keys: KeySettings()
                    case .rules: RuleSettings()
                    case .passcode: PasscodeSettings()
                    case .advanced: AdvancedSettings()
                    }
                }
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .id(tab.page)
            .overlay(alignment: .top) { WindowDragArea().frame(height: 24) }
        }
        .frame(width: 876, height: Self.height)
        .background(DS.surface)
        .ignoresSafeArea(.container, edges: .top)
        .background(FlatWindow())
        .background(TrafficLights())
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            app.applySettings()
        }
    }
}

/// Removes the title bar's look: the window draws its own header, edge to edge.
struct FlatWindow: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window else { return }
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.styleMask.insert(.fullSizeContentView)
            w.toolbar = nil
            w.titlebarSeparatorStyle = .none
        }
    }
}

// MARK: Building blocks

/// Heading and line of explanation at the top of a pane.
struct PageHeading: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.dialogTitle).foregroundStyle(DS.text)
            Text(subtitle).font(.plain).foregroundStyle(DS.muted)
        }
    }
}

/// One settings row: label and hint on the left, control on the right, a hairline above.
struct SettingRow<Control: View>: View {
    let title: String
    var hint: String = ""
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.plain).foregroundStyle(DS.text)
                if !hint.isEmpty { Text(hint).font(.detail).foregroundStyle(DS.muted) }
            }
            Spacer(minLength: 0)
            control
        }
        .padding(.vertical, 8)
        .frame(minHeight: DS.Height.bar)
        .overlay(alignment: .top) { Divide() }
    }
}

struct SettingsSection: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(.windowTitle).foregroundStyle(DS.text).accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 24).padding(.bottom, 8)
    }
}

/// A short number field with a unit after it.
struct UnitField: View {
    let label: String
    @Binding var value: Int
    let unit: String
    var enabled = true
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 8) {
            TextField(label, value: $value, format: .number)
                .labelsHidden().textFieldStyle(.plain).font(.plain).multilineTextAlignment(.trailing).monospacedDigit()
                .focused($focused)
                .modifier(InputFace(focused: focused)).frame(width: 56)
                .opacity(enabled ? 1 : 0.5)
                .disabled(!enabled)
            Text(unit).font(.detail).foregroundStyle(DS.muted)
        }
    }
}

// MARK: General

struct GeneralSettings: View {
    @Bindable private var theme = InterfaceTheme.shared
    @Environment(AppModel.self) private var app
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage(Pref.restoreTabs) private var restoreTabs = false
    @AppStorage(Pref.showHidden) private var showHidden = true
    @AppStorage(Pref.askBeforeDelete) private var askBeforeDelete = true
    @AppStorage(Pref.doubleClick) private var doubleClick = "open"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeading(title: "General", subtitle: "How Hop looks and how files open.")
            SettingsSection("Appearance")
            HStack(spacing: 16) {
                AppearanceChoice(value: "system", title: "System", selection: $appearance)
                AppearanceChoice(value: "light", title: "Light", selection: $appearance)
                AppearanceChoice(value: "dark", title: "Dark", selection: $appearance)
            }
            .padding(.top, 4)
            SettingRow(title: "Accent color") { colorPicker("Accent color", $theme.accent) }
            SettingRow(title: "Folder color") { colorPicker("Folder color", $theme.folders) }
            SettingsSection("Browsing")
            SettingRow(title: "Restore tabs on launch", hint: "Reopen folders and reconnect saved servers in the main window") {
                DSSwitch("Restore tabs on launch", isOn: $restoreTabs)
            }
            SettingRow(title: "Show hidden files", hint: "Files that start with a dot, like .htaccess") {
                DSSwitch("Show hidden files", isOn: $showHidden)
            }
            if app.folderAccess.isOn == true {
                SettingRow(title: "Access to folders") { StatusMessage(state: .ok, text: "Full Disk Access is on") }
            } else {
                SettingRow(title: "Access to folders", hint: "To stop macOS asking for each folder, turn on Hop under Full Disk Access") {
                    Button("Open System Settings") { app.workspace.openFolderAccess() }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            SettingRow(title: "Ask before deleting on servers", hint: "Deleted server files can’t be recovered") {
                DSSwitch("Ask before deleting on servers", isOn: $askBeforeDelete)
            }
            SettingRow(title: "Double-click a server file to") {
                Seg(selection: $doubleClick, options: [.init(value: "open", title: "Open"),
                                                       .init(value: "download", title: "Download")])
            }
        }
    }
    private func colorPicker(_ title: String, _ selection: Binding<InterfaceColor>) -> some View {
        Picker(title, selection: selection) {
            ForEach(InterfaceColor.allCases, id: \.self) { choice in
                Text(choice.rawValue).tag(choice)
            }
        }
        .labelsHidden().frame(width: 116)
    }
}

struct AppearanceChoice: View {
    let value: String
    let title: String
    @Binding var selection: String

    var body: some View {
        let on = selection == value
        Button { selection = value } label: {
            VStack(spacing: 8) {
                thumbnail
                    .frame(width: 132, height: 86)
                    .clipShape(corner(DS.Corner.menu))
                    .overlay(corner(DS.Corner.menu + (on ? 1 : 0.5)).stroke(on ? DS.accent : DS.off, lineWidth: on ? 2 : 1).padding(on ? -1 : -0.5))
                Text(title).font(.system(size: 13, weight: on ? .semibold : .medium))
                    .foregroundStyle(on ? DS.accentText : DS.text)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var thumbnail: some View {
        switch value {
        case "light": mini(dark: false)
        case "dark": mini(dark: true)
        default: mini(dark: true).overlay(alignment: .leading) { mini(dark: false).frame(width: 66, alignment: .leading).clipped() }
        }
    }

    private func mini(dark: Bool) -> some View {
        let bg = dark ? Color(hex: 0x1E1E22) : Color(hex: 0xF4F4F6)
        let pane = dark ? Color(hex: 0x2B2B31) : Color.white
        let side = dark ? Color(hex: 0x26262B) : Color(hex: 0xE9E9EE)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Circle().fill(Color(hex: 0xEC6A5E)).frame(width: 5, height: 5)
                Circle().fill(Color(hex: 0xF4BF4F)).frame(width: 5, height: 5)
                Circle().fill(Color(hex: 0x61C554)).frame(width: 5, height: 5)
            }
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 4).fill(pane)
                RoundedRectangle(cornerRadius: 4).fill(pane)
                RoundedRectangle(cornerRadius: 4).fill(side).frame(width: 26)
            }
        }
        .padding(8)
        .frame(width: 132, height: 86)
        .background(bg)
    }
}

// MARK: Transfers

struct TransferSettings: View {
    @AppStorage(Pref.conflictPolicy) private var conflict = "ask"
    @AppStorage(Pref.maxConcurrent) private var maxConcurrent = 4
    @AppStorage(Pref.limitUpload) private var limitUpload = false
    @AppStorage(Pref.uploadLimitMB) private var uploadMB = 5
    @AppStorage(Pref.limitDownload) private var limitDownload = false
    @AppStorage(Pref.downloadLimitMB) private var downloadMB = 20
    @AppStorage(Pref.keepDates) private var keepDates = true
    @AppStorage(Pref.notifyWhenDone) private var notify = true
    @AppStorage(Pref.uploadEdits) private var uploadEdits = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeading(title: "Transfers", subtitle: "How uploads and downloads behave on every server.")
            SettingsSection("When a file already exists")
            SettingRow(title: "Default action", hint: "Ask shows the comparison each time") {
                Seg(selection: $conflict, options: [.init(value: "ask", title: "Ask"), .init(value: "replace", title: "Replace"),
                                                    .init(value: "skip", title: "Skip"), .init(value: "keepBoth", title: "Keep both")])
            }
            SettingsSection("Files you open from a server")
            SettingRow(title: "Upload changes when you save", hint: "When off, your changes stay on this Mac") {
                DSSwitch("Upload changes when you save", isOn: $uploadEdits)
            }
            SettingsSection("Speed")
            SettingRow(title: "Transfers at the same time", hint: "More is faster on good connections") {
                HStack(spacing: 8) {
                    NumberStepper(value: $maxConcurrent, range: 1...16)
                    Text("at once").font(.detail).foregroundStyle(DS.muted)
                }
            }
            SettingRow(title: "Limit upload speed", hint: "Leave bandwidth for calls and streaming") {
                HStack(spacing: 8) {
                    DSSwitch("Limit upload speed", isOn: $limitUpload)
                    UnitField(label: "Upload limit", value: $uploadMB, unit: "MB/s", enabled: limitUpload)
                }
            }
            SettingRow(title: "Limit download speed") {
                HStack(spacing: 8) {
                    DSSwitch("Limit download speed", isOn: $limitDownload)
                    UnitField(label: "Download limit", value: $downloadMB, unit: "MB/s", enabled: limitDownload)
                }
            }
            SettingsSection("After transfers")
            SettingRow(title: "Keep modification dates", hint: "Copies keep the original file’s date") {
                DSSwitch("Keep modification dates", isOn: $keepDates)
            }
            SettingRow(title: "Notify when transfers finish", hint: "Only when Hop isn’t the front window") {
                DSSwitch("Notify when transfers finish", isOn: $notify)
            }
        }
    }
}

// MARK: Sync

struct SyncSettings: View {
    @AppStorage(Pref.syncCompare) private var compare = "dateAndSize"
    @AppStorage(Pref.syncDirection) private var direction = "upload"
    @AppStorage(Pref.syncDeleteMissing) private var deleteMissing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeading(title: "Sync", subtitle: "Compare a local folder with a server folder and copy the differences.")
            SettingsSection("Comparing")
            SettingRow(title: "Compare files by", hint: "Size only is faster when dates aren’t reliable") {
                Seg(selection: $compare, options: [.init(value: "dateAndSize", title: "Date and size"), .init(value: "size", title: "Size")])
            }
            SettingRow(title: "Default direction", hint: "Mirror makes the target match the source") {
                Seg(selection: $direction, options: [.init(value: "upload", title: "Upload"), .init(value: "download", title: "Download"),
                                                     .init(value: "mirror", title: "Mirror")])
            }
            SettingRow(title: "Delete files missing from the source", hint: "You’ll always see a list before anything is deleted") {
                DSSwitch("Delete files missing from the source", isOn: $deleteMissing)
            }
            AlwaysSkip()
        }
    }
}

/// Names that are left out of every transfer.
struct AlwaysSkip: View {
    @Environment(AppModel.self) private var app
    @State private var patterns: [String] = []
    @State private var newPattern = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection("Always skip")
            FlowLayout(spacing: 8) {
                ForEach(patterns, id: \.self) { p in
                    HStack(spacing: 4) {
                        Text(p).font(.code).foregroundStyle(DS.text)
                        Button { patterns.removeAll { $0 == p }; save() } label: { Icon("xmark", size: 12).frame(width: 16, height: 16) }
                            .buttonStyle(.plain).foregroundStyle(DS.muted).help("Stop skipping \(p)")
                    }
                    .padding(.leading, 8).padding(.trailing, 4).frame(height: DS.Height.small)
                    .background(Capsule().fill(DS.field))
                }
                TextField("", text: $newPattern)
                    .textFieldStyle(.plain).hint("Add pattern…", shown: newPattern.isEmpty).font(.detail)
                    .accessibilityLabel("Add pattern")
                    .padding(.horizontal, 8).frame(width: 144, height: DS.Height.small)
                    .overlay(Capsule(style: .circular).strokeBorder(DS.control))
                    .onSubmit(add)
            }
            .overlay(alignment: .top) { Divide() }
            Text("Names that match are never uploaded or downloaded. End a folder name with / to skip only folders.")
                .font(.detail).foregroundStyle(DS.muted).padding(.top, 8)
        }
        .onAppear { patterns = app.preferences.transfers.skip }
    }

    private func add() {
        let p = newPattern.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty, !patterns.contains(p) else { newPattern = ""; return }
        patterns.append(p)
        newPattern = ""
        save()
    }

    private func save() { app.preferences.setSkipPatterns(patterns) }
}

/// Lays children out in rows, wrapping when a row is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += row + spacing; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
        }
        return CGSize(width: width, height: y + row + 24)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY + 12, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}

// MARK: Keys

struct KeySettings: View {
    @Environment(AppModel.self) private var app
    @State private var keys: [SshKeyInfo] = []
    private static let shares: [CGFloat] = [0.26, 0.16, 0.3, 0.28]
    @State private var selection: SshKeyInfo.ID?
    @State private var generating = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeading(title: "SSH keys", subtitle: "Keys sign you in to SFTP servers without a password. Hop keeps the ones it makes in its own folder.")
            VStack(spacing: 0) {
                ColumnTitles(shares: Self.shares, titles: ["Name", "Type", "Fingerprint", "Used by"])
                if keys.isEmpty {
                    Text("No keys yet. Generate one, or import a key you already use.")
                        .font(.detail).foregroundStyle(DS.muted).frame(maxWidth: .infinity).padding(.vertical, 20)
                }
                ForEach(keys) { key in
                    let on = selection == key.id
                    Columns(shares: Self.shares) {
                        HStack(spacing: 8) {
                            Icon("key").foregroundStyle(on ? .white : DS.accentText)
                            Text(key.name).fontWeight(.medium)
                            if key.encrypted { Icon("lock.fill", size: 12).foregroundStyle(on ? .white : DS.muted).help("Needs a passphrase") }
                        }
                        Text(key.algorithm).foregroundStyle(on ? .white : DS.muted)
                        Text(key.fingerprint).font(.code).truncationMode(.middle).foregroundStyle(on ? .white : DS.muted)
                        Text(usedBy(key)).foregroundStyle(on ? .white : DS.muted)
                    }
                    .modifier(TableRowLook(on: on))
                    .contentShape(Rectangle())
                    .onTapGesture { selection = key.id }
                    .help(key.fingerprint)
                }
            }
            .padding(.horizontal, 4).padding(.bottom, 4)
            .box()
            .padding(.top, 16)
            HStack(spacing: 8) {
                Button("Generate…") { generating = true }.buttonStyle(.bordered)
                Button("Import…", action: importKey).buttonStyle(.bordered)
                Button("Copy public key") {
                    guard let k = selected else { return }
                    app.workspace.copy(k.publicKey)
                    message = "Copied the public key of “\(k.name)”. Add it to ~/.ssh/authorized_keys on the server."
                }
                .buttonStyle(.bordered).disabled(selected == nil)
                Spacer()
                Button("Remove") { remove() }.buttonStyle(.bordered).foregroundStyle(DS.bad)
                    .disabled(!(selected?.managed ?? false))
                    .help(selected.map { $0.managed ? "Delete this key" : "Keys in ~/.ssh are never changed by Hop" } ?? "")
            }
            .padding(.top, 16)
            if let message {
                Text(message).font(.detail).foregroundStyle(DS.muted).padding(.top, 8)
            }
        }
        .onAppear(perform: reload)
        .sheet(isPresented: $generating) {
            GenerateKeySheet { info, copied in
                reload()
                selection = info.id
                message = "Made “\(info.name)”." + (copied ? " Its public key is on the clipboard." : "")
            }
        }
    }

    private var selected: SshKeyInfo? { keys.first { $0.id == selection } }

    private func usedBy(_ key: SshKeyInfo) -> String {
        let names = app.servers.sites(using: key).map(\.displayName)
        return names.isEmpty ? "Not used" : names.joined(separator: ", ")
    }

    private func reload() { keys = app.keys.all() }

    private func importKey() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh")
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let info = try app.keys.importKey(at: url.path)
            reload()
            selection = info.id
            message = "Imported “\(info.name)”."
        } catch {
            message = describe(error)
        }
    }

    private func remove() {
        guard let k = selected, k.managed else { return }
        do {
            try app.keys.remove(k)
            selection = nil
            reload()
            message = "Removed “\(k.name)”."
        } catch {
            message = describe(error)
        }
    }
}

/// A 28-point table row, blue when selected.
struct TableRowLook: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content
            .font(.plain).foregroundStyle(on ? .white : DS.text).lineLimit(1)
            .frame(height: DS.Height.control)
            .background(corner(DS.Corner.control).fill(on ? DS.accent : .clear))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct GenerateKeySheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let done: (SshKeyInfo, Bool) -> Void
    @State private var name = "Hop key"
    @State private var kind: KeyKind = .ed25519
    @State private var passphrase = ""
    @State private var confirm = ""
    @AppStorage("copyPublicKey") private var copyPublic = true
    @State private var error: String?

    var body: some View {
        FormSheet(title: "Generate a new key") {
            VStack(spacing: 12) {
                FormRow(label: "Name") { DSField(placeholder: "Name", text: $name) }
                FormRow(label: "Type") {
                    Seg(selection: $kind, options: [.init(value: .ed25519, title: "Ed25519"), .init(value: .rsa, title: "RSA"),
                                                    .init(value: .ecdsa, title: "ECDSA")])
                }
                FormRow(label: "Passphrase") { DSField(placeholder: "Optional", text: $passphrase, secure: true) }
                FormRow(label: "Confirm") {
                    DSField(placeholder: "Optional", text: $confirm, secure: true,
                            error: !confirm.isEmpty && confirm != passphrase ? "The passphrases don’t match." : nil)
                }
                FormRow(label: "") { Toggle("Copy public key when done", isOn: $copyPublic).toggleStyle(.checkbox) }
            }
            if let error { Problem(error) }
        } actions: {
                Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                Button("Generate key", action: generate).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || passphrase != confirm)
        }
    }

    private func generate() {
        do {
            let info = try app.keys.generate(name: name, kind: kind, passphrase: passphrase)
            if copyPublic { app.workspace.copy(info.publicKey) }
            done(info, copyPublic)
            dismiss()
        } catch {
            self.error = describe(error)
        }
    }
}

// MARK: Rules

struct RuleSettings: View {
    @Environment(AppModel.self) private var app
    @State private var selection: Rule.ID?
    @State private var editing: Rule?
    private static let shares: [CGFloat] = [0.3, 0.4, 0.3]
    @AppStorage(Pref.fileMode) private var fileMode = "644"
    @AppStorage(Pref.dirMode) private var dirMode = "755"

    private var rules: [Rule] { app.rules.all }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeading(title: "Rules", subtitle: "Rules run on every transfer, top to bottom. The first rule that matches a file wins.")
            VStack(spacing: 0) {
                ColumnTitles(shares: Self.shares, titles: ["Files matching", "Action", "Servers"])
                if rules.isEmpty {
                    Text("No rules. Every file is copied as it is.").font(.detail).foregroundStyle(DS.muted)
                        .frame(maxWidth: .infinity).padding(.vertical, 20)
                }
                ForEach(rules) { rule in
                    let on = selection == rule.id
                    Columns(shares: Self.shares) {
                        Text(rule.patternText).font(.code)
                        Text(rule.actionText).foregroundStyle(on ? .white : rule.action == .neverUpload ? DS.bad : DS.text)
                        Text(serverName(rule)).foregroundStyle(on ? .white : DS.muted)
                    }
                    .modifier(TableRowLook(on: on))
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { editing = rule }
                    .simultaneousGesture(TapGesture().onEnded { selection = rule.id })
                }
            }
            .padding(.horizontal, 4).padding(.bottom, 4)
            .box()
            .padding(.top, 16)
            HStack(spacing: 8) {
                Button { editing = Rule(patterns: [], action: .neverUpload) } label: { Label("Add rule", systemImage: "plus") }
                    .buttonStyle(.bordered)
                Button("Edit…") { editing = rules.first { $0.id == selection } }.buttonStyle(.bordered).disabled(selection == nil)
                Button("Duplicate") {
                    guard let i = rules.firstIndex(where: { $0.id == selection }) else { return }
                    var copy = rules[i]
                    copy.id = UUID()
                    var all = rules
                    all.insert(copy, at: i + 1)
                    selection = copy.id
                    app.saveRules(all)
                }
                .buttonStyle(.bordered).disabled(selection == nil)
                Spacer()
                Button("Remove") { app.saveRules(rules.filter { $0.id != selection }); selection = nil }
                    .buttonStyle(.bordered).foregroundStyle(DS.bad).disabled(selection == nil)
            }
            .padding(.top, 16)
            AlwaysSkip()
            SettingsSection("Default permissions on upload")
            SettingRow(title: "New files", hint: "Applied unless a rule says otherwise") { ModeField(text: $fileMode) }
            SettingRow(title: "New folders") { ModeField(text: $dirMode) }
        }
        .sheet(item: $editing) { rule in
            RuleEditor(rule: rule, sites: app.servers.sites) { saved in
                var all = rules
                if let i = all.firstIndex(where: { $0.id == saved.id }) { all[i] = saved } else { all.append(saved) }
                selection = saved.id
                app.saveRules(all)
            }
        }
    }

    private func serverName(_ rule: Rule) -> String {
        guard let id = rule.siteID else { return "All servers" }
        return app.servers.site(id: id)?.displayName ?? "Removed server"
    }
}

/// "644  rw-r--r--"
struct ModeField: View {
    @Binding var text: String
    var body: some View {
        HStack(spacing: 8) {
            DSField(placeholder: "Permissions", text: $text, trailing: true, wrong: !valid).frame(width: 56)
            Text(valid ? Format.permissions(UInt32(text, radix: 8)) : "use 3 digits, 0–7")
                .font(.code).foregroundStyle(valid ? DS.muted : DS.bad)
                .fixedSize().frame(minWidth: 72, alignment: .leading)
        }
    }

    private var valid: Bool { text.count == 3 && UInt32(text, radix: 8) != nil }
}

struct RuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: Rule
    let sites: [Site]
    let save: (Rule) -> Void
    /// Fixed when the editor opens, so a rule can get its old action back.
    private let choices: [Rule.Action]
    @State private var patternText = ""

    init(rule: Rule, sites: [Site], save: @escaping (Rule) -> Void) {
        _rule = State(initialValue: rule)
        self.sites = sites
        self.save = save
        choices = rule.action.choices
    }

    var body: some View {
        FormSheet(title: rule.patterns.isEmpty ? "New rule" : "Edit rule") {
            VStack(spacing: 12) {
                FormRow(label: "Files matching") {
                    DSField(placeholder: "*.env, secrets/, *.pem", text: $patternText, mono: true)
                }
                FormRow(label: "Action") {
                    Seg(selection: $rule.action, options: choices.map { .init(value: $0, title: $0.label) })
                }
                if rule.action == .setPermissions {
                    FormRow(label: "Permissions") { ModeField(text: $rule.mode) }
                }
                FormRow(label: "Servers") {
                    Picker("", selection: $rule.siteID) {
                        Text("All servers").tag(String?.none)
                        ForEach(sites) { s in Text(s.displayName).tag(String?.some(s.id)) }
                    }
                    .labelsHidden().frame(width: 220, alignment: .leading)
                }
            }
            Text("Separate patterns with commas. Use * for any characters and a trailing / for folders.")
                .font(.detail).foregroundStyle(DS.muted)
        } actions: {
                Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                Button("Save rule") {
                    rule.patterns = patternText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    save(rule)
                    dismiss()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(patternText.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .onAppear { patternText = rule.patternText }
    }
}

// MARK: Advanced

struct AdvancedSettings: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Pref.connectTimeout) private var timeout = 30
    @AppStorage(Pref.keepAlive) private var keepAlive = true
    @State private var message: String?
    @State private var uninstalling = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeading(title: "Advanced", subtitle: "Change these only if a server or network needs it.")
            SettingsSection("Connections")
            SettingRow(title: "Give up connecting after") {
                HStack(spacing: 8) {
                    NumberStepper(value: $timeout, range: 5...300, step: 5)
                    Text("seconds").font(.detail).foregroundStyle(DS.muted)
                }
            }
            SettingRow(title: "Keep connections alive", hint: "Sends a small signal every 60 s so servers don’t disconnect you") {
                DSSwitch("Keep connections alive", isOn: $keepAlive)
            }
            SettingsSection("Security")
            SettingRow(title: "Trusted server keys",
                       hint: "SSH servers you’ve trusted in Hop. ~/.ssh/known_hosts is read too, never changed.") {
                Button("Show file") { revealTrustedKeys() }.buttonStyle(.bordered).controlSize(.small)
            }
            SettingsSection("Troubleshooting")
            SettingRow(title: "Warnings you’ve dismissed", hint: "Show every “don’t ask again” warning again") {
                Button("Reset warnings") {
                    app.preferences.resetWarnings()
                    message = "Hop will ask again before replacing or deleting files, and for Full Disk Access when it opens."
                }
                .buttonStyle(.bordered).controlSize(.small)
            }
            SettingRow(title: "Settings and servers", hint: "Move everything to another Mac. Passwords stay in this Mac’s Keychain.") {
                HStack(spacing: 8) {
                    Button("Export…", action: export).buttonStyle(.bordered).controlSize(.small)
                    Button("Import…", action: importSites).buttonStyle(.bordered).controlSize(.small)
                }
            }
            SettingRow(title: "Uninstall Hop",
                       hint: "Dragging Hop to the Trash leaves its data behind. This removes everything.") {
                Button("Uninstall…") { uninstalling = true }.buttonStyle(.bordered).controlSize(.small)
                    .disabled(!app.canUninstall)
            }
            if let message {
                Text(message).font(.detail).foregroundStyle(DS.muted).padding(.top, 8)
            }
        }
        .sheet(isPresented: $uninstalling) { UninstallSheet() }
    }

    private func revealTrustedKeys() {
        if let file = app.workspace.trustedKeysFile() {
            app.workspace.reveal([file])
        } else {
            message = "You haven’t trusted any servers in Hop yet."
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Hop Servers.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try app.servers.export(to: url.path)
            message = "Exported \(app.servers.sites.count) servers. No passwords are in the file."
        } catch {
            message = "Couldn’t export: \(describe(error))"
        }
    }

    private func importSites() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let before = app.servers.sites.count
        do {
            try app.servers.importServers(from: url.path)
            let added = app.servers.sites.count - before
            message = "Imported \(added) server\(added == 1 ? "" : "s")."
        } catch {
            message = "That file isn’t a Hop server list."
        }
    }
}
