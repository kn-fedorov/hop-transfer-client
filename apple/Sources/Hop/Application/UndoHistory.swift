import Foundation
import Observation

/// What ⌘Z takes back in a tab, the latest last. Kept in memory only.
@MainActor
@Observable
final class UndoHistory {
    private static let most = 50
    private(set) var steps: [UndoStep] = []
    /// Set while a step is being taken back, so a second ⌘Z waits for the first.
    var busy = false

    var next: UndoStep? { busy ? nil : steps.last }

    func add(_ step: UndoStep) { steps = (steps + [step]).suffix(Self.most) }
    func remove(_ step: UndoStep) { steps.removeAll { $0.id == step.id } }
    /// After something that can't be taken back, ⌘Z must not reach past it to something older.
    func clear() { steps = [] }
    func forget(_ address: String) { steps.removeAll { $0.address == address } }
}

extension BrowserModel {
    /// Takes back the last step if nothing has changed since; otherwise says why not.
    func undoLast() async {
        guard !app.lock.isLocked, let step = undo.next else { return }
        let failed = "Couldn’t undo \(step.name)"
        let place = panes.filter { $0.site.address == step.address }
        guard let pane = place.first(where: { !isLost($0) }) else {
            app.toasts.show(.danger, failed, "The server isn’t connected right now.")
            return
        }
        undo.busy = true
        defer { undo.busy = false }
        do {
            switch step.work {
            case .putBack(let items):
                try await pane.connection.putBack(items: items)
                for item in items { app.opened.moved(item.left.path, to: item.to, on: pane.site) }
            case .remove(let made):
                try await pane.connection.removeUntouched(made: made)
            }
            undo.remove(step)
            app.toasts.show(.ok, "\(step.name) undone", detail(step.work))
        } catch {
            // Only a lost connection is worth another try.
            if error.isConnectionLost { pane.onConnectionLost?() } else { undo.remove(step) }
            app.toasts.show(.danger, failed, describe(error))
        }
        place.forEach { $0.refresh() }
    }

    private func detail(_ work: UndoStep.Work) -> String {
        switch work {
        case .putBack(let items) where items.count == 1:
            "“\(FilePath.leaf(of: items[0].to))” is back in “\(FilePath.leaf(of: FilePath.parent(of: items[0].to)))”"
        case .putBack(let items): "\(items.count) items are back where they were"
        case .remove(let made): "“\(made.name)” was removed"
        }
    }
}
