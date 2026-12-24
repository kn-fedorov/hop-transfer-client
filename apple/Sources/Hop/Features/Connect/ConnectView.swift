import AppKit
import SwiftUI

/// "New Connection": saved servers in folders on the left, the selected server's details on the right.
struct ConnectView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @AppStorage(Pref.settingsTab) private var settingsTab: SettingsView.Tab = .general
    let selectedID: String?
    var initialFolder = ""
    var connected: Set<String> = []
    let connect: (Site, String?) -> Void

    @State private var selection: String?
    @State private var site = Site.newSite()
    @State private var secret = ""
    @State private var portText = "22"
    @State private var authKind = AuthKind.password
    @State private var keyPath = ""
    @State private var saveToServers = true
    @State private var saveError: String?
    @State private var attempted = false
    @State private var newFolder = false
    @State private var confirmDelete: Site?
    @State var test: ConnectionTest?

    enum AuthKind: Hashable { case key, password, agent }
    enum Proto: Hashable { case sftp, ftp, webdav, s3 }
    enum FtpSecurity: Hashable { case explicit, implicit, none }

    var body: some View {
        HStack(spacing: 0) {
            serverList.frame(width: DS.serverSidebarWidth).sidebarBackground()
                .overlay(alignment: .trailing) { Divide(vertical: true) }
            form.background(DS.workspace)
        }
        .frame(width: DS.serverSidebarWidth + 700, height: 596)
        .onAppear {
            if test == nil { test = ConnectionTest(connector: app.connector) }
            if let s = app.servers.site(id: selectedID) { load(s) } else { loadNew(in: initialFolder) }
        }
        .onDisappear { test?.clear() }
        // A move in either sidebar must survive saving this form, including any unsaved edits.
        .onChange(of: app.servers.site(id: selection)?.folder) { _, folder in
            if let folder { site.folder = folder }
        }
        .onChange(of: app.servers.lastRename) { _, change in
            if let change, site.folder == change.from { site.folder = change.to }
        }
        .onChange(of: [site.formKey, portText, secret, keyPath, "\(authKind)"]) { test?.clear(); saveError = nil }
        // A test may meet a server Hop hasn’t seen before.
        .sheet(item: Binding(get: { app.prompts.hostKey }, set: { _ in })) { HostKeySheet(prompt: $0) }
        .sheet(isPresented: $newFolder) {
            NameSheet(title: "New folder", message: "Group servers, for example by client or project.",
                      symbol: "folder.badge.plus", initial: "", action: "Create") { name in
                try app.servers.addFolder(name).check()
                site.folder = name
            }
        }
        .sheet(item: $confirmDelete) { s in
            HopAlert(tone: .danger, symbol: "trash", title: "Delete “\(s.displayName)”?",
                       message: "It’s removed from your servers, and its saved password from your Keychain.") {
                Button("Cancel") { confirmDelete = nil }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                Button("Delete") {
                    app.servers.delete(s)
                    if selection == s.id { loadNew() }
                    confirmDelete = nil
                }
                .buttonStyle(.borderedProminent).tint(.red).keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: Server list

    private var serverList: some View {
        ScrollView {
            ServerSections(library: app.servers, addServer: { folder in
                if selection == nil && !folder.isEmpty { site.folder = folder } else { loadNew(in: folder) }
            }, newFolder: { newFolder = true }, connectedIDs: connected) { siteRow($0) }
            .padding(.top, 14)
            if app.servers.sites.isEmpty {
                Text("Enter the details on the right, then click Save Server to connect later.")
                    .font(.detail).foregroundStyle(DS.muted).paragraph().padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
    }

    private func siteRow(_ s: Site) -> some View {
        ServerRow(site: s, selected: selection == s.id, connected: connected.contains(s.id)) { load(s) }
            .simultaneousGesture(TapGesture(count: 2).onEnded { load(s); submit() })
            .accessibilityAction(named: "Connect") { load(s); submit() }
            .contextMenu {
                Button("Connect") { load(s); submit() }
                PinButton(library: app.servers, serverID: s.id) { saveError = $0 }
                Button("Duplicate") {
                    let copy = s.duplicated()
                    app.servers.save(copy, secret: app.servers.secret(for: s))
                    load(copy)
                }
                MoveServerMenu(site: s, library: app.servers) { saveError = $0 }
                Divider()
                Button("Delete…", role: .destructive) { confirmDelete = s }
            }
    }

    // MARK: Form

    private var form: some View {
        VStack(spacing: 0) {
            DialogHeading(title: selection == nil ? "New connection" : site.displayName.isEmpty ? "Server" : site.displayName)
                .lineLimit(2).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).frame(minHeight: 60)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    row("Protocol") {
                        Seg(selection: protoBinding, options: [.init(value: .sftp, title: "SFTP"),
                                                               .init(value: .ftp, title: "FTP"),
                                                               .init(value: .webdav, title: "WebDAV"),
                                                               .init(value: .s3, title: "S3")])
                    }
                    protocolOptions
                    row("Name") {
                        DSField(placeholder: namePlaceholder, text: $site.name)
                    }
                    row(proto == .s3 ? "Endpoint" : "Server") {
                        HStack(alignment: .top, spacing: 8) {
                            DSField(placeholder: proto == .s3 ? "Amazon S3, or your provider’s address" : "ship.example.com",
                                    text: $site.host, wrong: wrong(.server), error: hostError)
                            Text("Port").font(.plain).foregroundStyle(DS.muted).frame(height: DS.Height.control)
                            DSField(placeholder: "", text: $portText, wrong: wrong(.port), error: portError == nil ? nil : "1–65535")
                                .frame(width: 64)
                        }
                    }
                    if proto == .s3 {
                        row("Region") { DSField(placeholder: "us-east-1", text: $site.region, wrong: wrong(.region)) }
                        row("Access key ID") { DSField(placeholder: "AKIA…", text: $site.username, mono: true, wrong: wrong(.username),
                                                        error: attempted && missingAccessKey ? "Enter the access key ID" : nil) }
                        row("Secret key") {
                            DSField(placeholder: hasSavedSecret ? "Saved in your Keychain" : "Secret access key",
                                    text: $secret, secure: true, wrong: wrong(.secret))
                        }
                    } else {
                        row("Username") { DSField(placeholder: NSUserName(), text: $site.username, wrong: wrong(.username)) }
                        if site.protocol == .sftp {
                            row("Sign in with") {
                                Seg(selection: $authKind, options: [.init(value: .key, title: "Key"),
                                                                    .init(value: .password, title: "Password"),
                                                                    .init(value: .agent, title: "SSH agent")])
                            }
                        }
                        credentialRows
                    }
                    Divide().padding(.vertical, 8)
                    row(proto == .s3 ? "Bucket" : "Remote folder") {
                        DSField(placeholder: proto == .s3 ? "All buckets, or /bucket/folder" : "Login folder", text: $site.remotePath,
                                wrong: wrong(.remoteFolder))
                    }
                    row("Local folder") {
                        HStack(spacing: 8) {
                            DSField(placeholder: "Home folder", text: $site.localPath)
                            Button("Choose…", action: chooseLocal).buttonStyle(.bordered)
                        }
                    }
                    row("Save in") {
                        HStack(spacing: 8) {
                            Picker("Server folder", selection: $site.folder) {
                                Text("No Folder").tag("")
                                ForEach(app.servers.folders, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden().frame(maxWidth: 220, alignment: .leading)
                            Button("New Folder…") { newFolder = true }.buttonStyle(.bordered)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    row("") {
                        Toggle("Save when connecting", isOn: $saveToServers).toggleStyle(.checkbox)
                    }
                }
                .padding(.horizontal, 24).padding(.top, 4).padding(.bottom, 8)
            }
            if let saveError {
                Banner(tone: .danger, text: saveError, action: ("Dismiss", { self.saveError = nil }))
                    .padding(.horizontal, 24).padding(.bottom, 8)
            }
            DialogActions {
                Button("Test connection", action: runTest).buttonStyle(.bordered).disabled(test?.running ?? false)
                    .help("Signs in with these details without opening a tab")
                testMessage.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 4).padding(.trailing, 8)
                Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                Button(selection == nil ? "Save Server" : "Save Changes") { submit(saveOnly: true) }
                    .buttonStyle(.bordered).keyboardShortcut("s", modifiers: .command)
                    .help("Save without connecting (⌘S)")
                Button("Connect") { submit() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .padding(.top, 12)
        }
    }

    private func row<C: View>(_ label: String, @ViewBuilder content: () -> C) -> some View {
        FormRow(label: label) { content() }
    }

    @ViewBuilder private var testMessage: some View {
        switch test?.state ?? .idle {
        case .idle: Color.clear.frame(height: 1)
        case .testing(let text): StatusMessage(state: .working, text: text)
        case .worked(let text): StatusMessage(state: .ok, text: text)
        case .failed(let text, _): StatusMessage(state: .bad, text: text)
        }
    }

    private func wrong(_ field: ConnectionTest.Field) -> Bool { test?.wrongField == field }

    private var namePlaceholder: String {
        if !site.host.isEmpty { return site.host }
        return proto == .s3 ? "My storage" : "My server"
    }

    /// FTP's encryption choice, and the warnings for unencrypted protocols.
    @ViewBuilder private var protocolOptions: some View {
        switch proto {
        case .ftp:
            row("Encryption") {
                VStack(alignment: .leading, spacing: 8) {
                    Seg(selection: ftpSecurity, options: [.init(value: .explicit, title: "TLS"),
                                                          .init(value: .implicit, title: "Implicit TLS"),
                                                          .init(value: .none, title: "None")])
                    if site.protocol == .ftp { plainWarning("FTP") }
                }
            }
        case .webdav:
            row("") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Use HTTPS", isOn: Binding(get: { site.protocol == .webDavs },
                                                      set: { setProtocol($0 ? .webDavs : .webDav) }))
                        .toggleStyle(.checkbox)
                    if site.protocol == .webDav { plainWarning("Plain HTTP") }
                }
            }
        default:
            EmptyView()
        }
    }

    private func plainWarning(_ what: String) -> some View {
        HStack(spacing: 8) {
            Icon("exclamationmark.triangle.fill").foregroundStyle(DS.amber)
            Text("\(what) sends your password and files unencrypted. Use encryption if the server supports it.")
                .foregroundStyle(DS.muted).fixedSize(horizontal: false, vertical: true)
        }
        .font(.detail)
    }

    @ViewBuilder private var credentialRows: some View {
        switch site.protocol == .sftp ? authKind : .password {
        case .key:
            row("Key") {
                HStack(alignment: .top, spacing: 8) {
                    DSField(placeholder: "~/.ssh/id_ed25519", text: $keyPath, wrong: wrong(.key),
                            error: attempted && keyPath.isEmpty ? "Choose your private key" : nil)
                    Menu {
                        ForEach(knownKeys, id: \.path) { k in
                            Button("\(k.name) · \(k.algorithm)") { keyPath = k.path }
                        }
                        if !knownKeys.isEmpty { Divider() }
                        Button("Other key file…", action: chooseKey)
                        Button("Manage keys…") { settingsTab = .keys; openWindow(id: "settings") }
                    } label: {
                        Text("Choose…")
                    }
                    .fixedSize()
                }
            }
            row("Passphrase") {
                DSField(placeholder: "Only if the key has one", text: $secret, secure: true, wrong: wrong(.secret))
            }
        case .password:
            row("Password") {
                VStack(alignment: .leading, spacing: 4) {
                    DSField(placeholder: hasSavedSecret ? "Saved in your Keychain" : "Asked when you connect",
                            text: $secret, secure: true, wrong: wrong(.secret))
                    Text("Kept in your macOS Keychain, never in Hop’s settings.")
                        .font(.status).foregroundStyle(DS.muted)
                }
            }
        case .agent:
            row("") {
                Text("Hop asks your SSH agent (and 1Password or Secretive, if they act as one) for a key.")
                    .font(.detail).foregroundStyle(DS.muted)
            }
        }
    }

    // MARK: State

    private var proto: Proto {
        switch site.protocol {
        case .ftp, .ftpsExplicit, .ftpsImplicit: .ftp
        case .webDav, .webDavs: .webdav
        case .s3: .s3
        default: .sftp
        }
    }

    private var protoBinding: Binding<Proto> {
        Binding(get: { proto }, set: { p in
            guard p != proto else { return }
            switch p {
            case .sftp: setProtocol(.sftp)
            case .ftp: setProtocol(.ftpsExplicit)
            case .webdav: setProtocol(.webDavs)
            case .s3: setProtocol(.s3)
            }
        })
    }

    private var ftpSecurity: Binding<FtpSecurity> {
        Binding(get: {
            switch site.protocol {
            case .ftpsImplicit: .implicit
            case .ftp: .none
            default: .explicit
            }
        }, set: { v in
            switch v {
            case .explicit: setProtocol(.ftpsExplicit)
            case .implicit: setProtocol(.ftpsImplicit)
            case .none: setProtocol(.ftp)
            }
        })
    }

    /// Keys in ~/.ssh, offered in the Key menu.
    private var knownKeys: [SshKeyInfo] { app.keys.all() }

    private func setProtocol(_ p: TransferProtocol) {
        if portText == String(defaultPort(protocol: site.protocol)) || portText.isEmpty {
            portText = String(defaultPort(protocol: p))
        }
        site.protocol = p
    }

    private var hasSavedSecret: Bool { selection != nil && app.servers.secret(for: site) != nil }

    private var hostError: String? {
        let h = site.host.trimmingCharacters(in: .whitespaces)
        if h.isEmpty { return attempted && proto != .s3 ? "Enter the server’s address" : nil }
        let ok = h.range(of: #"^[A-Za-z0-9\-\.\:\[\]_]+$"#, options: .regularExpression) != nil && !h.hasPrefix(".")
        return ok ? nil : "Use an address like ship.example.com"
    }

    private var portError: String? {
        guard let p = Int(portText), (1...65535).contains(p) else { return "Use a number from 1 to 65535" }
        return nil
    }

    private func load(_ s: Site) {
        selection = s.id
        site = s
        secret = ""
        portText = String(s.port)
        switch s.auth {
        case .password: authKind = .password; keyPath = ""
        case .privateKey(let path): authKind = .key; keyPath = path
        case .agent: authKind = .agent; keyPath = ""
        }
        saveToServers = true
        attempted = false
    }

    private func loadNew(in folder: String = "") {
        selection = nil
        site = .newSite()
        site.folder = folder
        secret = ""
        portText = "22"
        authKind = .password
        keyPath = ""
        saveToServers = true
        attempted = false
    }

    /// The site as the form describes it.
    private func filled() -> Site {
        var s = site
        s.host = s.host.trimmingCharacters(in: .whitespaces)
        s.port = UInt16(portText) ?? defaultPort(protocol: s.protocol)
        s.auth = switch site.protocol == .sftp ? authKind : .password {
        case .key: .privateKey(path: FilePath.expanded(keyPath))
        case .agent: .agent
        case .password: .password
        }
        return s
    }

    private func runTest() {
        let s = filled()
        let saved = selection == nil ? nil : app.servers.secret(for: site)
        let known = authKind == .agent && proto == .sftp ? nil : secret.isEmpty ? saved : secret
        if s.host.isEmpty && proto != .s3 { test?.fail("Enter a server address.", .server); return }
        if hostError != nil { test?.fail("Use an address like ship.example.com.", .server); return }
        if portError != nil { test?.fail("Use a port number from 1 to 65535.", .port); return }
        if proto == .s3 && s.username.trimmingCharacters(in: .whitespaces).isEmpty {
            test?.fail("Enter the access key ID.", .username); return
        }
        if proto == .sftp && authKind == .key && keyPath.isEmpty { test?.fail("Choose your private key.", .key); return }
        // FTP and WebDAV servers may let people in without a password.
        if known == nil && (proto == .s3 || proto == .sftp && authKind == .password) {
            test?.fail(proto == .s3 ? "Enter the secret key." : "Enter a password.", .secret); return
        }
        test?.run(s, secret: known)
    }

    private var missingAccessKey: Bool {
        proto == .s3 && site.username.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func submit(saveOnly: Bool = false) {
        saveError = nil
        attempted = true
        guard hostError == nil, portError == nil, !(site.protocol == .sftp && authKind == .key && keyPath.isEmpty) else { return }
        guard !missingAccessKey else { return }
        var s = filled()
        if s.displayName.isEmpty && proto == .s3 { s.name = "Amazon S3" }
        let typed = (proto == .sftp && authKind == .agent) || secret.isEmpty ? nil : secret
        if saveOnly || saveToServers {
            switch app.servers.save(s, secret: typed) {
            case .saved: break
            case .failed(let message):
                saveError = "Couldn’t save the server. \(message)"
                return
            case .credentialFailed:
                selection = s.id
                saveError = "Server saved. Couldn’t save the credential in Keychain. Try saving again."
                return
            }
        }
        if saveOnly {
            app.toasts.show(.ok, selection == nil ? "Server saved" : "Changes saved", s.displayName)
        } else {
            connect(s, typed)
        }
        dismiss()
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panel.message = "Choose your private key (not the .pub file)"
        if panel.runModal() == .OK, let url = panel.url { keyPath = url.path }
    }

    private func chooseLocal() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url { site.localPath = url.path }
    }
}
