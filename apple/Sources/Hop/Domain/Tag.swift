import Foundation

/// Colour tags on files. On this Mac they are Finder tags; on servers Hop keeps them itself.
enum TagColor: Int, CaseIterable, Codable, Identifiable {
    case red = 6, orange = 7, yellow = 5, green = 2, blue = 4, purple = 3, gray = 1
    var id: Int { rawValue }

    /// Finder's tag names for its colours.
    var finderName: String {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .blue: "Blue"
        case .purple: "Purple"
        case .gray: "Gray"
        }
    }

    static let order: [TagColor] = [.red, .orange, .yellow, .green, .blue, .purple, .gray]

    init?(finderName: String) {
        guard let c = TagColor.order.first(where: { $0.finderName == finderName }) else { return nil }
        self = c
    }

    static func sorted(_ tags: [TagColor]) -> [TagColor] {
        order.filter(tags.contains)
    }
}
