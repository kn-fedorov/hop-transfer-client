import AppKit
import SwiftUI

// Colours and building blocks from the Hop design canvas. Every colour has a light and a dark value.

extension Color {
    init(light: NSColor, dark: NSColor) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
}

private func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

private func white(_ a: CGFloat) -> NSColor { NSColor(white: 1, alpha: a) }
private func black(_ a: CGFloat) -> NSColor { NSColor(white: 0, alpha: a) }

enum InterfaceColor: String, CaseIterable {
    case standard = "Default", teal = "Teal", violet = "Violet", rose = "Rose", amber = "Amber"

    var ink: Color {
        switch self {
        case .standard: Color(light: rgb(0x096BAA), dark: rgb(0x147DC1))
        case .teal: Color(light: rgb(0x05776D), dark: rgb(0x127C73))
        case .violet: Color(light: rgb(0x7854BD), dark: rgb(0x8058B8))
        case .rose: Color(light: rgb(0xAD426C), dark: rgb(0xAC456F))
        case .amber: Color(light: rgb(0x94600B), dark: rgb(0x95600C))
        }
    }

    var text: Color {
        switch self {
        case .standard: Color(light: rgb(0x076495), dark: rgb(0x69C4F4))
        case .teal: Color(light: rgb(0x05665D), dark: rgb(0x7AD7C9))
        case .violet: Color(light: rgb(0x6945A3), dark: rgb(0xC3A2F2))
        case .rose: Color(light: rgb(0x9F355D), dark: rgb(0xF4A2BE))
        case .amber: Color(light: rgb(0x805209), dark: rgb(0xEAC077))
        }
    }
}

@Observable final class InterfaceTheme: @unchecked Sendable {
    static let shared = InterfaceTheme()
    var accent = InterfaceColor(rawValue: UserDefaults.standard.string(forKey: "theme.accent") ?? "") ?? .standard {
        didSet { UserDefaults.standard.set(accent.rawValue, forKey: "theme.accent") }
    }
    var folders = InterfaceColor(rawValue: UserDefaults.standard.string(forKey: "theme.folders") ?? "") ?? .standard {
        didSet { UserDefaults.standard.set(folders.rawValue, forKey: "theme.folders") }
    }
}

enum DS {
    // Colours from the design code (light / dark), under its names where Swift allows.
    static let surface = Color(light: rgb(0xFFFFFF), dark: rgb(0x1F1F23))
    static let workspace = Color(light: rgb(0xFFFFFF), dark: rgb(0x181818))
    /// The sidebar material as a plain colour. Sidebars themselves use `sidebarBackground()`.
    static let side = Color(light: rgb(0xF1F1F1), dark: rgb(0x242426))
    static let serverSidebarWidth: CGFloat = 264
    static let sidebarInsets = EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 23)
    static let sidebarMuted = muted
    static let serverFolder = Color(light: rgb(0x47484B), dark: rgb(0xD0D0D0))
    static let serverName = text
    static let sidebarSelection = Color(light: rgb(0xE3E3E4), dark: rgb(0x363638))
    static let glass = Color(light: white(0.72), dark: rgb(0x34343A, 0.8))
    static let field = Color(light: black(0.05), dark: white(0.07))
    static let hover = Color(light: black(0.05), dark: white(0.06))
    static let text = Color(light: rgb(0x1C1C22), dark: rgb(0xEDEDF0))
    static let muted = Color(light: rgb(0x5E5E68), dark: rgb(0x9C9CA6))
    static let line = Color(light: black(0.08), dark: white(0.08))
    static let control = Color(light: black(0.14), dark: white(0.16))
    static let edge = Color(light: black(0.45), dark: white(0.4))
    static let off = Color(nsColor: rgb(0x787880, 0.32))
    static let track = Color(light: black(0.08), dark: white(0.14))
    static var accent: Color { InterfaceTheme.shared.accent.ink }
    static var accentText: Color { InterfaceTheme.shared.accent.text }
    static var accentSoft: Color { accentText.opacity(0.16) }
    static let slate = Color(nsColor: rgb(0x6B6B76))
    static let green = Color(nsColor: rgb(0x22A04B))
    static let ok = Color(light: rgb(0x15803D), dark: rgb(0x4ADE80))
    static let amber = Color(nsColor: rgb(0xD08008))
    static let amberSoft = Color(light: rgb(0xD08008, 0.12), dark: rgb(0xD08008, 0.2))
    static let red = Color(nsColor: rgb(0xD93036))
    static let bad = Color(light: rgb(0xB42318), dark: rgb(0xF87171))
    static let redSoft = Color(light: rgb(0xD93036, 0.10), dark: rgb(0xD93036, 0.2))

    static let floating = Color(light: black(0.18), dark: black(0.45))

    /// Heights every control and bar is one of.
    enum Height {
        static let small: CGFloat = 24
        static let control: CGFloat = 28
        static let side: CGFloat = 32
        static let bar: CGFloat = 44
    }

    enum Corner {
        static let check: CGFloat = 4
        static let control: CGFloat = 6
        static let box: CGFloat = 8
        static let menu: CGFloat = 12
        static let sheet: CGFloat = 16
        static let window: CGFloat = 24
    }
}

