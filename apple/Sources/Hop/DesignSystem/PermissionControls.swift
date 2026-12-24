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
                    Toggle("\(who): \(what)", isOn: Binding(get: { mode & bit != 0 }, set: {
                        mode = $0 ? mode | bit : mode & ~bit
                        clicked()
                    }))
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
