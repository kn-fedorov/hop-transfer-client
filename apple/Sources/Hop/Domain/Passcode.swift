import Foundation

/// How long the Mac may go unused before Hop locks itself. The raw value is in seconds.
enum AutoLock: Int, CaseIterable, Identifiable {
    case off = 0, oneMinute = 60, fiveMinutes = 300, oneHour = 3600, fiveHours = 18000

    static let standard = AutoLock.fiveMinutes
    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .oneMinute: "After 1 minute"
        case .fiveMinutes: "After 5 minutes"
        case .oneHour: "After 1 hour"
        case .fiveHours: "After 5 hours"
        }
    }
}

/// What is wrong with a passcode form, and with which of its fields.
struct PasscodeProblem: Equatable {
    enum Field { case current, new, confirm }
    let field: Field
    let text: String
}

/// What the app says about passcodes. The numbers come from the engine's rules.
extension PasscodeRules {
    var hint: String { "At least \(minLength) characters" }
    var tooShort: String { "Use at least \(minLength) characters." }
    var tooMany: String {
        let minutes = max(1, Int(waitSecs + 59) / 60)
        return "Too many tries. Try again in \(minutes) minute\(minutes == 1 ? "" : "s")."
    }
}