func corner(_ radius: CGFloat) -> RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }

extension Font {
    static let appName = Font.system(size: 26, weight: .semibold)
    /// Sheets, alerts, Settings pages.
    static let dialogTitle = Font.system(size: 17, weight: .semibold)
    static let sheetTitle = Font.system(size: 15, weight: .semibold)
    static let windowTitle = Font.system(size: 13, weight: .semibold)
    /// The name in a two-line row, and buttons.
    static let name = Font.system(size: 13, weight: .medium)
    static let sidebarLabel = Font.system(size: 14)
    static let sidebarHeading = Font.system(size: 14, weight: .regular)
    static let plain = Font.system(size: 13)
    static let detail = Font.system(size: 12)
    static let section = Font.system(size: 11, weight: .semibold)
    static let status = Font.system(size: 11)
    static let code = Font.system(size: 12, design: .monospaced)
}

/// Runs a change with motion, or at once when the Mac asks for less of it.
@MainActor
func animated(_ change: () -> Void) {
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { change() } else { withAnimation(.snappy, change) }
}

/// A line icon in the design's box: 16 in toolbars, buttons and rows, 12 for chevrons and dismiss.
struct Icon: View {
    let name: String
    var size: CGFloat = 16
    init(_ name: String, size: CGFloat = 16) { self.name = name; self.size = size }
    var body: some View {
        Image(systemName: name)
            .font(.system(size: size <= 12 ? 9 : size * 0.82, weight: size <= 12 ? .semibold : .regular))
            .frame(width: size, height: size)
    }
}

/// White on a solid circle for toasts and banners.
struct Symbol: View {
    let name: String
    let color: Color
    var size: CGFloat = 40
    var body: some View {
        Image(systemName: name)
            .font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(color))
            .accessibilityHidden(true)
    }
}

