import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One file pane inside the browser card: where it is, a filter, and the file list.
struct PaneView: View {
    @Environment(AppModel.self) private var app
    @Environment(WindowModel.self) private var window
    @Bindable var pane: PaneModel
    let browser: BrowserModel
    let side: BrowserModel.Side

    /// One setting for every pane, so a choice made here is kept.
    @AppStorage(Pref.showHidden) private var showHidden = true
    @State private var editingPath = false
    @State private var pathText = ""
    @State private var renaming: [FileEntry] = []
    @State private var moving: [FileEntry] = []
    @State private var newFolder = false
    @State private var newFile = false
    @State private var confirmDelete: [FileEntry] = []
    @State private var dropTargeted = false
    @State private var permissions: [FileEntry] = []
    @FocusState private var pathFieldFocused: Bool
    @FocusState private var filterFocused: Bool
    @State private var filtering = false

    private var showsFilter: Bool { filtering || !pane.filter.isEmpty }

    private var endpoint: BrowserModel { side == .local ? browser.leftServer ?? browser : browser }

    private var otherLeaf: String {
        (side == .local ? browser.remote?.leaf : browser.local?.leaf) ?? ""
    }

    var body: some View {
        commands
            .sheet(isPresented: Binding(get: { !moving.isEmpty }, set: { if !$0 { moving = [] } })) {
                MoveSheet(pane: pane, items: moving, folder: pane.path) { folder in
                    let items = moving
                    Task { await pane.move(items, into: folder) }
                }
            }
            .sheet(item: Binding(get: { app.previews.question.flatMap { $0.pane === pane ? $0 : nil } },
                                 set: { if $0 == nil { app.previews.answer(false) } })) { question in
                PreviewSheet(files: question.files, size: question.size) { app.previews.answer($0) }
            }
            .sheet(isPresented: $newFolder) {
                NameSheet(title: "New folder", message: "In “\(pane.leaf)” on \(placeName).", symbol: "folder.badge.plus",
                          initial: "untitled folder", action: "Create") { name in
                    Task { await pane.createFolder(named: name) }
                }
            }
            .sheet(isPresented: $newFile) {
                NameSheet(title: "New file", message: "In “\(pane.leaf)” on \(placeName).", symbol: "doc.badge.plus",
                          initial: "untitled.txt", action: "Create") { name in
                    Task { await pane.createFile(named: name) }
                }
            }
            .sheet(isPresented: Binding(get: { renaming.count == 1 }, set: { if !$0 { renaming = [] } })) {
                if let item = renaming.first {
                    NameSheet(title: "Rename “\(item.name)”", message: "", symbol: "pencil", initial: item.name,
                              action: "Rename") { name in
                        Task { await pane.rename(item, to: name) }
                    }
                }
            }
            .sheet(isPresented: Binding(get: { renaming.count > 1 }, set: { if !$0 { renaming = [] } })) {
                BatchRenameSheet(items: renaming, existing: Set(pane.entries.map(\.name))) { changes in
                    Task { await pane.renameMany(changes) }
                }
            }
            .sheet(isPresented: Binding(get: { !permissions.isEmpty }, set: { if !$0 { permissions = [] } })) {
                PermissionsSheet(items: permissions, place: placeName) { mode, files in
                    let items = permissions
                    Task { await pane.setPermissions(items, mode: mode, filesInside: files) }
                }
            }
            .sheet(isPresented: Binding(get: { !confirmDelete.isEmpty }, set: { if !$0 { confirmDelete = [] } })) {
                DeleteSheet(items: confirmDelete, place: pane.site.displayName) {
                    let items = confirmDelete
                    Task { await pane.delete(items) }
                }
            }
    }

