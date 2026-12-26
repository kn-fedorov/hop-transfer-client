import SwiftUI

struct WindowModelKey: FocusedValueKey {
    typealias Value = WindowModel
}

extension FocusedValues {
    var windowModel: WindowModel? {
        get { self[WindowModelKey.self] }
        set { self[WindowModelKey.self] = newValue }
    }
}

/// The browser window: tabs, two panes, and the Info / Transfers side panel.
struct ContentView: View {
    @Environment(AppModel.self) private var app
    @State private var window: WindowModel?
    @AppStorage(Pref.restoreTabs) private var restoreTabs = false

    var body: some View {
        Group {
            if app.lock.isLocked {
                // Takes the place of everything, sheets included, so nothing is left to see or read out.
                LockedView(asksToQuit: window?.isFirst ?? false)
            } else if let window {
                MainWindow(window: window).environment(window)
            } else {
                Color.clear
            }
        }
        .onChange(of: app.lock.isLocked, initial: true) { _, locked in
            guard !locked, window == nil else { return }
            let first = app.firstWindow == nil
            window = WindowModel(app: app, restore: first && restoreTabs)
            if first { app.firstWindow = window }
        }
        .onChange(of: restoreTabs) { _, enabled in
            guard let window, window.isFirst else { return }
            app.servers.remember(enabled ? window.bookmarks : nil)
        }
        .onChange(of: restoreTabs ? window?.bookmarks : nil) { _, snapshot in
            if window?.isFirst == true && !app.lock.isLocked { app.servers.remember(snapshot) }
        }
        .task { await app.folderAccess.check() }
        // Here rather than in the window's contents, as tabs live on while Hop is locked.
        .onChange(of: app.networkChanges) { for tab in window?.tabs ?? [] { tab.networkChanged(online: app.online) } }
        .onChange(of: app.transfers.completed) { for tab in window?.tabs ?? [] { tab.transfersFinished() } }
        .onChange(of: app.resets) {
            for tab in window?.tabs ?? [] { tab.dispose() }
            window = WindowModel(app: app)
            if app.firstWindow == nil { app.firstWindow = window }
        }
    }
}

struct MainWindow: View {
    @Environment(AppModel.self) private var app
    @Bindable var window: WindowModel
    @AppStorage("showSidePanel") private var showSidePanel = false

    private var browser: BrowserModel { window.browser }

    /// Only one window shows the quit question: the first browser window.
    private var isFrontWindow: Bool { window.isFirst }

