import Foundation

/// Moves what Drift saved, as this app was called before, and only then opens the app.
@main
@MainActor
enum Main {
    /// Why the app can't open yet.
    enum Obstacle: Equatable {
        case driftIsRunning
        case failed(String)

        var title: String {
            switch self {
            case .driftIsRunning: "Quit Drift first"
            case .failed: "Hop couldn’t move your data yet"
            }
        }

        var message: String {
            switch self {
            case .driftIsRunning:
                "Drift is now called Hop. Hop moves your saved servers, passwords and settings over the first time it opens, and Drift has to be closed for that. Nothing has moved yet."
            case .failed(let why):
                "Your saved servers, passwords and settings from Drift are safe, but Hop can’t open without them. If macOS asks whether Hop may use the Keychain, choose Allow.\n\n\(why)"
            }
        }
    }

    static func main() {
        guard settled(move: { try moveFromDrift(settings: OldSettings.ofThisUser()) }, triesAgain: ask) else { return }
        HopApp.main()
    }

    /// Whether the app may open. Never after a move that isn't done: it would look new, and have no passcode.
    static func settled(move: () throws -> MoveOutcome, triesAgain: (Obstacle) -> Bool) -> Bool {
        while true {
            let obstacle: Obstacle
            do {
                if try move() != .driftIsRunning { return true }
                obstacle = .driftIsRunning
            } catch {
                obstacle = .failed(describe(error))
            }
            if !triesAgain(obstacle) { return false }
        }
    }

    /// A dialog macOS shows for us. An `NSAlert` would start the app's own machinery before
    /// SwiftUI does, and then no window ever opens.
    private static func ask(about obstacle: Obstacle) -> Bool {
        var answer: CFOptionFlags = 0
        let icon = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
        let failed = CFUserNotificationDisplayAlert(0, kCFUserNotificationNoteAlertLevel, icon as CFURL?, nil, nil, obstacle.title as CFString,
                                                    obstacle.message as CFString, "Try Again" as CFString, "Quit" as CFString, nil, &answer)
        return failed == 0 && answer & 3 == kCFUserNotificationDefaultResponse
    }
}