/// A one-point rule.
struct Divide: View {
    var vertical = false
    var body: some View {
        Rectangle().fill(DS.line).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

extension View {
    /// What to type, in grey, while a field is empty. The system draws its own hints nearly as dark as text.
    func hint(_ text: String, shown: Bool) -> some View {
        overlay(alignment: .leading) {
            if shown { Text(text).foregroundStyle(DS.muted).lineLimit(1).allowsHitTesting(false).accessibilityHidden(true) }
        }
    }

    /// A box inside a window: a hairline border and corner 8.
    func box() -> some View {
        clipShape(corner(DS.Corner.box)).overlay(corner(DS.Corner.box).strokeBorder(DS.line))
    }

    /// The 1.5 line height of paragraphs.
    func paragraph() -> some View {
        lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    }
}

/// The leading column holds either a folder or a pin. Protocols stay at the far edge.
enum SidebarLayout {
    static let rowHeight: CGFloat = 30
    static let inset: CGFloat = 8
    static let icon: CGFloat = 16
    static let gap: CGFloat = 8
    static let nameInset = inset + icon + gap
    static let pinInset = (nameInset - DS.Height.small) / 2
}

extension View {
    /// The one background of every sidebar: the browser, Connect and Settings.
    func sidebarBackground() -> some View {
        background(.regularMaterial).background(DS.surface)
    }
}

struct SidebarRowStyle: ButtonStyle {
    var selected = false
    var indented = false
    var trailing: CGFloat = SidebarLayout.inset
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sidebarLabel).fontWeight(.regular)
            .padding(.leading, indented ? SidebarLayout.nameInset : SidebarLayout.inset)
            .padding(.trailing, trailing)
            .frame(maxWidth: .infinity, minHeight: SidebarLayout.rowHeight, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10)
                .fill(selected || configuration.isPressed ? DS.sidebarSelection : hovered ? DS.hover.opacity(0.6) : .clear))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

// MARK: Buttons

/// A square icon button that fills softly on hover: 28, or 24 inside rows.
struct IconButtonStyle: ButtonStyle {
    var small = false
    var quiet = false
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let side = small ? DS.Height.small : DS.Height.control
        configuration.label
            .frame(width: side, height: side)
            .foregroundStyle((small || quiet) && !(small && hover) ? DS.muted : DS.text)
            .opacity(enabled ? 1 : 0.5)
            .background(corner(DS.Corner.control).fill(configuration.isPressed ? DS.hover.opacity(2) : hover && enabled ? DS.hover : .clear))
            .contentShape(corner(DS.Corner.control))
            .onHover { hover = $0 }
    }
}

// MARK: Switches and ticks

struct DSSwitch: View {
    let label: String
    @Binding var isOn: Bool
    init(_ label: String, isOn: Binding<Bool>) { self.label = label; _isOn = isOn }

    var body: some View {
        Toggle(label, isOn: $isOn)
            .toggleStyle(.switch).labelsHidden()
    }
}

struct Seg<Value: Hashable>: View {
    struct Option {
        let value: Value
        let title: String
    }

    @Binding var selection: Value
    let options: [Option]

    var body: some View {
        Picker("", selection: $selection) {
            ForEach(options, id: \.value) { option in
                Text(option.title).tag(option.value)
            }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }
}

struct SegmentTrack: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(2).background(corner(DS.Corner.box).fill(DS.field))
    }
}

/// − 4 + in a grey track.
struct NumberStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1

    var body: some View {
        HStack(spacing: 2) {
            Button { value = max(range.lowerBound, value - step) } label: { Icon("minus", size: 12) }
                .buttonStyle(IconButtonStyle(small: true)).accessibilityLabel("Less")
            Text("\(value)").font(.name).foregroundStyle(DS.text).monospacedDigit().frame(minWidth: 32)
            Button { value = min(range.upperBound, value + step) } label: { Icon("plus", size: 12) }
                .buttonStyle(IconButtonStyle(small: true)).accessibilityLabel("More")
        }
        .modifier(SegmentTrack())
    }
}

// MARK: Fields

/// The border and ring of an input.
struct InputFace: ViewModifier {
    var focused = false
    var wrong = false
    var height = DS.Height.control
    func body(content: Content) -> some View {
        let shape = corner(DS.Corner.control)
        content
            .padding(.horizontal, 8)
            .frame(height: height)
            .background(shape.fill(DS.surface))
            .overlay(shape.strokeBorder(wrong ? DS.red : focused ? DS.accent : DS.control))
            .overlay(corner(DS.Corner.control + 1.5).stroke(wrong ? DS.redSoft : focused ? DS.accentSoft : .clear, lineWidth: 3).padding(-1.5))
    }
}

