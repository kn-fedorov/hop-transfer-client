import AppKit
import SwiftUI

/// The Transfers window: every transfer, with totals, filters and per-row progress.
struct TransfersWindow: View {
    @Environment(AppModel.self) private var app
    @AppStorage(Pref.maxConcurrent) private var maxConcurrent = 4
    enum Filter: Hashable { case all, active, finished, failed }
    @State private var filter = Filter.all
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    fileprivate static let shares: [CGFloat] = [0.36, 0.27, 0.11, 0.18, 0.08]

    var body: some View {
        let active = app.transfers.active
        let finished = app.transfers.all.filter { if case .done = $0.state { true } else { false } }
        let failed = app.transfers.all.filter {
            switch $0.state { case .failed, .cancelled: true; default: false }
        }
        let rows = switch filter {
        case .all: app.transfers.all
        case .active: active
        case .finished: finished
        case .failed: failed
        }
        VStack(spacing: 0) {
            ZStack {
                HStack(spacing: 8) {
                    TrafficLights.gap
                    Button(action: back) { Icon("chevron.left") }
                        .buttonStyle(IconButtonStyle()).help("Back to files").accessibilityLabel("Back to files")
                    Text("Transfers").font(.windowTitle).foregroundStyle(DS.text)
                    Spacer()
                    if filter == .failed {
                        Button { app.transfers.retryAllFailed() } label: { Label("Try all again", systemImage: "arrow.clockwise") }
                            .buttonStyle(.bordered).disabled(failed.isEmpty)
                    } else if app.transfers.allPaused {
                        Button { app.transfers.resumeAll() } label: { Label("Resume all", systemImage: "play") }
                            .buttonStyle(.bordered)
                    } else {
                        Button { app.transfers.pauseAll() } label: { Label("Pause all", systemImage: "pause") }
                            .buttonStyle(.bordered).disabled(active.isEmpty)
                    }
                    Button { app.transfers.clearFinished() } label: { Label("Clear finished", systemImage: "trash") }
                        .buttonStyle(.bordered).disabled(app.transfers.finished.isEmpty)
                }
                Seg(selection: $filter, options: [
                    .init(value: .all, title: "All \(app.transfers.all.count)"),
                    .init(value: .active, title: "Active \(active.count)"),
                    .init(value: .finished, title: "Finished \(finished.count)"),
                    .init(value: .failed, title: "Failed \(failed.count)"),
                ])
            }
            .padding(.leading, 16).padding(.trailing, 8).frame(height: DS.Height.bar)
            .background(DS.field.opacity(0.45))
            .background(WindowDragArea())
            Divide()
            summary(active)
            ColumnTitles(shares: Self.shares, titles: ["File", "Progress", "Size", "Status", ""], right: [2])
                .padding(.horizontal, 8)
            if rows.isEmpty {
                EmptyPane(title: emptyTitle, message: filter == .all
                          ? "Upload or download files to see their progress here."
                          : "Choose All to see the full transfer queue.",
                          symbol: "arrow.up.arrow.down")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows.reversed(), id: \.id) { t in
                            TransferTableRow(transfer: t, action: {
                                if t.state.isActive { app.transfers.cancel(t) } else { app.transfers.remove(t) }
                            }, secondary: {
                                if t.state.isActive { app.transfers.togglePause(t) } else { app.transfers.retry(t) }
                            })
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }
            HStack {
                Text(footer(active)).lineLimit(1)
                Spacer()
                Text("Up to \(maxConcurrent) transfers at a time")
            }
            .font(.status).foregroundStyle(DS.muted)
            .padding(.horizontal, 16).frame(height: DS.Height.control)
            .background(DS.field.opacity(0.45))
            .overlay(alignment: .top) { Divide() }
        }
        .background(DS.surface)
        .ignoresSafeArea(.container, edges: .top)
        .background(FlatWindow())
        .background(TrafficLights())
        .frame(minWidth: 860, minHeight: 420)
        .navigationTitle("Transfers")
    }

    private var emptyTitle: String {
        switch filter {
        case .all: "No transfers yet"
        case .active: "No active transfers"
        case .finished: "No finished transfers"
        case .failed: "No failed or cancelled transfers"
        }
    }

