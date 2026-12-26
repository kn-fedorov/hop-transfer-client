import SwiftUI
import UniformTypeIdentifiers

/// Favorite folders in the sidebar, on this Mac and on saved servers.
struct FavoriteSection: View {
    let library: ServerLibrary
    let open: (Favorite) -> Void
    let openInNewTab: (Favorite) -> Void
    /// Set while a folder is dragged over the sidebar.
    var targeted = false
    @State var hovered: String?
    @State private var expanded = true
    @State private var renaming: Favorite?
    @State private var line: Line?
    @State private var problem: String?
    @FocusState private var focused: String?

    /// Where a dragged favorite would go.
    struct Line: Equatable {
        let id: String
        let after: Bool
    }

    var body: some View {
        // Out of the way until there is one, like Pinned.
        if !library.favorites.isEmpty || targeted {
            VStack(alignment: .leading, spacing: 2) {
                ServerHeading(title: "Favorites", expanded: $expanded)
                if expanded || targeted {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(library.favorites) { row($0) }
                        if targeted { hint }
                    }
                    .padding(DS.sidebarInsets)
                }
            }
            .padding(.bottom, 10)
            .onChange(of: library.favorites.count) { old, new in if new > old { expanded = true } }
            .animation(nil, value: targeted)
            .sheet(item: $renaming) { favorite in
                NameSheet(title: "Rename favorite", message: "The folder keeps its own name.", symbol: "pencil",
                          initial: favorite.name, action: "Rename", fileName: false) { name in
                    try library.renameFavorite(favorite.id, to: name).check()
                }
            }
            .alert("Couldn’t update sidebar", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK") { problem = nil }
            } message: { Text(problem ?? "") }
        }
    }

    private var hint: some View {
        HStack(spacing: SidebarLayout.gap) {
            Icon("plus")
            Text("Add to Favorites")
        }
        .font(.sidebarLabel)
        .foregroundStyle(DS.accentText)
        .padding(.horizontal, SidebarLayout.inset)
        .frame(maxWidth: .infinity, minHeight: SidebarLayout.rowHeight, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(DS.accentSoft))
    }

    private func row(_ favorite: Favorite) -> some View {
        let place = library.site(id: favorite.serverID)?.displayName
        let active = hovered == favorite.id || focused == favorite.id
        return Button { open(favorite) } label: {
            HStack(spacing: SidebarLayout.gap) {
                Icon("folder").foregroundStyle(DS.muted)
                Text(favorite.name).foregroundStyle(DS.text).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let place, !active {
                    Text(place).font(.status).foregroundStyle(DS.sidebarMuted).lineLimit(1).truncationMode(.tail)
                }
            }
        }
        .buttonStyle(SidebarRowStyle(trailing: active ? SidebarLayout.nameInset : 12))
        .highPriorityGesture(TapGesture().modifiers(.command).onEnded { openInNewTab(favorite) })
        .help("\(favorite.path) on \(place ?? "this Mac")")
        .accessibilityValue("On \(place ?? "this Mac")")
        .contextMenu { actions(favorite) }
        .overlay(alignment: .trailing) {
            Menu { actions(favorite) } label: { Icon("ellipsis") }
                .menuStyle(.button).menuIndicator(.hidden)
                .buttonStyle(IconButtonStyle(small: true))
                .accessibilityLabel("Actions for \(favorite.name)")
                .help("Favorite actions")
                .focused($focused, equals: favorite.id)
                .padding(.trailing, 4)
                .opacity(active ? 1 : 0)
                .allowsHitTesting(active)
        }
        .onDrag { SidebarDrag.provider(SidebarDrag.favorite, favorite.id) }
        .onDrop(of: [SidebarDrag.favorite], delegate: FavoriteOrder(id: favorite.id, line: $line) { self.place($0, favorite.id, after: $1) })
        .overlay(alignment: line?.after == true ? .bottom : .top) {
            if let line, line.id == favorite.id {
                Capsule().fill(Color.accentColor).frame(height: 2)
                    .padding(.horizontal, 4).offset(y: line.after ? 2 : -2)
                    .allowsHitTesting(false)
            }
        }
        .onHover { inside in
            if inside { hovered = favorite.id } else if hovered == favorite.id { hovered = nil }
        }
    }

    @ViewBuilder
    private func actions(_ favorite: Favorite) -> some View {
        let all = library.favorites, index = all.firstIndex { $0.id == favorite.id }
        Button("Open") { open(favorite) }
        Button("Open in New Tab") { openInNewTab(favorite) }
        Divider()
        Button("Rename…") { renaming = favorite }
        Button("Move Up") { if let index, index > 0 { place(favorite.id, all[index - 1].id, after: false) } }
            .disabled(index == 0)
        Button("Move Down") { if let index, index + 1 < all.count { place(favorite.id, all[index + 1].id, after: true) } }
            .disabled(index == all.count - 1)
        Divider()
        Button("Remove from Favorites") { report(library.removeFavorite(favorite.id)) }
    }

    private func place(_ id: String, _ target: String, after: Bool) {
        report(library.placeFavorite(id, relativeTo: target, after: after))
    }

    private func report(_ result: ServerLibrary.SaveResult) {
        if case .failed(let message) = result { problem = message }
    }
}

/// Moves a favorite above or below the row under the pointer.
struct FavoriteOrder: DropDelegate {
    let id: String
    @Binding var line: FavoriteSection.Line?
    let place: (String, Bool) -> Void

    private func after(_ info: DropInfo) -> Bool { info.location.y >= SidebarLayout.rowHeight / 2 }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let next = FavoriteSection.Line(id: id, after: after(info))
        if line != next { line = next }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { if line?.id == id { line = nil } }

    func performDrop(info: DropInfo) -> Bool {
        let after = after(info)
        line = nil
        guard let provider = info.itemProviders(for: [SidebarDrag.favorite]).first else { return false }
        _ = provider.loadDataRepresentation(for: SidebarDrag.favorite) { data, _ in
            guard let data, let moved = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { place(moved, after) }
        }
        return true
    }
}

/// Makes favorites of folders dropped on the sidebar, from either list or from Finder.
struct FavoriteDrop: DropDelegate {
    let app: AppModel
    @Binding var targeted: Bool

    static let types = [UTType.fileURL, SidebarDrag.serverFiles]

    /// Folders of Hop's own lists; nil when the drag comes from another app.
    private var own: (folders: [String], site: Site)? {
        guard let from = FileTable.Coordinator.dragging else { return nil }
        return (from.dragged.filter(\.isDir).map(\.path), from.parent.pane.site)
    }

    func validateDrop(info: DropInfo) -> Bool { own.map { !$0.folders.isEmpty } ?? info.hasItemsConforming(to: [.fileURL]) }
    func dropEntered(info: DropInfo) { targeted = true }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
    func dropExited(info: DropInfo) { targeted = false }

    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        if let own {
            for folder in own.folders { Self.add(folder, on: own.site, to: app) }
            return !own.folders.isEmpty
        }
        let providers = info.itemProviders(for: [.fileURL])
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? url.hasDirectoryPath
                DispatchQueue.main.async {
                    if isFolder { Self.add(url.path, on: .thisMac, to: app) }
                    else { app.toasts.show(.info, "“\(url.lastPathComponent)” is a file", "Only folders can be favorites.") }
                }
            }
        }
        return !providers.isEmpty
    }

    static func add(_ folder: String, on site: Site, to app: AppModel) {
        if case .failed(let message) = app.servers.addFavorite(folder, on: site) {
            app.toasts.show(.info, "Nothing added to favorites", message)
        }
    }
}
