import Foundation

/// Files copied with ⌘C. Those on this Mac are on the clipboard itself, for Finder too. Of server
/// files the clipboard gets only a mark that means nothing elsewhere; what it stands for stays here.
@MainActor
final class CopiedFiles {
    struct OnServer {
        let mark: String
        let items: [FileEntry]
        /// As `Site.address`, to tell whether it is still the same server.
        let address: String
        let server: String
        /// The tab, or half of one, that is connected to it.
        weak var source: BrowserModel?
    }

    enum Content {
        case here([String])
        case onServer(OnServer)
        /// Copied by a Hop that has quit since, or before a reset.
        case forgotten
    }

    private let clipboard: FileClipboard
    private var onServer: OnServer?

    init(clipboard: FileClipboard) { self.clipboard = clipboard }

    var isEmpty: Bool { !clipboard.hasFiles() }

    func content() -> Content? {
        if let mark = clipboard.mark() {
            guard let onServer, onServer.mark == mark else { return .forgotten }
            return .onServer(onServer)
        }
        let paths = clipboard.paths()
        return paths.isEmpty ? nil : .here(paths)
    }

    func copy(_ paths: [String]) {
        onServer = nil
        clipboard.copy(paths)
    }

    func copy(_ items: [FileEntry], on site: Site, from source: BrowserModel) {
        let mark = UUID().uuidString
        onServer = OnServer(mark: mark, items: items, address: site.address, server: site.displayName, source: source)
        clipboard.copy(mark: mark)
    }

    func forget() { onServer = nil }
}
