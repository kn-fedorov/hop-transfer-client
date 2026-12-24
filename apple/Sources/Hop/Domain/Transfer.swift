import Foundation

extension TransferState {
    var isActive: Bool {
        switch self {
        case .queued, .running, .paused, .waiting: true
        default: false
        }
    }
}

/// The user's transfer settings.
struct TransferPreferences: Equatable {
    static let defaultSkip = [".DS_Store", ".git/", "node_modules/", "*.log", "Thumbs.db"]

    var conflict: ConflictPolicy
    var skip: [String]
    var keepDates: Bool
    /// Bytes per second; 0 for no limit.
    var uploadLimit: UInt64
    var downloadLimit: UInt64
    var fileMode: UInt32?
    var dirMode: UInt32?
    var maxConcurrent: UInt32

    /// What the engine follows for one server (its rules included), or for all servers.
    func options(rules: [Rule], siteID: String? = nil) -> TransferOptions {
        let rules = rules.filter { r in siteID.map { r.applies(to: $0) } ?? (r.siteID == nil) }
        let modeRules = rules.filter { $0.action == .setPermissions }.compactMap { r in
            UInt32(r.mode, radix: 8).map { ModeRule(patterns: r.patterns, mode: $0 & 0o7777) }
        }
        return TransferOptions(conflict: conflict,
                               skip: skip + rules.filter { $0.action == .neverUpload }.flatMap(\.patterns),
                               keepDates: keepDates, uploadLimit: uploadLimit, downloadLimit: downloadLimit,
                               fileMode: fileMode, dirMode: dirMode, modeRules: modeRules)
    }

    /// Patterns a sync leaves out: the general skip list plus "skip during sync" rules.
    func syncSkip(rules: [Rule], siteID: String) -> [String] {
        skip + rules.filter { $0.applies(to: siteID) && $0.action != .setPermissions }.flatMap(\.patterns)
    }
}

/// A transfer rule: files matching the patterns get the action, on all servers or one.
struct Rule: Codable, Identifiable, Hashable {
    enum Action: String, Codable, CaseIterable {
        case neverUpload, setPermissions, skipDuringSync

        var label: String {
            switch self {
            case .neverUpload: "Never upload"
            case .setPermissions: "Set permissions"
            case .skipDuringSync: "Skip during sync"
            }
        }

        /// What the editor offers for a rule that has this action now.
        var choices: [Action] { Self.allCases.filter { $0 != .skipDuringSync || Feature.sync || self == .skipDuringSync } }
    }

    var id = UUID()
    var patterns: [String]
    var action: Action
    /// Permission bits as octal text, for `setPermissions`.
    var mode: String = "755"
    /// A site id, or nil for every server.
    var siteID: String?

    var patternText: String { patterns.joined(separator: ", ") }

    func applies(to siteID: String) -> Bool { self.siteID == nil || self.siteID == siteID }

    var actionText: String { action == .setPermissions ? "Set permissions to \(mode)" : action.label }

    static let starter: [Rule] = [
        Rule(patterns: [".env", "*.pem"], action: .neverUpload),
        Rule(patterns: ["*.sh"], action: .setPermissions, mode: "755"),
    ]
}
