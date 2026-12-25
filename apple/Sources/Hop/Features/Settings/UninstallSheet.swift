import AppKit
import SwiftUI

/// "Uninstall Hop?": takes everything Hop saved along with the app.
struct UninstallSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var problem: String?
    /// The data is gone, but macOS wouldn't move the app.
    @State var onlyAppLeft = false

    var body: some View {
        if onlyAppLeft {
            HopAlert(tone: .neutral, symbol: "trash", title: "Hop’s data is removed",
                       message: "macOS didn’t let Hop move itself to the Trash. Quit, then drag Hop there from the Applications folder.") {
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .interactiveDismissDisabled()
        } else {
            HopAlert(tone: .danger, symbol: "trash", title: "Uninstall Hop?",
                       message: "This stops transfers, removes your saved servers, passwords, Hop’s keys, settings and copies of server files you opened, and moves Hop to the Trash. Your other files, keys in ~/.ssh and your servers stay as they are.\(edits)") {
                if let problem { Problem(problem) }
            } actions: {
                Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
                // Return doesn't press it: this can't be undone.
                Button("Uninstall Hop", action: uninstall).buttonStyle(.borderedProminent).tint(.red)
            }
            .disabled(working)
            .interactiveDismissDisabled(working)
        }
    }

    private var edits: String {
        switch app.opened.edited {
        case 0: ""
        case 1: " One file you edited hasn’t been uploaded, and its changes would be lost."
        case let n: " \(n) files you edited haven’t been uploaded, and their changes would be lost."
        }
    }

    private func uninstall() {
        working = true
        Task {
            do {
                if try await app.uninstall() { NSApp.terminate(nil) } else { onlyAppLeft = true }
            } catch {
                problem = "Couldn’t remove everything, so Hop is still here. \(describe(error))"
            }
            working = false
        }
    }
}
