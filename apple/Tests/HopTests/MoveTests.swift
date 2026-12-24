import Foundation
import Testing
@testable import Hop

/// The app's own part of moving from Drift. The engine's is in `crates/hop-core/tests/move_from_drift.rs`.
@MainActor
@Suite("Moving from Drift")
struct MoveTests {
    /// Settings at paths of their own, so nothing gets near ~/Library/Preferences.
    @Test func settingsAreCopiedCheckedAndRemoved() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = OldSettings(drift: folder.appendingPathComponent("old").path, hop: folder.appendingPathComponent("new").path, library: nil)
        #expect(!settings.driftHasAny() && !settings.hopHasAny() && !settings.driftIsRunning())
        #expect(settings.copy() && settings.removeDrifts(), "nothing there is fine")

        let frame = "NSWindow Frame files-AppWindow-1"
        let old: [String: Any] = ["appearance": "dark", Pref.autoLock: 60, Pref.touchID: true, Pref.skipPatterns: ["*.tmp", "a b"], frame: "1 2 3 4"]
        UserDefaults.standard.setPersistentDomain(old, forName: settings.drift)
        UserDefaults.standard.setPersistentDomain([frame: "0 0 0 0", "NSOther": 1], forName: settings.hop)
        #expect(settings.driftHasAny() && !settings.hopHasAny(), "what AppKit writes doesn't count")
        #expect(settings.copy() && settings.copy())
        #expect(settings.driftHasAny() && settings.hopHasAny())
        let new = try #require(UserDefaults.standard.persistentDomain(forName: settings.hop))
        #expect(new["appearance"] as? String == "dark" && new[Pref.autoLock] as? Int == 60 && new[Pref.touchID] as? Bool == true)
        #expect(new[Pref.skipPatterns] as? [String] == ["*.tmp", "a b"] && new[frame] as? String == "1 2 3 4" && new["NSOther"] as? Int == 1)
        #expect(settings.removeDrifts() && !settings.driftHasAny() && settings.hopHasAny())
        #expect(settings.removeDrifts())
    }

    @Test func hopOnlyOpensOnceTheMoveIsSettled() {
        for fine in [MoveOutcome.moved, .nothing] {
            #expect(Main.settled(move: { fine }, triesAgain: { _ in Issue.record("no question"); return false }))
        }
        var asked: [Main.Obstacle] = []
        #expect(!Main.settled(move: { throw HopError.Local(message: "The settings couldn't be copied.") }, triesAgain: { asked.append($0); return false }))
        #expect(asked == [.failed("The settings couldn't be copied.")])
        // Drift was open, then the Keychain said no, then it worked.
        asked = []
        var tries = 0
        #expect(Main.settled(move: {
            tries += 1
            if tries == 1 { return .driftIsRunning }
            if tries == 2 { throw HopError.Local(message: "no") }
            return .moved
        }, triesAgain: { asked.append($0); return true }))
        #expect(asked == [.driftIsRunning, .failed("no")])
        #expect(Main.Obstacle.failed("why").message.hasSuffix("why"))
    }

    /// With HOP_HOME set, as here, the real Drift data is never looked at.
    @Test func anotherHomeMovesNothing() throws {
        final class Untouched: DriftSettings {
            func driftIsRunning() -> Bool { Issue.record("asked"); return false }
            func driftHasAny() -> Bool { Issue.record("asked"); return false }
            func hopHasAny() -> Bool { Issue.record("asked"); return false }
            func copy() -> Bool { Issue.record("asked"); return false }
            func removeDrifts() -> Bool { Issue.record("asked"); return false }
        }
        try #require(SupportFolder.isElsewhere, "run with scripts/test-app.sh")
        #expect(try moveFromDrift(settings: Untouched()) == .nothing)
    }
}
