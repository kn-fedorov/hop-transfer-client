import AppKit

/// The settings of Drift, as this app was called before, and Hop's: the part of moving to the
/// new name that needs macOS. The rest is in the engine (`application/move_from_drift.rs`).
final class OldSettings: DriftSettings, Sendable {
    static let driftID = "app.drift.Drift"

    let drift: String
    let hop: String
    private let library: URL?

    /// `library` is where macOS keeps the settings files; nil when `drift` and `hop` are paths.
    init(drift: String, hop: String, library: URL?) {
        self.drift = drift
        self.hop = hop
        self.library = library
    }

    static func ofThisUser() -> OldSettings {
        OldSettings(drift: driftID, hop: "app.hop.Hop", library: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0])
    }

    private func all(_ id: String) -> [String: Any] {
        CFPreferencesAppSynchronize(id as CFString)
        return UserDefaults.standard.persistentDomain(forName: id) ?? [:]
    }

    // MARK: Queries

    func driftIsRunning() -> Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: drift).isEmpty }
    func driftHasAny() -> Bool { !all(drift).isEmpty }

    /// AppKit writes window positions and the like by itself; those are no one's settings.
    func hopHasAny() -> Bool { all(hop).keys.contains { !$0.hasPrefix("NS") && !$0.hasPrefix("Apple") && !$0.hasPrefix("com.apple.") } }

    // MARK: Commands

    func copy() -> Bool {
        let old = all(drift)
        guard !old.isEmpty else { return true }
        UserDefaults.standard.setPersistentDomain(all(hop).merging(old) { $1 }, forName: hop)
        guard CFPreferencesAppSynchronize(hop as CFString) else { return false }
        let kept = all(hop)
        return old.allSatisfy { key, value in (value as? NSObject)?.isEqual(kept[key]) ?? false }
    }

    func removeDrifts() -> Bool {
        UserDefaults.standard.removePersistentDomain(forName: drift)
        guard all(drift).isEmpty else { return false }
        // macOS leaves an empty file.
        if let library { try? FileManager.default.removeItem(at: library.appendingPathComponent("Preferences/\(drift).plist")) }
        return true
    }
}
