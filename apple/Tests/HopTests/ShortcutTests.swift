import Foundation
import Testing

/// SwiftUI can't be asked for a menu's shortcuts, so this reads them from the source.
@Suite("Menu shortcuts")
struct ShortcutTests {
    static let menus = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Sources/Hop/App/HopCommands.swift").standardizedFileURL

    /// "l command+option" for `.keyboardShortcut("l", modifiers: [.option, .command])`.
    static func shortcuts(in source: String) -> [String] {
        source.matches(of: #/\.keyboardShortcut\(("[^"]+"|\.\w+)(?:, modifiers: \[?([^\])]*)\]?)?\)/#).map { found in
            let modifiers = found.2.map { $0.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .")) } } ?? ["command"]
            return "\(found.1.lowercased()) \(modifiers.sorted().joined(separator: "+"))"
        }
    }

    @Test func eachOpensOneThing() throws {
        let source = try String(contentsOf: Self.menus, encoding: .utf8)
        let all = Self.shortcuts(in: source)
        // Every shortcut is read, but for ⌘1 to ⌘9, which are made in a loop.
        #expect(all.count == source.components(separatedBy: ".keyboardShortcut(").count - 2)
        let twice = Dictionary(grouping: all, by: { $0 }).filter { $1.count > 1 }.keys
        #expect(twice.isEmpty, "used twice: \(twice.sorted())")
        #expect(all.contains("\"l\" command+option") && all.contains("\"k\" command+option"))
        // Taken by macOS in every app: hide, hide others, minimise, quit, full screen, the Dock.
        for system in ["h command", "h command+option", "m command", "q command", "f command+control", "d command+option"] {
            #expect(!all.contains("\"\(system.first!)\"\(system.dropFirst())"))
        }
    }
}
