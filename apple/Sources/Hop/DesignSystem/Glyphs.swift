import AppKit
import SwiftUI

/// Match Finder without reading individual files or following links.
struct FileGlyph: View {
    let name: String
    let isDir: Bool
    var size: CGFloat = 17

    var body: some View {
        if isDir, InterfaceTheme.shared.folders != .standard {
            Image(systemName: "folder.fill").resizable().scaledToFit()
                .foregroundStyle(InterfaceTheme.shared.folders.text)
                .frame(width: size, height: size).accessibilityHidden(true)
        } else {
            Image(nsImage: FileIcons.icon(forName: name, isDir: isDir))
            .resizable().interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}
