import Foundation
@preconcurrency import UserNotifications

/// The app on this Mac, and its places in the Library folder.
struct MacInstallation: Installation {
    var app = Bundle.main.bundleURL
    var id = "app.hop.Hop"
    /// The app's id when it was called Drift. No default, so a test can't reach the real one by accident.
    let driftID: String
    var library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
    /// Set when Hop runs on another folder; then the usual data isn't its to remove.
    var otherHome = ProcessInfo.processInfo.environment["HOP_HOME"] != nil

    var canUninstall: Bool { app.pathExtension == "app" && Bundle.main.bundleIdentifier == id && !otherHome }

    /// Everything Hop has in the Library folder. Named one by one, so nothing else can be taken along.
    private var places: [URL] {
        ["Application Support/Hop", "Caches/Hop", "Application Support/Drift", "Caches/Drift"].map(library.appendingPathComponent)
            + writtenWhileQuitting + systemFiles(of: driftID)
    }

    private var writtenWhileQuitting: [URL] { systemFiles(of: id) }

    private func systemFiles(of id: String) -> [URL] {
        ["Preferences/\(id).plist", "Saved Application State/\(id).savedState", "Caches/\(id)", "HTTPStorages/\(id)",
         "HTTPStorages/\(id).binarycookies", "WebKit/\(id)"].map(library.appendingPathComponent)
    }

    /// Reports macOS wrote about this app. Another app could be called Hop too, so the id decides.
    private var crashReports: [URL] {
        let folder = library.appendingPathComponent("Logs/DiagnosticReports")
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return all.filter { file in
            let name = file.lastPathComponent, its = name.hasPrefix("Hop") ? id : name.hasPrefix("Drift") ? driftID : nil
            guard let its, let text = try? String(contentsOf: file, encoding: .utf8) else { return false }
            return text.prefix { $0 != "\n" }.contains("\"bundleID\":\"\(its)\"")
        }
    }

    func removeData() throws {
        for id in [id, driftID] { UserDefaults.standard.removePersistentDomain(forName: id) }
        for place in places + crashReports {
            // A link is removed, never what it points to.
            do { try FileManager.default.removeItem(at: place) } catch CocoaError.fileNoSuchFile {}
        }
        if canUninstall { UNUserNotificationCenter.current().removeAllDeliveredNotifications() }
    }

    func trashApp() throws {
        try FileManager.default.trashItem(at: app, resultingItemURL: nil)
    }

    func cleanUpAfterQuitting() throws { try cleanUp(after: ProcessInfo.processInfo.processIdentifier) }

    /// Window positions and an empty settings file are written as an app quits, so something
    /// else has to remove them. This waits for the process to end, does that, and ends too.
    @discardableResult
    func cleanUp(after process: Int32) throws -> Process {
        let script = """
            while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
            defaults delete "$2" 2>/dev/null
            sleep 1
            shift 2
            rm -rf -- "$@"
            """
        let cleaner = Process()
        cleaner.executableURL = URL(fileURLWithPath: "/bin/sh")
        cleaner.arguments = ["-c", script, "hop-cleanup", String(process), id] + writtenWhileQuitting.map(\.path)
        cleaner.currentDirectoryURL = URL(fileURLWithPath: "/")
        cleaner.standardInput = FileHandle.nullDevice
        cleaner.standardOutput = FileHandle.nullDevice
        cleaner.standardError = FileHandle.nullDevice
        try cleaner.run()
        return cleaner
    }
}
