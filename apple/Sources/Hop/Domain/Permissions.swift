/// Permissions written as three digits: owner, group, everyone.
enum PermissionNumber {
    /// The bits the digits and checkboxes stand for. Setuid, setgid and sticky lie above them.
    static let bits: UInt32 = 0o777

    /// What files get next to folders with `mode`: the same, but nobody can run them.
    static func forFiles(_ mode: UInt32) -> UInt32 { mode & bits & ~0o111 }

    static func text(_ mode: UInt32) -> String {
        let digits = String(mode & bits, radix: 8)
        return String(repeating: "0", count: 3 - digits.count) + digits
    }

    /// What stays in the field after typing: up to three digits from 0 to 7, or what was there before.
    static func typed(_ new: String, after old: String) -> String {
        let text = new.count == 4 && new.hasPrefix("0") ? String(new.dropFirst()) : new
        return text.count <= 3 && text.allSatisfy { ("0"..."7").contains($0) } ? text : old
    }

    /// `mode` with the typed digits, or nil until there are three.
    static func mode(_ text: String, keeping mode: UInt32) -> UInt32? {
        guard text.count == 3, let typed = UInt32(text, radix: 8) else { return nil }
        return mode & ~bits | typed
    }
}
