import Foundation
import Observation

/// The permissions of one file in the Info panel. It belongs to that file, whatever is selected later.
@MainActor
@Observable
final class PermissionEditor {
    /// What the number, letters and checkboxes show.
    var mode: UInt32

    @ObservationIgnored private let item: FileEntry
    @ObservationIgnored private let pane: PaneModel
    /// What the file has, as far as Hop knows.
    @ObservationIgnored private var real: UInt32
    /// What the file has once everything asked for is done.
    @ObservationIgnored private var asked: UInt32
    /// Changes asked for here that are not done yet.
    @ObservationIgnored private(set) var waiting = 0

    init(_ item: FileEntry, in pane: PaneModel) {
        self.item = item
        self.pane = pane
        let now = item.permissions ?? 0
        (mode, real, asked) = (now, now, now)
    }

    /// Saves the shown mode, if it is a new one.
    func save() {
        guard mode != asked else { return }
        let wanted = mode
        asked = wanted
        waiting += 1
        let change = pane.changePermissions([item], mode: wanted)
        Task {
            let done = await change.value
            waiting -= 1
            if done { real = wanted }
            guard waiting == 0, real != asked else { return }
            if mode == asked { mode = real } // not over something typed since
            asked = real
        }
    }

    /// The folder was listed again. An answer from before a change that is still under way doesn't count.
    func listed(_ now: UInt32) {
        guard waiting == 0 else { return }
        if mode == asked { mode = now }
        (real, asked) = (now, now)
    }
}
