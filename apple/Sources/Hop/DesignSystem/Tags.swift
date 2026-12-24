import AppKit
import SwiftUI

extension TagColor {
    var color: Color {
        switch self {
        case .red: Color(hex: 0xEF4B4B)
        case .orange: Color(hex: 0xF5962A)
        case .yellow: Color(hex: 0xF2C524)
        case .green: Color(hex: 0x38B653)
        case .blue: Color(hex: 0x3B82F6)
        case .purple: Color(hex: 0xA267E0)
        case .gray: Color(hex: 0x9A9EA8)
        }
    }
}

/// Overlapping tag dots, as in the file list.
struct TagDots: View {
    let tags: [TagColor]
    var selected = false
    var body: some View {
        HStack(spacing: -3) {
            ForEach(tags) { t in
                Circle().fill(t.color).frame(width: 10, height: 10)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.16)))
                    .background(Circle().fill(selected ? Color.white : .clear).padding(-1.5))
            }
        }
    }
}

/// Small coloured circles for the Tags menu (menus only draw images, not SwiftUI shapes).
@MainActor
enum TagSwatch {
    private static var cache: [String: NSImage] = [:]

    static func image(_ color: Color, checked: Bool) -> NSImage {
        let key = "\(color.description)|\(checked)"
        if let hit = cache[key] { return hit }
        let ns = NSColor(color)
        let image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5))
            ns.setFill()
            circle.fill()
            if checked {
                NSColor.white.setStroke()
                let tick = NSBezierPath()
                tick.lineWidth = 1.6
                tick.move(to: NSPoint(x: 4.2, y: 7.2))
                tick.line(to: NSPoint(x: 6.2, y: 5.0))
                tick.line(to: NSPoint(x: 9.8, y: 9.2))
                tick.stroke()
            }
            return true
        }
        cache[key] = image
        return image
    }
}

@MainActor
enum AppIcon {
    private static var cache: [URL: NSImage] = [:]
    static func small(_ app: URL) -> NSImage {
        if let hit = cache[app] { return hit }
        let image = NSWorkspace.shared.icon(forFile: app.path)
        image.size = NSSize(width: 16, height: 16)
        cache[app] = image
        return image
    }
}
