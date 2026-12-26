import Foundation

/// Something Hop did to files that it can take back.
struct UndoStep: Identifiable {
    enum Work {
        /// Moves and renames, the latest one first.
        case putBack([PutBack])
        /// A folder or file that was just made.
        case remove(FileEntry)
    }

    let id = UUID()
    /// As the menu says it: "Rename" for "Undo Rename".
    let name: String
    let work: Work
    /// Where it happened, as `Site.address`.
    let address: String
}
