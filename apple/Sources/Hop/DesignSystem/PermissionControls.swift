import SwiftUI

/// Permissions as a number, like 644. The mode follows as soon as there are three digits.
struct PermissionNumberField: View {
    @Binding var mode: UInt32
    var height = DS.Height.control
    /// Return was pressed, or the field was left.
    var done: () -> Void = {}
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain).font(.plain).monospacedDigit().multilineTextAlignment(.trailing)
            .focused($focused)
            .accessibilityLabel("Permissions number")
            .modifier(InputFace(focused: focused, height: height)).frame(width: 56)
            .onAppear { text = PermissionNumber.text(mode) }
            .onChange(of: text) { old, new in
                let kept = PermissionNumber.typed(new, after: old)
                if kept != new { text = kept }
                if let typed = PermissionNumber.mode(kept, keeping: mode), typed != mode { mode = typed }
            }
            .onChange(of: mode) { text = PermissionNumber.text(mode) }
            .onSubmit(finish)
            .onChange(of: focused) { _, now in if !now { finish() } }
    }

    private func finish() {
        text = PermissionNumber.text(mode) // the last whole number, after fewer than three digits
        done()
    }
}

/// Read, Write and Run for Owner, Group and Everyone.
struct PermissionTable: View {
    @Binding var mode: UInt32
    var rowHeight = DS.Height.control
    /// Nil shares the width evenly.
    var columnWidth: CGFloat?
    /// A checkbox was clicked.
    var clicked: () -> Void = {}
    /// For files that keep some of these as they are: a dash in the box.
    var files: Binding<FilePermissions>?

    private static let who = [("Owner", UInt32(6)), ("Group", UInt32(3)), ("Everyone", UInt32(0))]
    private static let what = [("Read", UInt32(4)), ("Write", UInt32(2)), ("Run", UInt32(1))]

    var body: some View {
        VStack(spacing: 0) {
            row("") { Text($0.0) }
                .font(.system(size: 11)).foregroundStyle(DS.muted).frame(height: 28)
            ForEach(Self.who, id: \.0) { who, shift in
                Divide()
                row(who) { what, value in
                    let bit = value << shift
                    Group {
                        if let files, PermissionNumber.run & bit != 0 { KeptToggle(title: "\(who): \(what)", bit: bit, files: files) } else {
                            Toggle("\(who): \(what)", isOn: Binding(get: { mode & bit != 0 }, set: {
                                mode = $0 ? mode | bit : mode & ~bit
                                clicked()
                            }))
                        }
                    }
                    .toggleStyle(.checkbox).labelsHidden()
                }
                .frame(height: rowHeight)
            }
        }
        .box()
    }

    private func row(_ label: String, @ViewBuilder cell: @escaping ((String, UInt32)) -> some View) -> some View {
        HStack(spacing: 0) {
            Text(label).frame(minWidth: 72, maxWidth: columnWidth == nil ? 72 : .infinity, alignment: .leading)
            ForEach(Self.what, id: \.0) { what in
                cell(what).frame(width: columnWidth).frame(maxWidth: columnWidth == nil ? .infinity : nil)
            }
        }
        .padding(.leading, 12).padding(.trailing, columnWidth == nil ? 12 : 4)
    }
}

/// A checkbox with a third state: a dash, for "as each file has it".
private struct KeptToggle: View {
    let title: String
    let bit: UInt32
    @Binding var files: FilePermissions

    var body: some View {
        let now = files, kept = now.kept & bit != 0, on = now.mode & bit != 0
        // Two sources that differ are what makes the dash. A click may set both, and is still one step.
        let set = { (_: Bool) in
            var next = now
            next.cycle(bit)
            files = next
        }
        Toggle(title, sources: [Binding(get: { kept || on }, set: set), Binding(get: { !kept && on }, set: set)], isOn: \.self)
            .accessibilityHint(kept ? "Stays as each file has it" : "")
    }
}
