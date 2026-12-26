import Foundation
import Observation

/// Permissions on their way to everything inside a folder: how far it is, and the way to stop it.
@MainActor
@Observable
final class PermissionRun {
    /// The folder it is in now.
    fileprivate(set) var folder = ""
    private(set) var progress: PermissionProgress?
    private(set) var stopping = false
    /// What was changed and failed in folders before this one.
    @ObservationIgnored var before: (done: UInt64, failed: UInt64) = (0, 0)
    @ObservationIgnored let watcher = Watcher()

    init() { watcher.told = { [weak self] in self?.progress = $0 } }

    func stop() {
        stopping = true
        watcher.stop()
    }

    func enter(_ name: String, before: (done: UInt64, failed: UInt64)) {
        (folder, self.before, progress) = (name, before, nil)
    }

    var text: String {
        if stopping { return "Stopping…" }
        guard let progress, progress.foundAll else { return "Looking through “\(folder)”…" }
        let failed = before.failed + progress.failed
        return "Changing permissions in “\(folder)”: \(progress.done + progress.failed) of \(progress.found)\(failed == 0 ? "" : ", \(failed) failed")"
    }

    /// From 0 to 1, or nil while it is still looking.
    var fraction: Double? {
        guard let progress, progress.foundAll, progress.found > 0 else { return nil }
        return Double(progress.done + progress.failed) / Double(progress.found)
    }

    /// The engine calls this from its own threads, before every item.
    final class Watcher: PermissionWatcher, @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var last: ContinuousClock.Instant?
        @MainActor var told: (PermissionProgress) -> Void = { _ in }

        var isStopped: Bool { lock.withLock { stopped } }
        func stop() { lock.withLock { stopped = true } }

        func goesOn(progress: PermissionProgress) -> Bool {
            let (on, tell) = lock.withLock {
                // Ten times a second is enough to look at.
                let now = ContinuousClock.now, tell = last.map { now - $0 > .milliseconds(100) } ?? true
                if tell { last = now }
                return (!stopped, tell)
            }
            if tell { Task { @MainActor in told(progress) } }
            return on
        }
    }
}
