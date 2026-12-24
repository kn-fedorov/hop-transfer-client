import SwiftUI

/// Pinned items are shortcuts. The full library remains available under Servers.
struct ServerSections<Row: View>: View {
    let library: ServerLibrary
    let addServer: (String) -> Void
    let newFolder: () -> Void
    var connectedIDs: Set<String> = []
    @ViewBuilder let row: (Site) -> Row
    @State private var showPins = true
    @State private var showServers = true

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !library.pins.isEmpty {
                ServerHeading(title: "Pinned", expanded: $showPins)
                if showPins {
                    ServerList(library: library, pinnedOnly: true, addServer: addServer, connectedIDs: connectedIDs, row: row)
                }
            }
            ServerHeading(title: "Servers", expanded: $showServers, newServer: { addServer("") }, newFolder: {
                showServers = true
                newFolder()
            })
            .padding(.top, library.pins.isEmpty ? 0 : 14)
            if showServers {
                ServerList(library: library, addServer: addServer, connectedIDs: connectedIDs, row: row)
                if library.sites.isEmpty && library.folders.isEmpty {
                    Button("Add server…") { addServer("") }
                        .buttonStyle(SidebarRowStyle())
                        .foregroundStyle(DS.muted)
                        .padding(DS.sidebarInsets)
                }
            }
        }
        .onChange(of: library.pins.count) { old, new in
            if new > old { showPins = true }
        }
        .onChange(of: library.folders.count) { old, new in
            if new > old { showServers = true }
        }
    }
}

struct ServerHeading: View {
    let title: String
    @Binding var expanded: Bool
    var newServer: (() -> Void)?
    var newFolder: (() -> Void)?
    @State var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let active = hovering || focused
        HStack(spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Text(title).font(.sidebarHeading).fontWeight(.regular)
                    Icon(expanded ? "chevron.down" : "chevron.right", size: 12)
                        .opacity(active || !expanded ? 1 : 0)
                    Spacer(minLength: 0)
                }
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .help((expanded ? "Collapse " : "Expand ") + title)
            if let newServer, let newFolder {
                Menu {
                    Button("New Server…", action: newServer)
                    Button("New Folder…", action: newFolder)
                } label: { Icon("plus") }
                .menuStyle(.button).menuIndicator(.hidden)
                .buttonStyle(IconButtonStyle(small: true))
                .padding(.trailing, 4)
                .accessibilityLabel("New server or folder")
                .help("New server or folder")
                .opacity(active ? 1 : 0)
                .allowsHitTesting(active)
            }
        }
        .foregroundStyle(DS.sidebarMuted)
        .padding(.leading, 8).padding(DS.sidebarInsets)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .focused($focused)
    }
}

/// A shared layout with independent folder disclosure in each sidebar.
struct ServerList<Row: View>: View {
    let library: ServerLibrary
    var pinnedOnly = false
    let addServer: (String) -> Void
    var connectedIDs: Set<String> = []
    @ViewBuilder let row: (Site) -> Row
    enum HoverRow: Hashable {
        case server(String)
        case folder(String)
    }

    @State var hovered: HoverRow?
    @FocusState private var focused: HoverRow?
    @State private var collapsed: Set<String> = []
    @State var destination: SidebarDrop?
    @State private var moveError: String?
    @State private var renaming: FolderName?
    @State private var deleting: FolderName?

    private struct FolderName: Identifiable {
        let name: String
        var id: String { name }
    }

    var body: some View {
        let items = pinnedOnly ? library.pinnedServers.map { ServerItem.server($0.id) } : library.rootItems
        VStack(alignment: .leading, spacing: 2) {
            ForEach(items, id: \.self) { item in
                switch item {
                case .server(let id):
                    if let site = library.site(id: id) { serverRow(site) }
                case .folder(let name):
                    VStack(alignment: .leading, spacing: 2) { folderRows(name) }
                        .modifier(InsertionLine(item: item, destination: destination))
                }
            }
        }
        .padding(DS.sidebarInsets)
        .background(SidebarScroller())
        .sheet(item: $renaming) { folder in
            NameSheet(title: "Rename folder", message: "", symbol: "pencil",
                      initial: folder.name, action: "Rename") { name in
                try library.renameFolder(folder.name, to: name).check()
            }
        }
        .sheet(item: $deleting) { folder in
            DeleteFolderSheet(name: folder.name, servers: library.sites(in: folder.name).count) { delete(folder.name) }
        }
        .onChange(of: library.lastRename) { _, change in
            if let change, collapsed.remove(change.from) != nil, !change.to.isEmpty { collapsed.insert(change.to) }
        }
        .alert("Couldn’t update sidebar", isPresented: Binding(get: { moveError != nil }, set: { if !$0 { moveError = nil } })) {
            Button("OK") { moveError = nil }
        } message: { Text(moveError ?? "") }
    }

