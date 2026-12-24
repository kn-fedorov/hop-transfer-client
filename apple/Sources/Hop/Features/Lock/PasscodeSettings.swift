import SwiftUI

/// The Passcode page in Settings.
struct PasscodeSettings: View {
    @Environment(AppModel.self) private var app
    private enum Sheet: Identifiable { case turnOn, change, turnOff; var id: Self { self } }
    @State private var sheet: Sheet?

    var body: some View {
        let lock = app.lock
        VStack(alignment: .leading, spacing: 0) {
            PageHeading(title: "Passcode", subtitle: "Keep your servers private when you step away from your Mac.")
            SettingsSection("Passcode")
            if lock.isOn {
                SettingRow(title: "Passcode is on", hint: "Hop asks for it when it opens and when it locks") {
                    HStack(spacing: 8) {
                        Button("Change…") { sheet = .change }.buttonStyle(.bordered).controlSize(.small)
                        Button("Turn off…") { sheet = .turnOff }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                SettingsSection("Locking")
                SettingRow(title: "Auto-Lock", hint: "Counts from the last time you used your Mac") {
                    AutoLockMenu(selection: lock.autoLock) { lock.setAutoLock($0) }
                }
                if lock.hasTouchID {
                    SettingRow(title: "Unlock with Touch ID", hint: "Your passcode still works") {
                        DSSwitch("Unlock with Touch ID", isOn: Binding(get: { lock.usesTouchID }, set: { lock.setUsesTouchID($0) }))
                    }
                }
                SettingRow(title: "Lock Hop", hint: "Transfers keep running while Hop is locked") {
                    HStack(spacing: 8) {
                        Text("⌘L").font(.detail).foregroundStyle(DS.muted)
                        Button("Lock now") { lock.lock() }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                Text("If you forget your passcode, you’ll need to reset Hop. That removes your saved servers, passwords and keys.")
                    .font(.detail).foregroundStyle(DS.muted).paragraph()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12)
                    .overlay(alignment: .top) { Divide() }
            } else {
                SettingRow(title: "Passcode is off", hint: "Anyone using this Mac can open Hop") {
                    Button("Turn on…") { sheet = .turnOn }.buttonStyle(.bordered).controlSize(.small)
                }
            }
        }
        .onAppear { lock.refreshTouchID() }
        .sheet(item: $sheet) {
            switch $0 {
            case .turnOn: PasscodeSheet(changing: false)
            case .change: PasscodeSheet(changing: true)
            case .turnOff: TurnOffPasscodeSheet()
            }
        }
    }
}

/// A pop-up that looks like the design's inputs: 144 wide, the chevron on the right.
struct AutoLockMenu: View {
    let selection: AutoLock
    let pick: (AutoLock) -> Void

    var body: some View {
        Menu {
            Picker("Auto-Lock", selection: Binding(get: { selection }, set: pick)) {
                ForEach(AutoLock.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 8) {
                Text(selection.title).font(.plain).foregroundStyle(DS.text)
                Spacer(minLength: 0)
                Icon("chevron.down", size: 12).foregroundStyle(DS.text)
            }
            .modifier(InputFace())
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .frame(width: 144)
        .accessibilityLabel("Auto-Lock").accessibilityValue(selection.title)
    }
}

/// Turn on, or change, the passcode.
struct PasscodeSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let changing: Bool
    @State private var current = ""
    @State private var new = ""
    @State private var confirm = ""
    @State var problem: PasscodeProblem?

    var body: some View {
        FormSheet(title: changing ? "Change passcode" : "Turn on passcode",
                  message: changing ? "Enter the one you use now, then the new one." : "You’ll enter it when Hop opens and when it locks.") {
            VStack(spacing: 12) {
                if changing { row("Current", $current, .current) }
                row("New passcode", $new, .new, hint: app.lock.rules.hint)
                row("Confirm", $confirm, .confirm)
            }
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button(changing ? "Change passcode" : "Turn on", action: submit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .onChange(of: [current, new, confirm]) { problem = nil }
    }

    private func row(_ label: String, _ text: Binding<String>, _ field: PasscodeProblem.Field, hint: String = "") -> some View {
        FormRow(label: label) {
            DSField(placeholder: hint, text: text, secure: true, error: problem?.field == field ? problem?.text : nil,
                    eager: field == (changing ? .current : .new))
                .onSubmit(submit)
                .accessibilityLabel(label)
        }
    }

    private func submit() {
        guard !app.lock.checking else { return }
        Task {
            problem = changing ? await app.lock.change(from: current, to: new, confirm: confirm)
                               : await app.lock.turnOn(new, confirm: confirm)
            if problem == nil { dismiss() }
        }
    }
}

/// Only someone who knows the passcode can turn it off.
struct TurnOffPasscodeSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var problem: PasscodeProblem?

    var body: some View {
        HopAlert(tone: .warning, symbol: "lock.open", title: "Turn off passcode?",
                   message: "Hop will open without asking for it. Enter your passcode to confirm.") {
            DSField(placeholder: "Passcode", text: $code, secure: true, error: problem?.text, eager: true)
                .onSubmit(submit)
        } actions: {
            Button("Cancel") { dismiss() }.buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            Button("Turn off", action: submit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .onChange(of: code) { problem = nil }
    }

    private func submit() {
        guard !app.lock.checking else { return }
        Task {
            problem = await app.lock.turnOff(code)
            if problem == nil { dismiss() }
        }
    }
}
