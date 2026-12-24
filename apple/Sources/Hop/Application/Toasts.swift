import Foundation
import Observation

/// A toast: stacks at the bottom right and fades after a few seconds.
struct Toast: Identifiable, Equatable {
    enum Tone { case ok, info, danger }
    struct Action {
        let title: String
        let run: () -> Void
    }
    let id = UUID()
    let tone: Tone
    let title: String
    let detail: String
    var action: Action? = nil

    static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
}

@MainActor
@Observable
final class Toasts {
    private(set) var all: [Toast] = []

    func show(_ tone: Toast.Tone, _ title: String, _ detail: String, action: Toast.Action? = nil) {
        let t = Toast(tone: tone, title: title, detail: detail, action: action)
        all.append(t)
        if all.count > 3 { all.removeFirst() }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.dismiss(t)
        }
    }

    func dismissAll() { all = [] }

    func dismiss(_ toast: Toast) {
        all.removeAll { $0.id == toast.id }
    }
}