    @AppStorage("showTabs") private var showTabs = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var browser = browser
        HStack(spacing: 0) {
            if showTabs {
                TabSidebar(window: window, showTabs: $showTabs)
                    .frame(width: DS.serverSidebarWidth)
                    .transition(.move(edge: .leading))
            }
            VStack(spacing: 0) {
                HeaderBar(window: window, showSidePanel: $showSidePanel, showTabs: $showTabs)
                Divide()
                HStack(spacing: 0) {
                    panes.id(browser.id)
                    if showSidePanel {
                        SidePanel(browser: browser)
                            .frame(width: HeaderBar.panelWidth)
                            .overlay(alignment: .leading) { Divide(vertical: true) }
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }
            .background(DS.workspace)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(TrafficLights(first: CGPoint(x: 22, y: HeaderBar.height / 2), fillsScreen: true))
        .background { DS.side.ignoresSafeArea() }
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: 8) {
                ForEach(app.toasts.all) { t in
                    ToastView(toast: t) { app.toasts.dismiss(t) }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .padding(24)
            .animation(reduceMotion ? nil : .snappy, value: app.toasts.all)
        }
        .navigationTitle(browser.connectedSite?.displayName ?? "Hop")
        .background(TabShortcuts(model: window))
        .focusedSceneValue(\.windowModel, window)
        .focusedSceneValue(\.activePane, browser.activePane)
        .sheet(isPresented: $window.showConnect) {
            ConnectView(selectedID: window.connectSiteID, initialFolder: window.connectFolder,
                        connected: window.connectedIDs) { site, secret in
                switch window.connectSide {
                case .local: browser.chooseLeft(site, secret: secret)
                case .remote:
                    if let secret { browser.connect(to: site, secret: secret) } else { browser.connect(to: site) }
                case nil: window.openServer(site, secret: secret, fromForm: true)
                }
            }
        }
        .sheet(item: $window.renaming) { tab in
            NameSheet(title: "Rename tab", message: "The saved server name stays the same.",
                      symbol: "pencil", initial: tab.title, action: "Rename", fileName: false) { tab.customTitle = $0 }
        }
        .sheet(item: $window.closing) { tab in
            HopAlert(tone: .warning, symbol: "exclamationmark.triangle", title: "Close “\(tab.title)”?",
                       message: "A file operation is still in progress. Closing this tab may interrupt it.") {
                Button("Cancel") { window.closing = nil }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                Button("Close tab") { window.closing = nil; window.close(tab) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        // While the Connect sheet is up it asks this itself, on top.
        .sheet(item: Binding(get: { window.showConnect ? nil : app.prompts.hostKey }, set: { _ in })) { prompt in
            HostKeySheet(prompt: prompt)
        }
        .sheet(item: $browser.passwordRequest) { site in
            PasswordSheet(site: site) { password, remember in
                if remember && !password.isEmpty {
                    var updated = site
                    if let saved = app.servers.site(id: site.id) { updated.folder = saved.folder }
                    app.servers.save(updated, secret: password)
                }
                browser.connect(to: site, secret: password)
            }
        }
        .modifier(AsksToQuit(here: isFrontWindow))
        .modifier(AsksForFolderAccess(window: window))
        .sheet(item: Binding(get: { isFrontWindow ? app.prompts.conflict : nil }, set: { _ in })) { prompt in
            ConflictSheet(prompt: prompt).interactiveDismissDisabled()
        }
        .sheet(item: Binding(get: { isFrontWindow ? app.prompts.access : nil }, set: { _ in })) { prompt in
            AccessSheet(prompt: prompt).interactiveDismissDisabled()
        }
        .sheet(isPresented: Binding(get: { Feature.sync && browser.showSync }, set: { browser.showSync = $0 })) { SyncSheet(browser: browser) }
        .sheet(item: $browser.failure) { failure in
            FailureSheet(failure: failure,
                         retry: { browser.connect(to: failure.site) },
                         edit: { window.openConnect(failure.site) },
                         askPassword: { browser.passwordRequest = failure.site })
        }
        .onChange(of: window.tabs.count) { previous, current in
            if current > previous && !showTabs { animated { showTabs = true } }
        }
        .onChange(of: window.infoRequests) { if !showSidePanel { animated { showSidePanel = true } } }
    }

    // MARK: Panes

    private var panes: some View {
        HStack(spacing: 0) {
            Group {
                if let local = browser.local {
                    PaneView(pane: local, browser: browser, side: .local)
                } else if let peer = browser.leftServer {
                    LeftConnectionView(peer: peer) { browser.chooseLeft(nil) }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
            Divide(vertical: true)
            Group {
                if let remote = browser.remote {
                    PaneView(pane: remote, browser: browser, side: .remote)
                } else if let site = browser.connectingTo {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Connecting to \(site.displayName)…").font(.windowTitle)
                        Text(site.hostLine).font(.detail).foregroundStyle(DS.muted)
                        Button("Cancel") { browser.cancelConnect() }.buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let last = browser.lastSite {
                    EmptyPane(title: last.displayName, message: last.hostLine,
                              action: ("Reconnect", { window.reconnect(browser) }))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        EmptyPane(title: "Choose a location",
                                  message: "Connect to a server or browse another folder on this Mac.",
                                  action: ("Connect to Server…", { window.openConnect(side: .remote) }))
                        Button("Browse This Mac") { browser.connect(to: .thisMac, secret: nil) }
                            .buttonStyle(.link)
                    }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct LeftConnectionView: View {
    @Bindable var peer: BrowserModel
    let cancel: () -> Void
    var body: some View {
        VStack(spacing: 12) {
            if peer.connectingTo != nil { ProgressView().controlSize(.small) }
            Text(peer.failure?.text ?? peer.sessionSite?.displayName ?? "Choose a location")
            if let site = peer.lastSite, peer.connectingTo == nil { Button(peer.failure == nil ? "Connect" : "Retry") { peer.connect(to: site) } }
            Button("Use This Mac", action: cancel)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $peer.passwordRequest) { site in
            PasswordSheet(site: site) { password, remember in
                if remember { peer.app.servers.save(site, secret: password) }
                peer.connect(to: site, secret: password)
            }
        }
    }
}

/// The full-height tab list on the left of the browser window.
struct TabSidebar: View {
    @Bindable var window: WindowModel
    @Binding var showTabs: Bool
    @State private var creatingFolder = false
    @State private var deleting: Site?
    /// A folder is dragged over the sidebar.
    @State private var folderOver = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                TrafficLights.gap
                Spacer(minLength: 0)
                Button { animated { showTabs = false } } label: { Icon("sidebar.left") }
                    .buttonStyle(IconButtonStyle(quiet: true)).help("Hide sidebar").accessibilityLabel("Hide sidebar")
            }
            .padding(.leading, 16).padding(.trailing, 8)
            .frame(height: HeaderBar.height)
            .background(WindowDragArea())

            TabList(window: window)
            ScrollView {
                FavoriteSection(library: window.app.servers, open: { window.openFavorite($0) },
                                openInNewTab: { window.openFavorite($0, inNewTab: true) }, targeted: folderOver)
                let connectedIDs = window.connectedIDs
                ServerSections(library: window.app.servers, addServer: { window.openConnect(in: $0) },
                               newFolder: { creatingFolder = true },
                               connectedIDs: connectedIDs) { site in
                    let connected = connectedIDs.contains(site.id)
                    ServerRow(site: site, selected: false, connected: connected) {
                        window.openServer(site)
                    }
                    .highPriorityGesture(TapGesture().modifiers(.command).onEnded {
                        window.openServer(site, newSession: true)
                    })
                    .accessibilityAction(named: "Open in New Tab") { window.openServer(site, newSession: true) }
                    .contextMenu {
                        Button(connected ? "Show Tab" : "Connect") { window.openServer(site) }
                        Button("Open in New Tab") { window.openServer(site, newSession: true) }
                        Divider()
                        PinButton(library: window.app.servers, serverID: site.id) { message in
                            window.app.toasts.show(.danger, "Couldn’t update sidebar", message)
                        }
                        Button("Edit Server…") { window.openConnect(site) }
                        MoveServerMenu(site: site, library: window.app.servers) { message in
                            window.app.toasts.show(.danger, "Couldn’t move server", message)
                        }
                        Divider()
                        Button("Delete Server…", role: .destructive) { deleting = site }
                    }
                }
                .padding(.vertical, 4)
            }
            .padding(.top, 10)
            .onDrop(of: FavoriteDrop.types, delegate: FavoriteDrop(app: window.app, targeted: $folderOver))
            SidebarRow(title: "Settings", quiet: true) { Icon("gearshape") }
                action: { openWindow(id: "settings") }
                .padding(DS.sidebarInsets)
        }
        .padding(.bottom, 8)
        .sidebarBackground()
        .sheet(item: $deleting) { site in
            HopAlert(tone: .danger, symbol: "trash", title: "Delete “\(site.displayName)”?",
                       message: "Removes this saved server, its Keychain password and its favorites. Open tabs stay connected.") {
                Button("Cancel") { deleting = nil }.keyboardShortcut(.cancelAction)
                Button("Delete", role: .destructive) {
                    window.app.servers.delete(site)
                    deleting = nil
                }
                .buttonStyle(.borderedProminent).tint(.red)
            }
        }
        .sheet(isPresented: $creatingFolder) {
            NameSheet(title: "New server folder", message: "Drag saved servers into this folder.",
                      symbol: "folder.badge.plus", initial: "", action: "Create") { try window.app.servers.addFolder($0).check() }
        }
        .overlay(alignment: .trailing) { Divide(vertical: true) }
    }
}

/// A sidebar destination with a leading icon.
struct SidebarRow<Lead: View>: View {
    let title: String
    var selected = false
    var quiet = false
    var trailing: CGFloat = 8
    @ViewBuilder let lead: Lead
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: SidebarLayout.gap) {
                lead.foregroundStyle(selected ? DS.accentText : DS.muted)
                Text(title)
                    .foregroundStyle(quiet ? DS.muted : DS.text)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(SidebarRowStyle(selected: selected, trailing: trailing))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
