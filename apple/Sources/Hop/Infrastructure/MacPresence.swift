import AppKit
import LocalAuthentication

/// When this Mac was last used, and when it sleeps.
@MainActor
final class MacPresence: Presence {
    private var tokens: [NSObjectProtocol] = []

    func idle() -> TimeInterval {
        // Any kind of input, from any app in this login session.
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    func watch(sleeps: @escaping @MainActor () -> Void, wakes: @escaping @MainActor () -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        for (name, call) in [(NSWorkspace.willSleepNotification, sleeps), (NSWorkspace.didWakeNotification, wakes)] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { call() } })
        }
    }

    deinit { tokens.forEach(NSWorkspace.shared.notificationCenter.removeObserver) }
}

@MainActor
final class TouchID: Fingerprint {
    private var context: LAContext?

    func isAvailable() -> Bool {
        let context = LAContext()
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) && context.biometryType == .touchID
    }

    func ask() async -> Bool {
        let context = LAContext()
        // Hop has its own passcode; the Mac's password doesn't open it.
        context.localizedFallbackTitle = ""
        self.context = context
        defer { if self.context === context { self.context = nil } }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "unlock Hop")) ?? false
    }

    func cancel() {
        context?.invalidate()
        context = nil
    }
}
