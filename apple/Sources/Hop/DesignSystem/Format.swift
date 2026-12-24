import Foundation

/// How sizes, dates and permissions are written.
enum Format {
    static func bytes(_ n: UInt64) -> String {
        if n == 0 { return "0 bytes" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file)
    }

    static let date: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMddyyyyHHmm")
        return f
    }()

    static func permissions(_ mode: UInt32?) -> String {
        guard let p = mode else { return "" }
        let chars: [(UInt32, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"), (0o040, "r"), (0o020, "w"),
            (0o010, "x"), (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        return String(chars.map { p & $0.0 != 0 ? $0.1 : "-" })
    }

    static func duration(_ seconds: Double) -> String {
        if seconds < 60 { return "About \(max(1, Int(seconds.rounded()))) s" }
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds < 3600 ? [.minute] : [.hour, .minute]
        f.unitsStyle = .abbreviated
        return "About " + (f.string(from: seconds) ?? "")
    }
}
