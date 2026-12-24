import Foundation

/// New names for several files at once.
struct BatchRename {
    enum Mode: Hashable { case replace, add, number }
    enum Position: Hashable { case before, after }

    var mode = Mode.replace
    var find = ""
    var replace = ""
    var matchCase = true
    var regex = false
    var addText = ""
    var position = Position.after
    var baseName = ""
    /// The first number, as typed.
    var start = "1"

    /// "IMG_4021.jpg" suggests "IMG" for numbered names.
    static func suggestedBase(for items: [FileEntry]) -> String {
        ((items.first?.name ?? "file") as NSString).deletingPathExtension
            .trimmingCharacters(in: .decimalDigits.union(.punctuationCharacters))
    }

    func changes(_ items: [FileEntry]) -> [(FileEntry, String)] {
        items.enumerated().map { ($1, newName(for: $1, index: $0, of: items.count)) }
    }

    /// Whether `name` can't be used: not a file name, given twice, or taken by something else in the folder.
    func clashes(_ name: String, in changes: [(FileEntry, String)], existing: Set<String>) -> Bool {
        if name.isEmpty || name == "." || name == ".." || name.contains("/") { return true }
        if changes.filter({ $0.1 == name }).count > 1 { return true }
        // An item keeping its own name is fine.
        return existing.contains(name) && !changes.contains { $0.0.name == name && $0.1 == name }
    }

    private func newName(for item: FileEntry, index: Int, of count: Int) -> String {
        let name = item.name
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        switch mode {
        case .replace:
            guard !find.isEmpty else { return name }
            if regex {
                let opts: NSRegularExpression.Options = matchCase ? [] : [.caseInsensitive]
                guard let re = try? NSRegularExpression(pattern: find, options: opts) else { return name }
                return re.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name), withTemplate: replace)
            }
            return name.replacingOccurrences(of: find, with: replace, options: matchCase ? [] : [.caseInsensitive])
        case .add:
            guard !addText.isEmpty else { return name }
            let s = position == .before ? addText + stem : stem + addText
            return ext.isEmpty || item.isDir ? (position == .before ? addText + name : name + addText) : "\(s).\(ext)"
        case .number:
            // Kept within reason, so a very long number can't overflow.
            let first = min(max(Int(start) ?? 1, 0), 999_999_999)
            let width = String(count + first).count
            let num = String(format: "%0\(width)d", first + index)
            let base = baseName.isEmpty ? stem : baseName
            return ext.isEmpty || item.isDir ? "\(base)-\(num)" : "\(base)-\(num).\(ext)"
        }
    }
}
