import SwiftUI
import UniformTypeIdentifiers

/// Only a server ID or a folder name travels through the local pasteboard.
enum SidebarDrag {
    static let server = UTType(exportedAs: "app.hop.saved-server")
    static let folder = UTType(exportedAs: "app.hop.server-folder")
    static let pin = UTType(exportedAs: "app.hop.pinned-server")

    static let favorite = UTType(exportedAs: "app.hop.favorite-folder")
    /// Says that a server's files are dragged. Which ones stays inside Hop.
    static let serverFiles = UTType(exportedAs: "app.hop.dragged-server-files")

    static func types(pinned: Bool) -> [UTType] { pinned ? [pin] : [server, folder] }

    static func provider(key: ServerItem, pinned: Bool) -> NSItemProvider {
        let type: UTType
        let value: String
        switch key {
        case .server(let id): type = pinned ? pin : server; value = id
        case .folder(let name): type = folder; value = name
        }
        return provider(type, value)
    }

    static func provider(_ type: UTType, _ value: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(for: type, visibility: .ownProcess) { finish in
            finish(Data(value.utf8), nil)
            return nil
        }
        return provider
    }
}

struct SidebarDrop: Equatable {
    let item: ServerItem
    let edge: ServerLibrary.Placement

    static func resolve(on row: ServerItem, parent: String, y: CGFloat, draggingFolder: Bool,
                        empty: Bool = false) -> Self {
        let height = SidebarLayout.rowHeight
        // A folder moves as one group, including when pointing at its children.
        if draggingFolder && !parent.isEmpty {
            return Self(item: .folder(parent), edge: .after)
        }
        if empty { return Self(item: row, edge: draggingFolder ? .after : .inside) }
        if case .folder = row, !draggingFolder, (height * 0.25...height * 0.75).contains(y) {
            return Self(item: row, edge: .inside)
        }
        return Self(item: row, edge: y < height / 2 ? .before : .after)
    }
}

struct SidebarDropDelegate: DropDelegate {
    let item: ServerItem
    let parent: String
    let empty: Bool
    let pinned: Bool
    @Binding var destination: SidebarDrop?
    let place: (ServerItem, SidebarDrop) -> Void

    private func target(_ info: DropInfo) -> SidebarDrop {
        SidebarDrop.resolve(on: item, parent: parent, y: info.location.y,
                            draggingFolder: info.hasItemsConforming(to: [SidebarDrag.folder]), empty: empty)
    }

    func dropEntered(info: DropInfo) { destination = target(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let next = target(info)
        if destination != next { destination = next }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if destination?.item == target(info).item { destination = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        let drop = target(info)
        destination = nil
        guard let type = SidebarDrag.types(pinned: pinned).first(where: { info.hasItemsConforming(to: [$0]) }),
              let provider = info.itemProviders(for: [type]).first else { return false }
        _ = provider.loadDataRepresentation(for: type) { data, _ in
            guard let data, let value = String(data: data, encoding: .utf8) else { return }
            let source: ServerItem = type == SidebarDrag.folder ? .folder(value) : .server(value)
            DispatchQueue.main.async { place(source, drop) }
        }
        return true
    }
}

struct InsertionLine: ViewModifier {
    let item: ServerItem
    let destination: SidebarDrop?

    func body(content: Content) -> some View {
        let before = destination?.edge == .before
        content.overlay(alignment: before ? .top : .bottom) {
            if let destination, destination.item == item, destination.edge != .inside {
                Capsule().fill(Color.accentColor).frame(height: 2)
                    .padding(.horizontal, 4).offset(y: before ? -2 : 2)
                    .allowsHitTesting(false)
            }
        }
    }
}