    private func serverRow(_ site: Site) -> some View {
        let key = HoverRow.server(site.id)
        let visible = hovered == key || focused == key
        let pinned = library.pins.contains(site.id)
        return row(site)
            .overlay(alignment: .leading) {
                if connectedIDs.contains(site.id) && !visible {
                    Circle().fill(DS.green.opacity(0.8)).frame(width: 5, height: 5)
                        .frame(width: SidebarLayout.nameInset).allowsHitTesting(false)
                }
                PinButton(library: library, serverID: site.id, inline: true) { moveError = $0 }
                    .labelStyle(.iconOnly)
                    .font(.system(size: 12, weight: .regular))
                    .buttonStyle(IconButtonStyle(small: true))
                    .help(pinned ? "Unpin \(site.displayName)" : "Pin \(site.displayName)")
                    .focused($focused, equals: key)
                    .padding(.leading, SidebarLayout.pinInset)
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
            }
            .onHover { track($0, key) }
            .onDrag { SidebarDrag.provider(key: .server(site.id), pinned: pinnedOnly) }
            .onDrop(of: SidebarDrag.types(pinned: pinnedOnly), delegate: drop(on: .server(site.id), parent: site.folder))
            .modifier(InsertionLine(item: .server(site.id), destination: destination))
    }

    private func drop(on item: ServerItem, parent: String = "", empty: Bool = false) -> SidebarDropDelegate {
        SidebarDropDelegate(item: item, parent: parent, empty: empty, pinned: pinnedOnly,
                            destination: $destination) { source, target in
            let result = library.place(source, relativeTo: target.item, at: target.edge, pinned: pinnedOnly)
            if case .failed(let message) = result { moveError = message }
            else if case .folder(let folder) = target.item, target.edge == .inside { collapsed.remove(folder) }
        }
    }

    private func track(_ inside: Bool, _ key: HoverRow) {
        if inside { hovered = key }
        else if hovered == key { hovered = nil }
    }

    @ViewBuilder
    private func folderActions(_ folder: String) -> some View {
        Button("Rename Folder…") { renaming = FolderName(name: folder) }
        Divider()
        Button("Add Server to Folder…") { addServer(folder) }
        Divider()
        if library.sites(in: folder).isEmpty {
            Button("Delete Folder", role: .destructive) { delete(folder) }
        } else {
            Button("Delete Folder…", role: .destructive) { deleting = FolderName(name: folder) }
        }
    }

    private func delete(_ folder: String) {
        if case .failed(let message) = library.deleteFolder(folder) { moveError = message }
    }

    @ViewBuilder
    private func folderRows(_ folder: String) -> some View {
        let open = !collapsed.contains(folder)
        let members = library.sites(in: folder)
        let showActions = hovered == .folder(folder) || focused == .folder(folder)
        Button {
            if open { collapsed.insert(folder) } else { collapsed.remove(folder) }
        } label: {
            HStack(spacing: SidebarLayout.gap) {
                FolderOutline(open: open).foregroundStyle(InterfaceTheme.shared.folders == .standard ? DS.serverFolder : InterfaceTheme.shared.folders.text).offset(y: 1)
                Text(folder).lineLimit(1).truncationMode(.middle)
            }
            .foregroundStyle(DS.serverFolder)
        }
        .buttonStyle(SidebarRowStyle(selected: destination == SidebarDrop(item: .folder(folder), edge: .inside), trailing: SidebarLayout.nameInset))
        .contextMenu { folderActions(folder) }
        .overlay(alignment: .trailing) {
            Menu {
                folderActions(folder)
            } label: { Icon("ellipsis") }
            .menuStyle(.button).menuIndicator(.hidden)
            .buttonStyle(IconButtonStyle(small: true))
            .accessibilityLabel("Actions for \(folder)")
            .help("Folder actions")
            .focused($focused, equals: .folder(folder))
            .padding(.trailing, 4)
            .opacity(showActions ? 1 : 0)
            .allowsHitTesting(showActions)
        }
        .onHover { track($0, .folder(folder)) }
        .onDrag { SidebarDrag.provider(key: .folder(folder), pinned: false) }
        .onDrop(of: SidebarDrag.types(pinned: false), delegate: drop(on: .folder(folder)))
        .onChange(of: members.map(\.id)) { old, new in
            if new.contains(where: { !old.contains($0) }) { collapsed.remove(folder) }
        }
        .accessibilityValue("\(open ? "Expanded" : "Collapsed"), \(members.count) \(members.count == 1 ? "server" : "servers")")
        .help(open ? "Collapse \(folder)" : "Expand \(folder)")
        if open {
            if members.isEmpty {
                Text("No servers")
                    .font(.sidebarLabel)
                    .foregroundStyle(DS.sidebarMuted.opacity(0.55))
                    .padding(.leading, SidebarLayout.nameInset)
                    .frame(maxWidth: .infinity, minHeight: SidebarLayout.rowHeight, alignment: .leading)
                    .contentShape(Rectangle())
                    .onDrop(of: SidebarDrag.types(pinned: false), delegate: drop(on: .folder(folder), empty: true))
            } else {
                ForEach(members) { serverRow($0) }
            }
        }
    }
}

