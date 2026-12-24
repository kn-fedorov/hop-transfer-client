import AppKit
import SwiftUI

/// The connection log: every request Hop sent to a server and the answer, newest at the bottom.
struct LogWindow: View {
    @Environment(AppModel.self) private var app
    @State private var lines: [LogLine] = []
    @State private var host = ""
    @State private var search = ""
    @State private var follow = true

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        let hosts = Array(Set(lines.map(\.host))).sorted()
        let shown = lines.filter { line in
            (host.isEmpty || line.host == host)
                && (search.isEmpty || line.message.localizedCaseInsensitiveContains(search))
        }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TrafficLights.gap
                Text("Connection log").font(.windowTitle).foregroundStyle(DS.text)
                Spacer()
                Picker("", selection: $host) {
                    Text("All servers").tag("")
                    ForEach(hosts, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().fixedSize()
                HStack(spacing: 8) {
                    Icon("magnifyingglass").foregroundStyle(DS.muted)
                    TextField("", text: $search).textFieldStyle(.plain).hint("Filter", shown: search.isEmpty).font(.plain)
                        .accessibilityLabel("Filter")
                }
                .padding(.horizontal, 12).frame(width: 180, height: DS.Height.control)
                .background(corner(DS.Corner.box).fill(DS.field))
                Button { copy(shown) } label: { Label("Copy", systemImage: "doc.on.doc") }
                    .buttonStyle(.bordered).disabled(shown.isEmpty)
                Button { app.log.clear(); lines = [] } label: { Label("Clear", systemImage: "trash") }
                    .buttonStyle(.bordered).disabled(lines.isEmpty)
            }
            .padding(.leading, 16).padding(.trailing, 8).frame(height: DS.Height.bar)
            .background(DS.field.opacity(0.45))
            .background(WindowDragArea())
            Divide()
            if shown.isEmpty {
                EmptyPane(title: lines.isEmpty ? "No connection activity" : "No matching entries",
                          message: lines.isEmpty ? "Connect to a server to see its log here." : "Try another server or change the filter.",
                          symbol: lines.isEmpty ? "text.alignleft" : "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(shown.enumerated()), id: \.offset) { i, line in
                                LogRow(line: line, showHost: host.isEmpty).id(i)
                            }
                        }
                        .padding(.vertical, 8)
                        .textSelection(.enabled)
                    }
                    .onChange(of: shown.count) { _, n in
                        if follow, n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
                    }
                    .onAppear { if !shown.isEmpty { proxy.scrollTo(shown.count - 1, anchor: .bottom) } }
                }
            }
            HStack {
                Text("\(shown.count) lines · kept in memory only, never passwords or file contents").lineLimit(1)
                Spacer()
                Toggle("Follow new lines", isOn: $follow).toggleStyle(.checkbox)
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
        .frame(minWidth: 760, minHeight: 380)
        .onAppear { lines = app.log.lines() }
        .onReceive(timer) { _ in
            let fresh = app.log.lines()
            if fresh.count != lines.count || fresh.last != lines.last { lines = fresh }
        }
    }

    private func copy(_ shown: [LogLine]) {
        let text = shown.map { "\(LogRow.time($0)) \($0.host)  \(LogRow.mark($0.level)) \($0.message)" }.joined(separator: "\n")
        app.workspace.copy(text)
    }
}

struct LogRow: View {
    let line: LogLine
    let showHost: Bool

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func time(_ line: LogLine) -> String {
        formatter.string(from: Date(timeIntervalSince1970: TimeInterval(line.timeMs) / 1000))
    }

    static func mark(_ level: LogLevel) -> String {
        switch level {
        case .info: "·"
        case .command: "→"
        case .reply: "←"
        case .error: "!"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Self.time(line)).foregroundStyle(DS.muted)
            if showHost {
                Text(line.host).foregroundStyle(DS.muted).lineLimit(1).frame(width: 130, alignment: .leading)
            }
            Text(Self.mark(line.level)).foregroundStyle(color).frame(width: 10)
            Text(line.message).foregroundStyle(line.level == .error ? DS.bad : line.level == .command ? DS.text : DS.muted)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.code)
        .padding(.horizontal, 16).padding(.vertical, 2)
    }

    private var color: Color {
        switch line.level {
        case .info: DS.muted
        case .command: DS.accent
        case .reply: DS.ok
        case .error: DS.red
        }
    }
}