/// A text field with the design's border, focus ring and optional inline error.
struct DSField: View {
    let placeholder: String
    @Binding var text: String
    var secure = false
    var mono = false
    var trailing = false
    /// Outlined in red, with the reason said somewhere else.
    var wrong = false
    var error: String? = nil
    /// Takes the keyboard when it appears, and again when it is enabled.
    var eager = false
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if secure {
                    SecureField("", text: $text)
                } else {
                    TextField("", text: $text)
                }
            }
            .textFieldStyle(.plain)
            .font(mono ? .code : .plain)
            .multilineTextAlignment(trailing ? .trailing : .leading)
            .hint(placeholder, shown: text.isEmpty)
            .focused($focused)
            .accessibilityLabel(placeholder)
            .modifier(InputFace(focused: focused, wrong: wrong || error != nil))
            .opacity(enabled ? 1 : 0.5)
            .onAppear { if eager && enabled { focused = true } }
            .onChange(of: enabled) { _, now in if eager && now { focused = true } }
            if let error { Problem(error) }
        }
    }
}

/// What is wrong, under the thing that needs fixing.
struct Problem: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Icon("exclamationmark.circle.fill")
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.detail).foregroundStyle(DS.bad)
    }
}

/// A form row: right-aligned label in a 96-point column, then the control.
struct FormRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(.plain).foregroundStyle(DS.muted).frame(width: 96, alignment: .trailing)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Small grey section caption, as in "In progress" or "Browsing".
struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.section).foregroundStyle(DS.muted).accessibilityAddTraits(.isHeader)
    }
}

/// The line beside a button that says how its work is going.
struct StatusMessage: View {
    enum State: Equatable { case working, ok, bad }
    let state: State
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            switch state {
            case .working: Spinner()
            case .ok: Icon("checkmark.circle")
            case .bad: Icon("exclamationmark.circle")
            }
            Text(text).lineLimit(2).lineSpacing(1).fixedSize(horizontal: false, vertical: true).help(text)
        }
        .font(.detail)
        .foregroundStyle(state == .ok ? DS.ok : state == .bad ? DS.bad : DS.muted)
        .accessibilityElement(children: .combine)
    }
}

/// 16 points, a 1.5 line, one turn in 0.8 s; still when the Mac asks for less motion.
struct Spinner: View {
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        TimelineView(.animation(paused: still)) { context in
            let turn = still ? 0 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8) / 0.8
            Circle().trim(from: 0, to: 0.75)
                .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(turn * 360))
        }
        .padding(1.5)
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

/// Lays out table cells side by side, each a share of the width, 8 points in from its edges.
struct Columns: Layout {
    let shares: [CGFloat]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        let heights = zip(subviews, shares).map { cell, share in
            cell.sizeThatFits(ProposedViewSize(width: max(0, width * share - 16), height: proposal.height)).height
        }
        return CGSize(width: width, height: heights.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (cell, share) in zip(subviews, shares) {
            let width = bounds.width * share
            cell.place(at: CGPoint(x: x + 8, y: bounds.midY), anchor: .leading,
                       proposal: ProposedViewSize(width: max(0, width - 16), height: bounds.height))
            x += width
        }
    }
}

/// The grey names over a table's columns.
struct ColumnTitles: View {
    let shares: [CGFloat]
    let titles: [String]
    var right: Set<Int> = []
    var body: some View {
        Columns(shares: shares) {
            ForEach(titles.indices, id: \.self) { i in
                Text(titles[i]).frame(maxWidth: .infinity, alignment: right.contains(i) ? .trailing : .leading)
            }
        }
        .font(.system(size: 11, weight: .medium)).foregroundStyle(DS.muted).lineLimit(1)
        .frame(height: DS.Height.control)
        .overlay(alignment: .bottom) { Divide() }
    }
}

// MARK: Sheets and alerts

struct DialogHeading: View {
    let title: String
    var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.sheetTitle).foregroundStyle(DS.text)
                .accessibilityAddTraits(.isHeader)
            if !message.isEmpty {
                Text(message).font(.plain).foregroundStyle(DS.muted).paragraph()
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct DialogActions<Actions: View>: View {
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 8) { actions }
            .controlSize(.large)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 24).padding(.bottom, 20)
    }
}

