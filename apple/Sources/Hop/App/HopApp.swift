import AppKit
import SwiftUI

struct HopApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = AppModel.live()
    @AppStorage("appearance") private var appearance = "system"

    static let filesWindow = "files"
    /// The system adds its hidden title bar to a fixed window's height; the views draw under it.
    private static let titleBar: CGFloat = 32

    var body: some Scene {
        WindowGroup("Hop", id: Self.filesWindow) {
            ContentView()
                .environment(app).tint(DS.accent)
                .frame(minWidth: 1180, idealWidth: 1376, minHeight: 620, idealHeight: 836)
                .onAppear { delegate.app = app; applyAppearance(appearance) }
                .onChange(of: appearance) { _, new in applyAppearance(new) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1376, height: 836)
        .commands { HopCommands(app: app) }

        Window("Transfers", id: "transfers") {
            TransfersWindow().modifier(ClosesWhenLocked(id: "transfers")).environment(app).tint(DS.accent)
        }
        .defaultSize(width: 976, height: 556)
        .windowStyle(.hiddenTitleBar)

        Window("Connection Log", id: "log") {
            LogWindow().modifier(ClosesWhenLocked(id: "log")).environment(app).tint(DS.accent)
        }
        .defaultSize(width: 920, height: 520)
        .windowStyle(.hiddenTitleBar)

        Window("About Hop", id: "about") {
            AboutView().modifier(ClosesWhenLocked(id: "about")).environment(app).tint(DS.accent).frame(height: 512 - Self.titleBar)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)

        // A plain window rather than a Settings scene, so it can draw its own header edge to edge.
        Window("Hop Settings", id: "settings") {
            SettingsView().modifier(ClosesWhenLocked(id: "settings")).environment(app).tint(DS.accent).frame(height: SettingsView.height - Self.titleBar)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
    }
}

@MainActor
func applyAppearance(_ value: String) {
    NSApp.appearance = switch value {
    case "light": NSAppearance(named: .aqua)
    case "dark": NSAppearance(named: .darkAqua)
    default: nil
    }
}

/// Asks before quitting while transfers are running, and leaves no unfinished files behind.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var app: AppModel?
    private var iconObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Icon Composer builds handle appearances natively.
        guard Bundle.main.url(forResource: "AppIconDark", withExtension: "icns") != nil else { return }
        iconObservation = NSApp.observe(\.effectiveAppearance, options: [.initial, .new]) { _, _ in
            Task { @MainActor in
                let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                let name = dark ? "AppIconDark" : "AppIcon"
                if let url = Bundle.main.url(forResource: name, withExtension: "icns"),
                   let icon = NSImage(contentsOf: url) {
                    NSApp.applicationIconImage = icon
                }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let app else { return .terminateNow }
        if app.transfers.active.isEmpty {
            Self.quit(app)
        } else {
            app.prompts.confirmQuit = true
        }
        return .terminateLater
    }

    /// The user may be back from System Settings.
    func applicationDidBecomeActive(_ notification: Notification) {
        if let app { Task { await app.folderAccess.check() } }
    }

    static func quit(_ app: AppModel) {
        Task {
            await app.transfers.shutDown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }
}
