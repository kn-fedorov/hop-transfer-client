import SwiftUI
import UniformTypeIdentifiers

/// The standard Close Window command also uses ⌘W. Handle it only in this
/// browser window, leaving sheets and utility windows to AppKit.
struct TabShortcuts: NSViewRepresentable {
    let model: WindowModel

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.model = model }

    final class Probe: NSView {
        weak var model: WindowModel?
        private var monitor: Any?

        @objc private func windowClosing(_ note: Notification) {
            model?.tabs.forEach { $0.dispose() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard let host = window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(windowClosing(_:)),
                                                   name: NSWindow.willCloseNotification, object: host)
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let model, let window, event.window === window, window.attachedSheet == nil,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
                      let key = event.charactersIgnoringModifiers else { return event }
                if key == "w" {
                    guard model.canClose(model.browser) else { return event }
                    if !event.isARepeat { model.requestClose(model.browser) }
                } else if let number = Int(key), (1...9).contains(number), number <= model.tabs.count {
                    model.selectTab(at: number - 1)
                } else { return event }
                return nil
            }
        }
    }
}

private struct TabDrag: Codable, Transferable {
    let id: UUID
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "app.hop.workspace-tab"))
            .visibility(.ownProcess)
    }
}

/// Keep workspaces visible while the server library scrolls independently.
struct TabList: View {
    let window: WindowModel
    @State private var target: UUID?

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Text("Tabs").font(.sidebarHeading).foregroundStyle(DS.sidebarMuted).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { window.newTab() } label: { Icon("plus") }
                    .buttonStyle(IconButtonStyle(small: true))
                    .help("New tab (⌘T)").accessibilityLabel("New tab")
            }
            .frame(height: 32).padding(.leading, 8).padding(.trailing, 4).padding(DS.sidebarInsets)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(window.tabs) { tab in
                            TabRow(window: window, tab: tab)
                                .draggable(TabDrag(id: tab.id))
                                .dropDestination(for: TabDrag.self) { items, point in
                                    guard let id = items.first?.id, window.tabs.contains(where: { $0.id == id }) else { return false }
                                    window.moveTab(id, relativeTo: tab.id, after: point.y >= SidebarLayout.rowHeight / 2)
                                    return true
                                } isTargeted: { inside in
                                    if inside { target = tab.id } else if target == tab.id { target = nil }
                                }
                                .overlay {
                                    if target == tab.id {
                                        RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 1)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .padding(DS.sidebarInsets)
                                .id(tab.id)
                        }
                    }
                    .background(SidebarScroller())
                }
                .frame(height: CGFloat(min(6, window.tabs.count)) * (SidebarLayout.rowHeight + 2) - 2)
                .onChange(of: window.selectedTab, initial: true) { _, id in reader.scrollTo(id) }
                .onChange(of: window.tabs.map(\.id)) { reader.scrollTo(window.selectedTab) }
            }
        }
    }
}

struct TabRow: View {
    let window: WindowModel
    let tab: BrowserModel
    @State private var hover = false

    private var state: String {
        if tab.lost != nil { return "Reconnecting" }
        if tab.connectingTo != nil { return "Connecting" }
        if tab.remote != nil { return "Connected" }
        return tab.isEmpty ? "Local" : "Disconnected"
    }

    @ViewBuilder private var indicator: some View {
        Group {
            if tab.connectingTo != nil {
                ProgressView().controlSize(.mini)
            } else if tab.isEmpty {
                Icon("laptopcomputer")
            } else if tab.remote == nil {
                Circle().stroke(DS.sidebarMuted, lineWidth: 1.2).frame(width: 7, height: 7)
            } else {
                Circle().fill(tab.lost == nil ? DS.green : DS.amber).frame(width: 7, height: 7)
            }
        }
        .frame(width: SidebarLayout.icon, height: SidebarLayout.icon)
        .accessibilityHidden(true)
    }

    var body: some View {
        SidebarRow(title: window.title(for: tab), selected: tab.id == window.selectedTab, trailing: 32) {
            indicator
        } action: { window.selectedTab = tab.id }
        .accessibilityValue(state)
        .accessibilityAction(named: "Rename Tab") { window.renaming = tab }
        .help(([state, tab.tabHelp].filter { !$0.isEmpty }).joined(separator: "\n"))
        .simultaneousGesture(TapGesture(count: 2).onEnded { window.renaming = tab })
        .overlay(alignment: .trailing) {
            Button { window.requestClose(tab) } label: { Icon("xmark", size: 12) }
                .buttonStyle(IconButtonStyle(small: true)).help("Close tab").accessibilityLabel("Close tab")
                .padding(.trailing, 4)
                .opacity(hover && window.canClose(tab) ? 1 : 0)
                .allowsHitTesting(hover && window.canClose(tab))
        }
        .onHover { hover = $0 }
        .contextMenu {
            Button("Rename Tab…") { window.renaming = tab }
            if tab.customTitle != nil { Button("Reset Tab Name") { tab.customTitle = nil } }
            if tab.connectingTo != nil {
                Button("Cancel Connection") { tab.cancelConnect() }
            } else if tab.remote != nil {
                Button("Disconnect") { tab.disconnect() }
            } else if tab.lastSite != nil {
                Button("Reconnect") { window.reconnect(tab) }
            }
            Divider()
            Button("Close Tab") { window.requestClose(tab) }.disabled(!window.canClose(tab))
        }
    }
}