/// Asks before deleting a folder that has servers in it. The servers stay.
struct DeleteFolderSheet: View {
    @Environment(\.dismiss) private var dismiss
    let name: String
    let servers: Int
    let commit: () -> Void

    var body: some View {
        HopAlert(tone: .info, symbol: "folder.badge.minus", title: "Delete “\(name)”?",
                 message: servers == 1 ? "The server in this folder stays in your list."
                                       : "The \(servers) servers in this folder stay in your list.") {
            Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Delete folder") { dismiss(); commit() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }
}

struct PinButton: View {
    let library: ServerLibrary
    let serverID: String
    var inline = false
    let onFailure: (String) -> Void

    var body: some View {
        let pinned = library.pins.contains(serverID)
        let image = pinned ? (inline ? "pin.fill" : "pin.slash") : "pin"
        Button(pinned ? "Unpin" : "Pin to Sidebar", systemImage: image) {
            if case .failed(let message) = library.togglePin(serverID) { onFailure(message) }
        }
    }
}

struct ServerRow: View {
    let site: Site
    let selected: Bool
    let connected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(site.displayName)
                    .foregroundStyle(DS.serverName)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(site.protocol.short)
                    .font(.status)
                    .foregroundStyle(DS.sidebarMuted)
                    .fixedSize()
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(SidebarRowStyle(selected: selected, indented: true, trailing: 12))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue("\(site.hostLine), \(connected ? "Connected" : "Not connected")")
        .help("\(site.displayName) · \(site.hostLine)" + (connected ? " · Connected" : ""))
    }
}

struct MoveServerMenu: View {
    let site: Site
    let library: ServerLibrary
    let onFailure: (String) -> Void

    var body: some View {
        Menu("Move to Folder") {
            Button("No Folder") { move("") }.disabled(site.folder.isEmpty)
            ForEach(library.folders, id: \.self) { folder in
                Button(folder) { move(folder) }.disabled(site.folder == folder)
            }
        }
    }

    private func move(_ folder: String) {
        if case .failed(let message) = library.move(site, toFolder: folder) { onFailure(message) }
    }
}

/// The open flap replaces a separate disclosure chevron.
private struct FolderOutline: View {
    let open: Bool

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 2, y: 12))
            path.addLine(to: CGPoint(x: 1.25, y: 4.5))
            path.addQuadCurve(to: CGPoint(x: 3, y: 2.75), control: CGPoint(x: 1, y: 2.75))
            path.addLine(to: CGPoint(x: 5.25, y: 2.75))
            path.addLine(to: CGPoint(x: 7.5, y: 4))
            path.addLine(to: CGPoint(x: 11.5, y: 4))
            path.addQuadCurve(to: CGPoint(x: 13.5, y: 6), control: CGPoint(x: 13.5, y: 4))
            if open {
                path.addLine(to: CGPoint(x: 13.5, y: 7))
                path.move(to: CGPoint(x: 2, y: 12))
                path.addLine(to: CGPoint(x: 3.75, y: 8.25))
                path.addQuadCurve(to: CGPoint(x: 5.75, y: 7), control: CGPoint(x: 4.25, y: 7))
                path.addLine(to: CGPoint(x: 14, y: 7))
                path.addQuadCurve(to: CGPoint(x: 14.75, y: 8.5), control: CGPoint(x: 15.5, y: 7))
                path.addLine(to: CGPoint(x: 13, y: 12))
            } else {
                path.addLine(to: CGPoint(x: 13.5, y: 12))
            }
            path.addQuadCurve(to: CGPoint(x: 11.5, y: 13), control: CGPoint(x: 12.75, y: 13))
            path.addLine(to: CGPoint(x: 3.5, y: 13))
            path.addQuadCurve(to: CGPoint(x: 2, y: 12), control: CGPoint(x: 2, y: 13))
        }
        .stroke(style: StrokeStyle(lineWidth: 1.05, lineCap: .round, lineJoin: .round))
        .frame(width: SidebarLayout.icon, height: SidebarLayout.icon)
        .accessibilityHidden(true)
    }
}
