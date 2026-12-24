/// A folder of this Mac's user, one click away.
struct QuickLocation: Identifiable, Equatable {
    let name: String
    let symbol: String
    let path: String
    var id: String { path }

    /// Only names them: looking inside could make macOS ask.
    static func all(home: String) -> [QuickLocation] {
        [QuickLocation(name: FilePath.leaf(of: home), symbol: "house", path: home),
         QuickLocation(name: "Downloads", symbol: "arrow.down.circle", path: home + "/Downloads"),
         QuickLocation(name: "Desktop", symbol: "menubar.dock.rectangle", path: home + "/Desktop")]
    }

    func isOpen(at folder: String) -> Bool {
        folder == path || (folder.count > 1 && folder.hasSuffix("/") && String(folder.dropLast()) == path)
    }
}
