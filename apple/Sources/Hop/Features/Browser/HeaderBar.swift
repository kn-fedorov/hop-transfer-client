import AppKit
import SwiftUI

/// One toolbar for the current tab. File navigation lives in each pane.
struct HeaderBar: View {
    @Bindable var window: WindowModel
    @Binding var showSidePanel: Bool
    @Binding var showTabs: Bool

    static let panelWidth: CGFloat = 300
    private var browser: BrowserModel { window.browser }

    var body: some View {
        HStack(spacing: 12) {
            if !showTabs {
                TrafficLights.gap
                Button { animated { showTabs = true } } label: { Icon("sidebar.left") }
                    .buttonStyle(IconButtonStyle(quiet: true)).help("Show sidebar").accessibilityLabel("Show sidebar")
            }
            Menu {
                Button("Connect to Server…") { window.openConnect(browser.connectedSite ?? browser.lastSite) }
                if let site = browser.connectedSite {
                    Button("Disconnect from \(site.displayName)") { browser.disconnect() }
                }
                Divider()
                Menu("Left Pane") { PaneLocations(browser: browser, side: .local) }
                Menu("Right Pane") { PaneLocations(browser: browser, side: .remote) }
                if !showTabs && window.tabs.count > 1 {
                    Section("Tabs") {
                        ForEach(window.tabs) { tab in
                            Button(window.title(for: tab)) { window.selectedTab = tab.id }
                        }
                    }
                }
                if !window.app.servers.sites.isEmpty {
                    Section("Saved Servers") {
                        ForEach(window.app.servers.sites) { site in
                            Button(site.displayName) { window.openServer(site, newSession: (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.command)) }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if browser.connectedSite != nil {
                        Circle().fill(browser.lost == nil ? DS.green : DS.amber).frame(width: 7, height: 7)
                            .accessibilityLabel(browser.lost == nil ? "Connected" : "Connection lost")
                    }
                    if browser.lastSite != nil && browser.remote == nil && browser.connectingTo == nil {
                        Circle().stroke(DS.sidebarMuted, lineWidth: 1.2).frame(width: 7, height: 7)
                            .accessibilityLabel("Disconnected")
                    }
                    Text(browser.isEmpty && browser.customTitle == nil ? "Hop" : window.title(for: browser))
                        .font(.sheetTitle).lineLimit(1).truncationMode(.middle)
                    Icon("chevron.down", size: 12).foregroundStyle(DS.muted)
                }
                .frame(height: DS.Height.control).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .help(browser.connectedSite.map { "\($0.hostLine) · Connect somewhere else (⌘K)" } ?? "Connect to a server (⌘K)")

            Spacer(minLength: 0)
            if let local = browser.local, let remote = browser.remote {
                HStack(spacing: 2) {
                    command(browser.paired ? "Copy Right" : "Upload", browser.paired ? "arrow.right" : "arrow.up", help: "Copy to “\(remote.leaf)” (⌘U)") {
                        browser.upload(local.selectedEntries)
                    }
                    .disabled(local.selection.isEmpty || local.loading)
                    command(browser.paired ? "Copy Left" : "Download", browser.paired ? "arrow.left" : "arrow.down", help: "Copy to “\(local.leaf)” (⌘D)") {
                        browser.download(remote.selectedEntries)
                    }
                    .disabled(remote.selection.isEmpty || remote.loading)
                    if Feature.sync {
                        command("Sync", "arrow.triangle.2.circlepath", help: "Compare and sync these folders") {
                            browser.showSync = true
                        }
                        .disabled(browser.paired)
                    }
                }
                .disabled(browser.lost != nil || browser.leftServer?.lost != nil)
                separator
            }
            HStack(spacing: 6) {
                Button { browser.activePane?.newFolderRequest += 1 } label: { Icon("folder.badge.plus", size: 19) }
                    .buttonStyle(IconButtonStyle()).help("New folder (⇧⌘N)").accessibilityLabel("New folder")
                Button { browser.activePane?.renameRequest += 1 } label: { Icon("pencil", size: 19) }
                    .buttonStyle(IconButtonStyle()).help("Rename the selection").accessibilityLabel("Rename")
                    .disabled(browser.activePane?.selection.isEmpty ?? true)
            }
            separator
            HStack(spacing: 4) {
                inspector(.info, "info.circle", "Info")
                inspector(.transfers, "arrow.up.arrow.down", "Transfers", count: window.app.transfers.active.count)
            }
        }
        .padding(.leading, 18).padding(.trailing, 12)
        .frame(height: Self.height)
        .background(WindowDragArea())
    }

    static let height: CGFloat = 52

    private var separator: some View {
        Divide(vertical: true).frame(height: 18)
    }

    private func command(_ title: String, _ icon: String, help: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 5) {
                Icon(icon)
                Text(title).font(.name).fixedSize()
            }
        }
        .buttonStyle(ToolbarAction())
        .help(help)
    }

    private func inspector(_ panel: WindowModel.Panel, _ symbol: String, _ title: String, count: Int = 0) -> some View {
        let selected = showSidePanel && window.panel == panel
        return Button {
            animated {
                if !selected { window.panel = panel }
                showSidePanel = !selected
            }
        } label: {
            HStack(spacing: 4) {
                Icon(symbol, size: 19)
                if count > 0 { Text(count.formatted()).font(.section).monospacedDigit() }
            }
        }
        .buttonStyle(ToolbarAction(selected: selected))
        .accessibilityLabel(title).accessibilityValue(count > 0 ? "\(count) active" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(selected ? "Hide \(title)" : "Show \(title)")
    }
}

private struct ToolbarAction: ButtonStyle {
    var selected = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 7)
            .frame(height: 30)
            .foregroundStyle(selected ? DS.accentText : DS.text)
            .background(corner(DS.Corner.box).fill(selected ? DS.accentSoft : hovered || configuration.isPressed ? DS.hover : .clear))
            .opacity(enabled ? 1 : 0.4)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

/// Empty bar space that moves the window when dragged and zooms it on double-click.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil); return }
            window?.performDrag(with: event)
        }
    }
}