    /// The pane, and what it does when a menu command asks for it.
    private var commands: some View {
        VStack(spacing: 0) {
            // A server pane leaves the room empty, so the paths and headings of both stay level.
            if browser.showsThisMac {
                Group { if pane.isLocal { QuickLocations(pane: pane) } else { Color.clear } }
                    .frame(maxWidth: .infinity).frame(height: DS.Height.side, alignment: .bottom)
            }
            header
            if showsFilter { scopes }
            banners
            table
                .overlay {
                    if dropTargeted {
                        corner(DS.Corner.box).strokeBorder(DS.accent, lineWidth: 2).padding(4)
                    }
                }
                // Files can be dropped on an empty folder too.
                .overlay { emptyState.allowsHitTesting(false) }
            footer
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { browser.activeSide = side })
        .onChange(of: pane.selection) { _, sel in
            if !sel.isEmpty { browser.activeSide = side }
            app.previews.selectionChanged(in: pane)
        }
        .onChange(of: showHidden, initial: true) { if pane.showHidden != showHidden { pane.showHidden = showHidden } }
        .onChange(of: pane.pathEditRequest) { pathText = pane.path; editingPath = true }
        .onChange(of: pane.newFolderRequest) { newFolder = true }
        .onChange(of: pane.newFileRequest) { newFile = true }
        .onChange(of: pane.filterFocusRequest) { showFilter() }
        .onChange(of: pane.filter) { if pane.filter.isEmpty && !filterFocused { filtering = false } }
        .onChange(of: filterFocused) { _, focused in
            if !focused && pane.filter.isEmpty { filtering = false }
        }
        .onChange(of: pane.deleteRequest) { requestDelete(pane.selectedEntries) }
        .onChange(of: pane.renameRequest) { if !pane.selectedEntries.isEmpty { renaming = pane.selectedEntries } }
        .onChange(of: pane.moveRequest) { if !pane.isLocal { moving = pane.selectedEntries } }
    }

    @ViewBuilder
    private var banners: some View {
        if !pane.isLocal, let lost = endpoint.lost {
            LostBanner(lost: lost) { endpoint.reconnectNow() }
                .padding(.horizontal, 8).padding(.bottom, 8)
        } else if let error = pane.error, !pane.entries.isEmpty {
            Banner(tone: .danger, text: error, action: ("Dismiss", { pane.error = nil }))
                .padding(.horizontal, 8).padding(.bottom, 8)
        }
        searchBanner
        if let run = pane.permissionRun {
            Banner(tone: .info, text: run.text, action: run.stopping ? nil : (title: "Stop", run: { run.stop() }), progress: .some(run.fraction))
                .padding(.horizontal, 8).padding(.bottom, 8)
        }
    }

