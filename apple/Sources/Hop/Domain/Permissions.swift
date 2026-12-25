/// Permissions written as three digits: owner, group, everyone.
enum PermissionNumber {
    /// The bits the digits and checkboxes stand for. Setuid, setgid and sticky lie above them.
    static let bits: UInt32 = 0o777

    /// The three Run boxes.
    static let run: UInt32 = 0o111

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

/// What files inside a folder get.
struct FilePermissions: Equatable {
    var mode: UInt32
    /// Bits each file keeps as it has them. They are off in `mode`.
    var kept: UInt32

    /// What files get next to folders with `mode`: the same, except that Run stays as each file has it.
    init(besideFolders mode: UInt32) {
        self.init(mode: mode & PermissionNumber.bits & ~PermissionNumber.run, kept: PermissionNumber.run)
    }

    init(mode: UInt32, kept: UInt32) { (self.mode, self.kept) = (mode, kept) }

    /// A typed number. Only what it changes is no longer kept.
    mutating func set(_ new: UInt32) {
        kept &= ~(new ^ mode)
        mode = new
    }

    /// A click on a Run box: kept, then on, then off, then kept again.
    mutating func cycle(_ bit: UInt32) {
        if kept & bit != 0 {
            kept &= ~bit
            mode |= bit
        } else if mode & bit != 0 {
            mode &= ~bit
        } else {
            kept |= bit
        }
    }

    /// For one file, with its own special bits. Nil when it should keep something nobody knows.
    func mode(for file: FileEntry) -> UInt32? {
        guard let has = file.permissions ?? (kept == 0 ? 0 : nil) else { return nil }
        let own = ~PermissionNumber.bits | kept
        return has & own | mode & ~own
    }
}
