import Foundation

/// Every setting's key, in one place. Settings views bind to these.
enum Pref {
    static let conflictPolicy = "conflictPolicy"          // ask, replace, skip, keepBoth
    static let maxConcurrent = "maxConcurrentTransfers"   // 1...16
    static let limitUpload = "limitUpload"
    static let uploadLimitMB = "uploadLimitMB"
    static let limitDownload = "limitDownload"
    static let downloadLimitMB = "downloadLimitMB"
    static let keepDates = "keepDates"
    static let notifyWhenDone = "notifyWhenDone"
    static let uploadEdits = "uploadEdits"
    static let syncCompare = "syncCompare"                // dateAndSize, size
    static let syncDirection = "syncDirection"            // upload, download, mirror
    static let syncDeleteMissing = "syncDeleteMissing"
    static let skipPatterns = "skipPatterns"
    static let fileMode = "defaultFileMode"               // "644"
    static let dirMode = "defaultDirMode"                 // "755"
    static let connectTimeout = "connectTimeout"
    static let keepAlive = "keepAlive"
    static let restoreTabs = "restoreTabs"
    static let showHidden = "showHidden"
    static let askBeforeDelete = "askBeforeDelete"
    static let doubleClick = "doubleClick"                // open, download
    static let settingsTab = "settingsTab"
    static let autoLock = "autoLock"                      // seconds; 0 for off
    static let touchID = "unlockWithTouchID"
    static let askForFolderAccess = "askForFolderAccess"
}

/// Settings in the user defaults: switches and numbers only. Anything that names a server or
/// a file belongs in Hop's container (`Kept`).
struct UserPreferences: Preferences {
    private let store: UserDefaults

    init(store: UserDefaults = .standard) {
        self.store = store
        store.register(defaults: [
            Pref.conflictPolicy: "ask", Pref.maxConcurrent: 4, Pref.limitUpload: false, Pref.uploadLimitMB: 5,
            Pref.limitDownload: false, Pref.downloadLimitMB: 20, Pref.keepDates: true, Pref.notifyWhenDone: true, Pref.uploadEdits: true,
            Pref.syncCompare: "dateAndSize", Pref.syncDirection: "upload", Pref.syncDeleteMissing: false,
            Pref.skipPatterns: TransferPreferences.defaultSkip, Pref.fileMode: "644", Pref.dirMode: "755",
            Pref.connectTimeout: 30, Pref.keepAlive: true, Pref.askBeforeDelete: true, Pref.showHidden: true,
            Pref.autoLock: AutoLock.standard.rawValue, Pref.touchID: false,
            Pref.askForFolderAccess: true,
        ])
    }

    // MARK: Queries

    var transfers: TransferPreferences {
        let policy: ConflictPolicy = switch store.string(forKey: Pref.conflictPolicy) ?? "ask" {
        case "replace": .replace
        case "skip": .skip
        case "keepBoth": .keepBoth
        default: .ask
        }
        let limit = store.integer(forKey: Pref.maxConcurrent)
        return TransferPreferences(
            conflict: policy,
            skip: store.stringArray(forKey: Pref.skipPatterns) ?? TransferPreferences.defaultSkip,
            keepDates: store.bool(forKey: Pref.keepDates),
            uploadLimit: bytes(Pref.limitUpload, Pref.uploadLimitMB),
            downloadLimit: bytes(Pref.limitDownload, Pref.downloadLimitMB),
            fileMode: mode(Pref.fileMode), dirMode: mode(Pref.dirMode),
            maxConcurrent: UInt32(limit > 0 ? limit : 4))
    }

    var connectTimeout: UInt64 { UInt64(max(5, store.integer(forKey: Pref.connectTimeout))) }
    var keepAlive: Bool { store.bool(forKey: Pref.keepAlive) }
    var showHidden: Bool { store.bool(forKey: Pref.showHidden) }
    var askBeforeDelete: Bool { store.bool(forKey: Pref.askBeforeDelete) }
    var downloadsOnDoubleClick: Bool { store.string(forKey: Pref.doubleClick) == "download" }
    var notifyWhenDone: Bool { store.bool(forKey: Pref.notifyWhenDone) }
    var uploadsEdits: Bool { store.bool(forKey: Pref.uploadEdits) }

    var autoLock: AutoLock { AutoLock(rawValue: store.integer(forKey: Pref.autoLock)) ?? .standard }
    var unlocksWithTouchID: Bool { store.bool(forKey: Pref.touchID) }
    var asksForFolderAccess: Bool { store.bool(forKey: Pref.askForFolderAccess) }

    private func mode(_ key: String) -> UInt32? {
        store.string(forKey: key).flatMap { UInt32($0, radix: 8) }.map { $0 & 0o7777 }
    }

    private func bytes(_ on: String, _ megabytes: String) -> UInt64 {
        store.bool(forKey: on) ? UInt64(max(1, store.integer(forKey: megabytes))) * 1_000_000 : 0
    }

    // MARK: Commands

    func setSkipPatterns(_ patterns: [String]) { store.set(patterns, forKey: Pref.skipPatterns) }
    func setAutoLock(_ after: AutoLock) { store.set(after.rawValue, forKey: Pref.autoLock) }
    func setUnlocksWithTouchID(_ on: Bool) { store.set(on, forKey: Pref.touchID) }
    func setAsksForFolderAccess(_ on: Bool) { store.set(on, forKey: Pref.askForFolderAccess) }

    func resetWarnings() {
        store.set("ask", forKey: Pref.conflictPolicy)
        store.set(true, forKey: Pref.askBeforeDelete)
        store.set(true, forKey: Pref.askForFolderAccess)
    }
}