    /// Where the filter looks.
    private var scopes: some View {
        HStack(spacing: 4) {
            Text("Look in").font(.detail).foregroundStyle(DS.muted).padding(.trailing, 4)
            scope("“\(pane.leaf)” only", subfolders: false)
            scope("Subfolders too", subfolders: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.bottom, 8)
    }

    private func scope(_ title: String, subfolders: Bool) -> some View {
        let chosen = pane.searchesSubfolders == subfolders
        return Button { pane.searchesSubfolders = subfolders } label: { Text(title).font(.plain).lineLimit(1).truncationMode(.middle) }
            .buttonStyle(QuickLocationStyle(open: chosen))
            .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    @ViewBuilder
    private var searchBanner: some View {
        if let search = pane.search {
            if search.isRunning {
                Banner(tone: .info, text: search.progress, action: search.stopping ? nil : (title: "Stop", run: { pane.stopSearch() }),
                       progress: .some(nil), symbol: "magnifyingglass")
                    .padding(.horizontal, 8).padding(.bottom, 8)
            } else if let gap = search.gap {
                Banner(tone: .warning, text: gap, symbol: "exclamationmark", lines: 4)
                    .padding(.horizontal, 8).padding(.bottom, 8)
            }
        }
    }

    private var placeName: String { pane.isLocal ? "this Mac" : pane.site.displayName }

    // MARK: Header

    private func showFilter() {
        browser.activeSide = side
        editingPath = false
        filtering = true
        filterFocused = true
    }

    private func closeFilter() {
        pane.searchesSubfolders = false
        pane.filter = ""
        filtering = false
        filterFocused = false
    }

    private var header: some View {
        HStack(spacing: 4) {
            if !editingPath {
                HStack(spacing: 0) {
                    navigation("chevron.left", "Back (⌘[)", pane.canGoBack, pane.goBack)
                    navigation("chevron.right", "Forward (⌘])", pane.canGoForward, pane.goForward)
                    navigation("arrow.up", "Enclosing folder (⌘↑)", pane.canGoUp, pane.goUp)
                }
            }
            if editingPath {
                TextField("Path", text: $pathText)
                    .textFieldStyle(.plain)
                    .font(.code)
                    .modifier(InputFace(focused: true))
                    .focused($pathFieldFocused)
                    .onSubmit { editingPath = false; pane.navigate(to: pathText) }
                    .onExitCommand { editingPath = false }
                    .onAppear { pathFieldFocused = true }
                    .onChange(of: pathFieldFocused) { _, f in if !f { editingPath = false } }
            } else {
                Menu { PaneLocations(browser: browser, side: side) } label: {
                    HStack(spacing: 3) {
                        Icon(pane.isLocal ? "laptopcomputer" : "server.rack", size: 16)
                        Icon("chevron.down", size: 8)
                    }
                    .foregroundStyle(browser.activeSide == side ? DS.accentText : DS.muted)
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                .padding(.leading, 6).padding(.trailing, 3)
                .accessibilityLabel("Change pane location").help("Change pane location")
                Breadcrumb(pane: pane, rootName: pane.isLocal ? "This Mac" : pane.site.displayName, compact: showsFilter) {
                    pathText = pane.path; editingPath = true
                }
                Spacer(minLength: 0)
                if showsFilter {
                    filterField.frame(minWidth: 116, maxWidth: 184)
                        .padding(.trailing, 4)
                } else {
                    if pane.loading {
                        ProgressView().controlSize(.small).frame(width: 24)
                    } else {
                        navigation("arrow.clockwise", "Refresh (⌘R)", true, { pane.reload() })
                    }
                    navigation("magnifyingglass", "Filter folder (⌘F)", true, showFilter)
                }
            }
        }
        .padding(.horizontal, 8).frame(height: DS.Height.bar)
    }

    private func navigation(_ symbol: String, _ title: String, _ enabled: Bool,
                            _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Icon(symbol) }
            .buttonStyle(IconButtonStyle(small: true))
            .disabled(!enabled).help(title).accessibilityLabel(title)
    }

    private var filterField: some View {
        HStack(spacing: 8) {
            Icon("magnifyingglass").foregroundStyle(DS.muted)
            TextField("", text: $pane.filter).hint("Filter", shown: pane.filter.isEmpty)
                .accessibilityLabel("Filter \(pane.leaf)")
                .textFieldStyle(.plain)
                .focused($filterFocused)
                .onAppear { if filtering { filterFocused = true } }
                .onExitCommand(perform: closeFilter)
            Button(action: closeFilter) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(DS.muted)
                .accessibilityLabel("Clear and close filter").help("Clear and close filter")
        }
        .font(.plain)
        .padding(.horizontal, 8)
        .frame(height: DS.Height.control)
        .background(corner(DS.Corner.box).fill(DS.field))
        .overlay(corner(DS.Corner.box).strokeBorder(filterFocused ? DS.accent : .clear, lineWidth: 2))
    }

    // MARK: Table

    private var table: some View {
        GeometryReader { geometry in
            let showDate = geometry.size.width >= 380
            VStack(spacing: 0) {
                ColumnHeader(showDate: showDate, availableWidth: geometry.size.width, pane: pane)
                fileTable(showDate: showDate)
            }
        }
    }

    private func fileTable(showDate: Bool) -> some View {
        var tags: [String: [TagColor]] = [:]
        for entry in pane.entries {
            let own = app.tags.tags(entry, site: pane.site)
            if !own.isEmpty { tags[entry.path] = own }
        }
        return FileTable(pane: pane, browser: browser, side: side, showDate: showDate, tags: tags, dropTargeted: $dropTargeted,
                         open: open, rename: { renaming = $0 }, delete: requestDelete,
                         preview: { app.previews.toggle(in: pane) }) { AnyView(menu(for: $0)) }
    }

    @ViewBuilder
    private var emptyState: some View {
        if let error = pane.error, pane.entries.isEmpty {
            EmptyPane(title: "Can’t show this folder", message: error, symbol: "exclamationmark.triangle")
        } else if let search = pane.search {
            if pane.entries.isEmpty && !search.isRunning {
                EmptyPane(title: "No matches",
                          message: "\(search.gap == nil ? "Nothing" : "So far nothing") in “\(pane.leaf)” or the folders inside it matches “\(search.text)”.",
                          symbol: "magnifyingglass")
            }
        } else if pane.entries.isEmpty && !pane.loading {
            EmptyPane(title: pane.filter.isEmpty ? "This folder is empty" : "No matches",
                      message: pane.filter.isEmpty
                        ? (pane.isLocal ? "Drop files here to copy them to this Mac."
                                        : "Drop files here to upload them to \(pane.site.displayName).")
                        : "Nothing in “\(pane.leaf)” matches “\(pane.filter)”.",
                      symbol: pane.filter.isEmpty ? "folder" : "magnifyingglass")
        }
    }

    private func open(_ entry: FileEntry) {
        if entry.isDir || pane.isLocal {
            pane.open(entry)
        } else if app.preferences.downloadsOnDoubleClick {
            let other = side == .local ? browser.remote : browser.local
            if let other, other.isLocal { endpoint.downloadToMac([entry], folder: other.path) }
            else { downloadTo([entry]) }
        } else {
            endpoint.openRemote(entry)
        }
    }

    private func requestDelete(_ items: [FileEntry]) {
        guard !items.isEmpty else { return }
        if pane.isLocal || !app.preferences.askBeforeDelete {
            Task { await pane.delete(items) }  // local items go to the Trash, which can be undone
        } else {
            confirmDelete = items
        }
    }

    // MARK: Context menu

    @ViewBuilder
    private func menu(for items: [FileEntry]) -> some View {
        if items.isEmpty {
            pasteButton
            Button { pane.newFolderRequest += 1 } label: { Label("New Folder", systemImage: "folder.badge.plus") }
            Button { pane.newFileRequest += 1 } label: { Label("New File", systemImage: "doc.badge.plus") }
            favoriteButton(pane.path)
            Button { pane.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
            Toggle("Show Hidden Files", isOn: $showHidden)
        } else {
            if items.count == 1 {
                Button { open(items[0]) } label: { Label("Open", systemImage: "arrow.up.forward.square") }
                if pane.isLocal, !items[0].isDir { openWithMenu(items[0]) }
                if pane.search != nil {
                    Button { pane.reveal(items[0]) } label: { Label("Show in Its Folder", systemImage: "folder") }
                }
            }
            if pane.isLocal || items.contains(where: { !$0.isDir }) {
                Button { app.previews.open(items, in: pane) } label: {
                    Label("Quick Look", systemImage: "eye")
                }
            }
            if browser.connectedSite != nil {
                Divider()
                if side == .local {
                    Button { browser.upload(items) } label: {
                        Label("Copy to “\(otherLeaf)”", systemImage: "arrow.up.circle")
                    }
                } else {
                    Button { browser.download(items) } label: {
                        Label("Copy to “\(otherLeaf)”", systemImage: "arrow.down.to.line")
                    }
                }
                if !pane.isLocal {
                    Button { downloadTo(items) } label: { Label("Download to…", systemImage: "arrow.down.to.line") }
                }
            }
            Divider()
            Button { browser.copy(items, on: side) } label: { Label("Copy", systemImage: "doc.on.doc") }
            pasteButton
            Divider()
            Button { window.showInfo() } label: { Label("Get Info", systemImage: "info.circle") }
            if !pane.isLocal, items.count == 1 {
                Button { copy(pane.site.url(forPath: items[0].path)) } label: { Label("Copy URL", systemImage: "link") }
            }
            Button { copy(items.map(\.path).joined(separator: "\n")) } label: {
                Label("Copy Path", systemImage: "doc.on.doc")
            }
            if pane.isLocal {
                Button {
                    app.workspace.reveal(items.map(\.path))
                } label: { Label("Show in Finder", systemImage: "folder") }
            }
            Button { permissions = items } label: { Label("Permissions…", systemImage: "lock") }
            Menu {
                ForEach(TagColor.order) { color in
                    let on = items.allSatisfy { app.tags.tags($0, site: pane.site).contains(color) }
                    Button { app.tags.toggle(color, on: items, site: pane.site) } label: {
                        Label { Text(color.finderName) } icon: {
                            Image(nsImage: TagSwatch.image(color.color, checked: on))
                        }
                    }
                }
            } label: { Label("Tags", systemImage: "tag") }
            if items.count == 1, items[0].isDir { favoriteButton(items[0].path) }
            Divider()
            Button { renaming = items } label: {
                Label(items.count == 1 ? "Rename" : "Rename \(items.count) Items…", systemImage: "pencil")
            }
            if !pane.isLocal {
                Button { moving = items } label: { Label("Move to…", systemImage: "folder") }
            }
            Button { Task { await pane.duplicate(items) } } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
            Button { pane.newFolderRequest += 1 } label: { Label("New Folder", systemImage: "folder.badge.plus") }
            Button { pane.newFileRequest += 1 } label: { Label("New File", systemImage: "doc.badge.plus") }
            Divider()
            Button(role: .destructive) { requestDelete(items) } label: {
                Label(pane.isLocal ? "Move to Trash" : "Delete from \(pane.site.displayName)…", systemImage: "trash")
            }
        }
    }

    private func favoriteButton(_ folder: String) -> some View {
        let known = app.servers.favorite(folder, on: pane.site) != nil
        return Button { pane.toggleFavorite(folder) } label: {
            Label(known ? "Remove from Favorites" : "Add to Favorites", systemImage: known ? "star.slash" : "star")
        }
    }

    private var pasteButton: some View {
        Button { Task { await browser.paste(on: side) } } label: { Label("Paste", systemImage: "doc.on.clipboard") }
            .disabled(!browser.canPaste(on: side))
    }

    @ViewBuilder
    private func openWithMenu(_ entry: FileEntry) -> some View {
        let apps = app.workspace.apps(for: entry.path)
        Menu {
            ForEach(apps) { choice in
                Button { app.workspace.open(entry.path, with: choice.url) } label: {
                    Label { Text(choice.name + (choice.isDefault ? " (default)" : "")) } icon: { Image(nsImage: AppIcon.small(choice.url)) }
                }
            }
            if !apps.isEmpty { Divider() }
            Button("Other…") {
                let panel = NSOpenPanel()
                panel.directoryURL = URL(fileURLWithPath: "/Applications")
                panel.allowedContentTypes = [.application]
                if panel.runModal() == .OK, let chosen = panel.url {
                    app.workspace.open(entry.path, with: chosen)
                }
            }
        } label: { Label("Open With", systemImage: "square.grid.2x2") }
    }

    private func copy(_ text: String) {
        app.workspace.copy(text)
        app.toasts.show(.info, text.contains("://") ? "Link copied" : "Path copied", text)
    }

    private func downloadTo(_ items: [FileEntry]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Download Here"
        if panel.runModal() == .OK, let url = panel.url { endpoint.downloadToMac(items, folder: url.path) }
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Text(statusText).font(.status).foregroundStyle(DS.muted)
            Spacer()
            Button { showHidden.toggle() } label: { Icon(showHidden ? "eye" : "eye.slash") }
                .buttonStyle(IconButtonStyle(small: true))
                .help(showHidden ? "Hide hidden files" : "Show hidden files")
        }
        .padding(.leading, 16).padding(.trailing, 8).frame(height: DS.Height.control)
        .overlay(alignment: .top) { Divide() }
    }

    private var statusText: String {
        let sel = pane.selectedEntries.count
        let count = pane.entries.count
        let items = pane.search?.count ?? (count == 1 ? "1 item" : "\(count) items")
        return sel > 0 ? "\(items) · \(sel) selected" : items
    }
}

/// Name / Size / Date modified, in the design's small grey caps; click one to sort by it.
struct ColumnHeader: View {
    let showDate: Bool
    let availableWidth: CGFloat
    @Bindable var pane: PaneModel

    var body: some View {
        HStack(spacing: 0) {
            title("Name", key: "name").padding(.leading, TableInset.name).frame(maxWidth: .infinity, alignment: .leading)
            title("Size", key: "size").frame(width: pane.sizeWidth - TableInset.size, alignment: .trailing)
                .padding(.trailing, TableInset.size)
                .overlay(alignment: .leading) { ColumnGrip(width: $pane.sizeWidth, limit: min(150, room - (showDate ? pane.dateWidth : 0))) }
            if showDate {
                title("Date modified", key: "date").padding(.leading, 8).frame(width: pane.dateWidth, alignment: .leading)
                    .overlay(alignment: .leading) { ColumnGrip(width: $pane.dateWidth, limit: min(240, room - pane.sizeWidth)) }
            }
        }
        .padding(.trailing, TableInset.value)
        .frame(height: 28)
        .onChange(of: availableWidth, initial: true) {
            if showDate { pane.dateWidth = min(pane.dateWidth, max(48, room - pane.sizeWidth)) }
        }
        .overlay(alignment: .bottom) { Divide().padding(.horizontal, 8) }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Sort by Name") { sort("name") }
            Button("Sort by Size") { sort("size") }
            Button("Sort by Date Modified") { sort("date") }
        }
    }

    /// What Size and Date can share while names stay readable.
    private var room: CGFloat { availableWidth - TableInset.name - 60 - TableInset.value }

    private var current: (key: String, ascending: Bool) {
        guard let first = pane.sortOrder.first else { return ("name", true) }
        let key = first.keyPath == \FileEntry.sortSize ? "size" : first.keyPath == \FileEntry.sortModified ? "date" : "name"
        return (key, first.order == .forward)
    }

    private func sort(_ key: String) {
        let ascending = current.key == key ? !current.ascending : true
        let order: SortOrder = ascending ? .forward : .reverse
        switch key {
        case "size": pane.sortOrder = [KeyPathComparator(\.sortSize, order: order)]
        case "date": pane.sortOrder = [KeyPathComparator(\.sortModified, order: order)]
        default: pane.sortOrder = [KeyPathComparator(\.name, comparator: .localizedStandard, order: order)]
        }
    }

    private func title(_ text: String, key: String) -> some View {
        let on = current.key == key
        return Button {
            sort(key)
        } label: {
            HStack(spacing: 3) {
                Text(text)
                if on {
                    Image(systemName: current.ascending ? "chevron.up" : "chevron.down").font(.system(size: 7, weight: .semibold))
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(on ? DS.text : DS.muted)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ColumnGrip: View {
    @Binding var width: CGFloat
    let limit: CGFloat
    @State private var start: CGFloat?
    var body: some View {
        Rectangle().fill(DS.line).frame(width: 1, height: 12)
            .frame(width: 10, height: 26).contentShape(Rectangle())
            .onHover { if $0 { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if start == nil { start = width }
                    width = min(limit, max(48, (start ?? width) - value.translation.width))
                }
                .onEnded { _ in start = nil })
    }
}

/// Where things sit in a row of the file list, from the pane's edge; the header lines up with them.
enum TableInset {
    /// The selection, and with it the last column's right edge.
    static let value: CGFloat = 8
    static let arrow: CGFloat = 18
    static let icon = value + arrow + 2
    static let glyph: CGFloat = 16
    static let gap: CGFloat = 6
    static let name = icon + glyph + gap
    /// Right of the sizes.
    static let size: CGFloat = 16
    /// Left of the dates.
    static let date: CGFloat = 8
    /// One folder deeper.
    static let indent: CGFloat = 16
    static let row: CGFloat = 20
    /// Above the first row.
    static let top: CGFloat = 6
}

/// The user's folder, Downloads and Desktop, over a pane that shows this Mac.
struct QuickLocations: View {
    let pane: PaneModel

    var body: some View {
        HStack(spacing: 4) {
            ForEach(QuickLocation.all(home: pane.connection.homePath())) { place in
                let open = place.isOpen(at: pane.path)
                Button { pane.navigate(to: place.path) } label: {
                    HStack(spacing: 5) {
                        Icon(place.symbol)
                        Text(place.name).font(.plain).lineLimit(1).truncationMode(.middle)
                    }
                }
                .buttonStyle(QuickLocationStyle(open: open))
                .help(place.path)
                .accessibilityAddTraits(open ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
    }
}

private struct QuickLocationStyle: ButtonStyle {
    let open: Bool
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(open ? DS.accentText : DS.text)
            .padding(.horizontal, 8).frame(height: DS.Height.small)
            .background(corner(DS.Corner.control).fill(open ? DS.accentSoft : hovered || configuration.isPressed ? DS.hover : .clear))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

struct EmptyPane: View {
    let title: String
    let message: String
    var symbol = "folder"
    var action: (title: String, run: () -> Void)? = nil

    var body: some View {
        VStack(spacing: 8) {
            if action != nil {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 88, height: 88)
                    .padding(.bottom, 4).accessibilityHidden(true)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 32, weight: .light)).foregroundStyle(.tertiary)
                    .padding(.bottom, 4).accessibilityHidden(true)
            }
            Text(title).font(action == nil ? .windowTitle : .dialogTitle)
                .foregroundStyle(DS.text).lineLimit(2)
            Text(message).font(.detail).foregroundStyle(DS.muted).lineSpacing(2)
            if let action {
                Button(action.title, action: action.run).buttonStyle(.borderedProminent)
                    .controlSize(.large).padding(.top, 8)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 260)
        .padding(16)
    }
}

/// "ana › Sites › studio ⌄": click a folder to go there; the last one lists every enclosing folder.
struct Breadcrumb: View {
    let pane: PaneModel
    let rootName: String
    let compact: Bool
    let edit: () -> Void

    private var all: [(name: String, path: String)] {
        var out: [(String, String)] = [(rootName, "/")]
        var acc = ""
        for part in pane.path.split(separator: "/") {
            acc += "/" + part
            out.append((String(part), acc))
        }
        return out
    }

    var body: some View {
        let segs = all
        let shown = Array(segs.suffix(compact ? 1 : 3))
        HStack(spacing: 4) {
            ForEach(Array(shown.enumerated()), id: \.offset) { i, seg in
                if i > 0 { chevron }
                if i == shown.count - 1 {
                    Menu {
                        ForEach(Array(segs.dropLast().reversed().enumerated()), id: \.offset) { _, s in
                            Button(s.name) { pane.navigate(to: s.path) }
                        }
                        Divider()
                        Button("Go to Folder…", action: edit)
                    } label: {
                        HStack(spacing: 4) {
                            Text(seg.name).fontWeight(.semibold).truncationMode(.middle)
                            Icon("chevron.down", size: 12)
                        }
                        .foregroundStyle(DS.text)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).layoutPriority(1)
                } else {
                    Button(seg.name) { pane.navigate(to: seg.path) }
                        .buttonStyle(.plain).foregroundStyle(DS.muted)
                        .lineLimit(1)
                }
            }
        }
        .font(.plain)
        .lineLimit(1)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: edit)
        .help("Click a folder to go there. Double-click to type a path (⇧⌘G).")
    }

    private var chevron: some View {
        Icon("chevron.right", size: 12).foregroundStyle(DS.muted)
    }
}

struct ActivePaneKey: FocusedValueKey {
    typealias Value = PaneModel
}

extension FocusedValues {
    var activePane: PaneModel? {
        get { self[ActivePaneKey.self] }
        set { self[ActivePaneKey.self] = newValue }
    }
}

/// "Connection to Production lost. Reconnecting in 5 s…", counting down each second.
struct LostBanner: View {
    let lost: LostConnection
    let reconnect: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Banner(tone: .warning, text: text(at: context.date),
                   action: lost.reconnecting ? nil : ("Reconnect now", reconnect))
                .help(lost.lastError ?? "")
        }
    }

    private func text(at now: Date) -> String {
        let name = lost.site.displayName
        if lost.reconnecting { return "Connection to \(name) lost. Reconnecting…" }
        guard let at = lost.retryAt else { return "Connection to \(name) lost." }
        let secs = max(1, Int(at.timeIntervalSince(now).rounded(.up)))
        return "Connection to \(name) lost. Reconnecting in \(secs) s…"
    }
}
