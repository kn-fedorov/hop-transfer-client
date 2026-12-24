import AppKit
import SwiftUI

struct AboutView: View {
    @Environment(AppModel.self) private var app
    @State private var checksum = ""
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 44).background(WindowDragArea())
            VStack(spacing: 0) {
                // Mac icons keep a margin inside their square; this shows the tile itself at 104.
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 128, height: 128).padding(-12)
                    .accessibilityHidden(true)
                    .padding(.top, 8)
                Text("Hop").font(.appName).foregroundStyle(DS.text).padding(.top, 20)
                Text("Version \(BuildInfo.version)").font(.plain).foregroundStyle(DS.muted).padding(.top, 4)
                Text("Free, open-source file transfer for Mac over SFTP, FTP, WebDAV and S3.")
                    .font(.plain).foregroundStyle(DS.text).multilineTextAlignment(.center)
                    .paragraph().frame(width: 300).padding(.top, 16)
                VStack(spacing: 0) {
                    fact("Build", BuildInfo.build)
                    Divide()
                    fact("Commit", BuildInfo.commit, mono: true)
                    Divide()
                    fact("License", BuildInfo.license)
                    Divide()
                    HStack(spacing: 8) {
                        Text("SHA-256").foregroundStyle(DS.muted)
                        Spacer()
                        Text(AboutView.shortened(checksum)).font(.code).foregroundStyle(DS.text)
                            .help(checksum).accessibilityLabel(checksum)
                        Button {
                            app.workspace.copy(checksum)
                            copied = true
                        } label: {
                            HStack(spacing: 8) {
                                Icon(copied ? "checkmark" : "doc.on.doc", size: 12)
                                Text(copied ? "Copied" : "Copy")
                            }
                        }
                        .buttonStyle(.bordered).controlSize(.small).disabled(checksum.isEmpty)
                        .accessibilityLabel("Copy checksum")
                    }
                    .modifier(FactRow())
                }
                .padding(.horizontal, 12)
                .background(DS.field.opacity(0.45)).box()
                .padding(.top, 24)
                Spacer(minLength: 16)
                Text("© 2026 Hop contributors · Released under the \(BuildInfo.license) License")
                    .font(.status).foregroundStyle(DS.muted)
                if let url = BuildInfo.sourceURL {
                    Link("Source code", destination: url).font(.status).foregroundStyle(DS.accentText).padding(.top, 8)
                }
            }
            .padding(.horizontal, 32).padding(.bottom, 20)
        }
        .frame(width: 496, height: 512)
        .background(DS.surface)
        .ignoresSafeArea(.container, edges: .top)
        .background(FlatWindow())
        .background(TrafficLights())
        .task { checksum = await BuildInfo.checksum() }
    }

    /// The first and last 16 digits, so it fits on one line.
    static func shortened(_ checksum: String) -> String {
        if checksum.isEmpty { return "Working it out…" }
        return checksum.count > 33 ? "\(checksum.prefix(16))…\(checksum.suffix(16))" : checksum
    }

    private func fact(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack(spacing: 16) {
            Text(label).foregroundStyle(DS.muted)
            Spacer()
            Text(value).font(mono ? .code : .detail).foregroundStyle(DS.text).monospacedDigit().textSelection(.enabled)
        }
        .modifier(FactRow())
    }
}

private struct FactRow: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.detail).frame(height: 32)
    }
}