    /// Shows the files again: the window this one was opened from, or a new one if it was closed.
    private func back() {
        if let files = NSApp.orderedWindows.first(where: { $0.identifier?.rawValue.hasPrefix(HopApp.filesWindow) ?? false }) {
            files.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: HopApp.filesWindow)
        }
        dismissWindow(id: "transfers")
    }

    private func summary(_ active: [TransferUpdate]) -> some View {
        let remainingBytes = active.reduce(UInt64(0)) { $0 + ($1.bytesTotal > $1.bytesDone ? $1.bytesTotal - $1.bytesDone : 0) }
        let remainingFiles = active.reduce(UInt64(0)) { $0 + max(1, $1.filesTotal) - min($1.filesDone, max(1, $1.filesTotal)) }
        let speed = active.reduce(0.0) { $0 + $1.bytesPerSecond }
        return HStack(alignment: .top, spacing: 32) {
            stat("Remaining", active.isEmpty ? "Nothing" : "\(remainingFiles) files · \(Format.bytes(remainingBytes))")
            stat("Speed", speed > 0 ? "\(Format.bytes(UInt64(speed)))/s" : "—")
            stat("Time left", speed > 0 && remainingBytes > 0 ? Format.duration(Double(remainingBytes) / speed) : "—")
            Spacer()
        }
        .padding(16)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Caption(label)
            Text(value).font(.sheetTitle).foregroundStyle(DS.text).monospacedDigit()
        }
    }

    private func footer(_ active: [TransferUpdate]) -> String {
        guard let t = active.first(where: { if case .running = $0.state { true } else { false } }) ?? active.first else {
            return "Idle"
        }
        return "\(t.direction == .upload ? "Uploading to" : "Downloading from") \(t.host)"
    }
}

struct TransferTableRow: View {
    let transfer: TransferUpdate
    let action: () -> Void
    var secondary: () -> Void = {}

    private var secondaryIcon: String? {
        switch transfer.state {
        case .queued, .running, .waiting: "pause"
        case .paused: "play"
        case .failed, .cancelled: "arrow.clockwise"
        case .done: nil
        }
    }

    var body: some View {
        Columns(shares: TransfersWindow.shares) {
            HStack(spacing: 8) {
                FileGlyph(name: transfer.name, isDir: transfer.filesTotal > 1, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(transfer.name).font(.name).foregroundStyle(DS.text)
                    Text("to \(transfer.destination)").font(.detail).foregroundStyle(DS.muted).truncationMode(.middle)
                }
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                ProgressBar(value: fraction, color: barColor)
                Text("\(Int(fraction * 100))%").font(.detail).foregroundStyle(DS.muted).monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
            Text(Format.bytes(transfer.bytesTotal)).font(.plain).foregroundStyle(DS.muted).monospacedDigit().lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
            HStack(spacing: 8) {
                Icon(statusIcon).foregroundStyle(statusColor)
                Text(statusText).foregroundStyle(statusTextColor).lineLimit(1)
            }
            .font(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(statusHelp)
            HStack(spacing: 2) {
                if let icon = secondaryIcon {
                    Button(action: secondary) { Icon(icon) }
                        .buttonStyle(IconButtonStyle(small: true))
                        .help(icon == "arrow.clockwise" ? "Try again" : icon == "play" ? "Resume" : "Pause")
                }
                Button(action: action) { Icon("xmark", size: 12) }
                    .buttonStyle(IconButtonStyle(small: true))
                    .help(transfer.state.isActive ? "Stop" : "Remove from the list")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: DS.Height.bar)
    }

    private var fraction: Double {
        if case .done = transfer.state { return 1 }
        return transfer.bytesTotal > 0 ? min(1, Double(transfer.bytesDone) / Double(transfer.bytesTotal)) : 0
    }

    private var barColor: Color {
        switch transfer.state {
        case .done: DS.green
        case .failed: DS.red
        case .cancelled, .paused, .waiting: DS.slate
        default: DS.accent
        }
    }

    private var statusIcon: String {
        switch transfer.state {
        case .queued: "clock"
        case .waiting: "wifi.exclamationmark"
        case .running: transfer.direction == .upload ? "arrow.up.circle" : "arrow.down.circle"
        case .done: "checkmark.circle.fill"
        case .failed: "exclamationmark.circle.fill"
        case .cancelled: "stop.circle"
        case .paused: "pause.circle"
        }
    }

    private var statusColor: Color {
        switch transfer.state {
        case .running: DS.accent
        case .done: DS.green
        case .failed: DS.red
        default: DS.muted
        }
    }

    private var statusTextColor: Color {
        switch transfer.state {
        case .done: DS.ok
        case .failed: DS.bad
        case .running: DS.text
        default: DS.muted
        }
    }

    private var statusText: String {
        switch transfer.state {
        case .queued: "Waiting"
        case .waiting(let why): why
        case .running: transfer.bytesPerSecond > 0 ? "\(Format.bytes(UInt64(transfer.bytesPerSecond)))/s" : "Starting"
        case .done: "Done"
        case .failed(let m): m
        case .cancelled: "Stopped"
        case .paused: "Paused"
        }
    }

    private var statusHelp: String {
        if case .failed(let m) = transfer.state { return m }
        return statusText
    }
}