struct HopAlert<Extra: View, Actions: View>: View {
    enum Tone { case info, warning, danger, neutral }
    let tone: Tone
    let symbol: String
    let title: String
    let message: String
    @ViewBuilder var extra: Extra
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 16) {
                    DialogHeading(title: title, message: message)
                    extra
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(24)
            DialogActions { actions }
        }
        .frame(width: 454)
        .background(DS.surface)
    }

    private var tint: Color {
        switch tone {
        case .info: DS.accentText
        case .warning: DS.amber
        case .danger: DS.bad
        case .neutral: DS.muted
        }
    }
}

extension HopAlert where Extra == EmptyView {
    init(tone: Tone, symbol: String, title: String, message: String, @ViewBuilder actions: () -> Actions) {
        self.init(tone: tone, symbol: symbol, title: title, message: message, extra: { EmptyView() }, actions: actions)
    }
}

struct FormSheet<Accessory: View, Content: View, Actions: View>: View {
    let title: String
    var message = ""
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    DialogHeading(title: title, message: message)
                    Spacer(minLength: 0)
                    accessory
                }
                content
            }
            .padding(24)
            DialogActions { actions }
        }
        .frame(width: 560)
        .background(DS.surface)
    }
}

extension FormSheet where Accessory == EmptyView {
    init(title: String, message: String = "", @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        self.init(title: title, message: message, accessory: { EmptyView() }, content: content, actions: actions)
    }
}

/// Monospaced detail box used inside alerts (fingerprints, error text).
struct DetailBox: View {
    let text: String
    var body: some View {
        ViewThatFits(in: .vertical) {
            detail
            ScrollView { detail }
        }
        .frame(maxHeight: 160)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(DS.field.opacity(0.65)).box()
    }

    private var detail: some View {
        Text(text)
            .font(.code).lineSpacing(3)
            .foregroundStyle(DS.text)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A full-width banner at the top of a pane.
struct Banner: View {
    enum Tone { case info, warning, danger }
    let tone: Tone
    let text: String
    var action: (title: String, run: () -> Void)? = nil
    /// Shows a bar below the text: how far it is, or nil inside for not known yet.
    var progress: Double??
    var symbol: String?
    var lines = 2

    var body: some View {
        HStack(spacing: 12) {
            Symbol(name: symbol ?? (tone == .warning ? "wifi" : tone == .info ? "info" : "exclamationmark"), color: color, size: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(text).font(.plain).monospacedDigit().foregroundStyle(DS.text).lineLimit(lines)
                if let progress { ProgressView(value: progress).progressViewStyle(.linear).controlSize(.small) }
            }
            Spacer(minLength: 0)
            if let action {
                Button(action.title, action: action.run).buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .frame(minHeight: 40)
        .background(corner(DS.Corner.box).fill(background))
    }

    private var color: Color { tone == .warning ? DS.amber : tone == .info ? DS.accent : DS.red }
    private var background: Color { tone == .warning ? DS.amberSoft : tone == .info ? DS.accentSoft : DS.redSoft }
}

struct ToastView: View {
    let toast: Toast
    let close: () -> Void

    var body: some View {
        let shape = corner(DS.Corner.sheet)
        HStack(spacing: 12) {
            Symbol(name: toast.tone == .ok ? "checkmark" : toast.tone == .info ? "info" : "exclamationmark",
                   color: toast.tone == .ok ? DS.green : toast.tone == .info ? DS.accent : DS.red, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(toast.title).font(.windowTitle).foregroundStyle(DS.text)
                Text(toast.detail).font(.detail).foregroundStyle(DS.muted).truncationMode(.middle)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if let action = toast.action {
                Button(action.title) { action.run(); close() }
                    .buttonStyle(.bordered).controlSize(.small)
            }
            Button(action: close) { Icon("xmark", size: 12) }
                .buttonStyle(IconButtonStyle(small: true)).help("Dismiss")
        }
        .padding(12)
        .frame(width: 360)
        .background(shape.fill(DS.glass))
        .background(.ultraThinMaterial, in: shape)
        .overlay(shape.strokeBorder(DS.line))
        .shadow(color: DS.floating, radius: 16, y: 12)
    }
}
