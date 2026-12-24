import AppKit
import SwiftUI

/// What every window shows while Hop is locked: no sidebar, no server or file names.
struct LockedView: View {
    @Environment(AppModel.self) private var app
    /// This window asks before quitting while transfers run.
    var asksToQuit = false
    @State private var code = ""
    @State private var resetting = false

    var body: some View {
        let lock = app.lock
        VStack(spacing: 0) {
            Color.clear.frame(height: DS.Height.bar).background(WindowDragArea())
            VStack(spacing: 0) {
                // Mac icons keep a margin inside their square; this shows the tile itself at 72.
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 88, height: 88).padding(-8)
                    .accessibilityHidden(true)
                Text("Hop is locked").font(.dialogTitle).foregroundStyle(DS.text).padding(.top, 20)
                    .accessibilityAddTraits(.isHeader)
                Text("Enter your passcode to unlock it.").font(.plain).foregroundStyle(DS.muted).padding(.top, 4)
                HStack(spacing: 8) {
                    DSField(placeholder: "Passcode", text: $code, secure: true, wrong: lock.message != nil && !lock.isStopped, eager: true)
                        .onSubmit(unlock)
                    Button("Unlock", action: unlock).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
                .disabled(lock.isStopped)
                .frame(width: 280).padding(.top, 20)
                Group {
                    if lock.asking && !lock.isStopped {
                        StatusMessage(state: .working, text: "Touch the sensor…")
                    } else if let message = lock.message {
                        StatusMessage(state: .bad, text: message)
                    } else {
                        Color.clear
                    }
                }
                .frame(height: 16).padding(.vertical, 8)
                if lock.offersTouchID {
                    Button { Task { await lock.unlockWithTouchID() } } label: { Label("Use Touch ID", systemImage: "touchid") }
                        .buttonStyle(.bordered).disabled(lock.asking)
                        .padding(.bottom, 16)
                }
                Button { resetting = true } label: {
                    Text("Forgot passcode?").font(.detail).foregroundStyle(DS.accentText)
                        .padding(.horizontal, 8).padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, DS.Height.bar)
        }
        .overlay(alignment: .bottom) {
            let running = app.transfers.active.count
            if running > 0 {
                Text("\(running) transfer\(running == 1 ? "" : "s") running")
                    .font(.detail).foregroundStyle(DS.muted).monospacedDigit().padding(.bottom, 24)
            }
        }
        .background(DS.surface)
        .ignoresSafeArea(.container, edges: .top)
        .background(TrafficLights(fillsScreen: true))
        .navigationTitle("Hop")
        .onChange(of: code) { if !code.isEmpty { lock.typed() } }
        .onAppear { if NSApp.isActive { Task { await lock.cameToFront() } } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await lock.cameToFront() }
        }
        .sheet(isPresented: $resetting) { ResetSheet() }
        .modifier(AsksToQuit(here: asksToQuit))
    }

    private func unlock() {
        guard !app.lock.checking else { return }
        let typed = code
        Task {
            await app.lock.unlock(with: typed)
            code = ""
        }
    }
}

/// "Reset Hop?": the only way in without the passcode.
struct ResetSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        HopAlert(tone: .danger, symbol: "exclamationmark.triangle", title: "Reset Hop?",
                   message: "Without the passcode, this is the only way back in. It stops transfers and removes your saved servers, passwords and keys from Hop. Files on this Mac and your servers stay as they are.") {
            if let problem { Problem(problem) }
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            // Return doesn't press it: this can't be undone.
            Button("Reset Hop", action: reset).buttonStyle(.borderedProminent).tint(.red)
        }
        .disabled(working)
        .interactiveDismissDisabled(working)
    }

    private func reset() {
        working = true
        Task {
            do {
                try await app.reset()
                dismiss()
            } catch {
                problem = "Couldn’t reset Hop, so it stays locked. \(describe(error))"
            }
            working = false
        }
    }
}

/// Settings, Transfers and the other extra windows go away when Hop locks.
struct ClosesWhenLocked: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.dismissWindow) private var dismissWindow
    let id: String

    func body(content: Content) -> some View {
        Group {
            if app.lock.isLocked { DS.surface } else { content }
        }
        .onChange(of: app.lock.isLocked, initial: true) { _, locked in
            if locked { dismissWindow(id: id) }
        }
    }
}
