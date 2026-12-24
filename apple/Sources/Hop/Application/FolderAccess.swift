import Foundation
import Observation

/// Full Disk Access: whether Hop has it, and asking for it, at most once each time Hop opens.
@MainActor
@Observable
final class FolderAccess {
    /// Nil until it is known, and when macOS doesn't tell.
    private(set) var isOn: Bool?
    /// The question is waiting for an answer.
    private(set) var asks = false

    @ObservationIgnored private let workspace: Workspace
    @ObservationIgnored private let preferences: Preferences
    /// Only the first look after opening can raise the question.
    @ObservationIgnored private var looked = false
    @ObservationIgnored private var shown = false
    @ObservationIgnored private var latest = 0

    init(workspace: Workspace, preferences: Preferences) {
        self.workspace = workspace
        self.preferences = preferences
    }

    /// Looks when Hop opens, and again each time it comes to the front.
    func check() async {
        latest += 1
        let mine = latest
        let now = await workspace.hasFolderAccess()
        guard mine == latest else { return }
        isOn = now
        if !looked {
            looked = true
            asks = now == false && preferences.asksForFolderAccess
        } else if now == true {
            asks = false
        }
    }

    func wasShown() { shown = true }

    func answer(openSettings: Bool, neverAgain: Bool) {
        guard asks else { return }
        asks = false
        if neverAgain { preferences.setAsksForFolderAccess(false) }
        if openSettings { workspace.openFolderAccess() }
    }

    /// Hop starts over, but someone who has seen the question isn't asked twice.
    func hopWasReset() { if shown { asks = false } }
}