/// Puts the close, minimise and zoom buttons where the design has them:
/// the first one centred at `first`, measured from the window's top-left corner, 20 points apart.
struct TrafficLights: NSViewRepresentable {
    var first = CGPoint(x: 22, y: 22)
    /// For the browser window, which opens as large as the screen allows.
    var fillsScreen = false

    /// The room the three buttons take in a title bar, from 16 points off the window's edge.
    static var gap: some View { Color.clear.frame(width: 60, height: 12) }

    func makeNSView(context: Context) -> Probe { Probe(first: first, fillsScreen: fillsScreen) }
    func updateNSView(_ nsView: Probe, context: Context) { nsView.apply() }

    final class Probe: NSView {
        let first: CGPoint
        private let fillsScreen: Bool
        private var tokens: [NSObjectProtocol] = []

        init(first: CGPoint, fillsScreen: Bool) {
            self.first = first
            self.fillsScreen = fillsScreen
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        deinit { tokens.forEach(NotificationCenter.default.removeObserver) }

        private static var filled = false

        /// Hop opens as large as the screen allows. Only its first window, and only once:
        /// after that its size is the user's.
        private static func fillScreen(_ window: NSWindow) {
            guard !filled, window.styleMask.contains(.titled), let screen = window.screen ?? NSScreen.main else { return }
            filled = true
            if !window.styleMask.contains(.fullScreen) { window.setFrame(screen.visibleFrame, display: true) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let window else { return }
            let names: [Notification.Name] = [
                NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.didExitFullScreenNotification, NSWindow.didBecomeMainNotification,
            ]
            for name in names {
                tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                })
            }
            DispatchQueue.main.async { [weak self] in self?.watchButtons(); self?.apply() }
            // For design checks: HOP_WINDOW_SIZE=1376x836 opens the window at that size.
            if let spec = ProcessInfo.processInfo.environment["HOP_WINDOW_SIZE"] {
                let parts = spec.split(separator: "x").compactMap { Double($0) }
                if parts.count == 2 {
                    DispatchQueue.main.async { window.setContentSize(NSSize(width: parts[0], height: parts[1])) }
                }
            } else if fillsScreen {
                // After SwiftUI has put the window back where it was last time.
                DispatchQueue.main.async { Self.fillScreen(window) }
            }
        }

        /// AppKit puts the buttons back whenever it lays out the title bar, so follow their frames.
        private func watchButtons() {
            guard let window, let close = window.standardWindowButton(.closeButton) else { return }
            var views: [NSView] = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
            if let titlebar = close.superview { views.append(titlebar) }
            if let container = close.superview?.superview { views.append(container) }
            for view in views {
                view.postsFrameChangedNotifications = true
                tokens.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { DispatchQueue.main.async { self?.apply() } }
                })
            }
        }

        override func layout() {
            super.layout()
            apply()
        }

        func apply() {
            guard let window, !window.styleMask.contains(.fullScreen),
                  let close = window.standardWindowButton(.closeButton),
                  let titlebar = close.superview, let container = titlebar.superview else { return }
            // Make the title bar tall enough to hold the buttons at the design's height.
            let height = first.y * 2
            if abs(container.frame.height - height) > 0.5 {
                var frame = container.frame
                frame.origin.y += frame.height - height
                frame.size.height = height
                container.frame = frame
                titlebar.frame = container.bounds
            }
            let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            for (i, kind) in kinds.enumerated() {
                guard let button = window.standardWindowButton(kind) else { continue }
                let size = button.frame.size
                let origin = NSPoint(x: (first.x + CGFloat(i) * 20 - size.width / 2).rounded(),
                                     y: (titlebar.bounds.height - first.y - size.height / 2).rounded())
                if button.frame.origin != origin { button.setFrameOrigin(origin) }
            }
        }
    }
}

struct PaneLocations: View {
    @Environment(WindowModel.self) private var window
    let browser: BrowserModel
    let side: BrowserModel.Side

    var body: some View {
        Button("This Mac") {
            if side == .local { browser.chooseLeft(nil) }
            else if browser.remote?.isLocal != true { browser.connect(to: .thisMac, secret: nil) }
        }
        if !browser.app.servers.sites.isEmpty {
            Section("Servers") {
                ForEach(browser.app.servers.sites) { site in
                    Button(site.displayName) {
                        if side == .local { browser.chooseLeft(site) } else { browser.connect(to: site) }
                    }
                }
            }
        }
        Divider()
        Button("Connect to Server…") { window.openConnect(side: side) }
    }
}
