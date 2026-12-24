import Foundation
import Observation

/// SSH keys Hop can sign in with.
struct KeyLibrary {
    let store: KeyStore

    // Queries

    func all() -> [SshKeyInfo] { store.all() }

    // Commands. Those that make a key return it.

    func generate(name: String, kind: KeyKind, passphrase: String) throws -> SshKeyInfo {
        try store.generate(name: name, kind: kind, passphrase: passphrase.isEmpty ? nil : passphrase)
    }

    func importKey(at path: String) throws -> SshKeyInfo { try store.importKey(at: path) }

    func remove(_ key: SshKeyInfo) throws { try store.remove(at: key.path) }
}

/// Transfer rules.
@MainActor
@Observable
final class RuleLibrary {
    private(set) var all: [Rule]
    @ObservationIgnored private let store: RuleStore

    init(store: RuleStore) {
        self.store = store
        all = store.all()
    }

    func replaceAll(_ rules: [Rule]) {
        all = rules
        store.replaceAll(rules)
    }
}

/// Colour tags. On this Mac they are Finder tags; on servers Hop keeps them itself.
@MainActor
@Observable
final class TagLibrary {
    /// Server tags by "site id|path".
    private var remote: [String: [TagColor]]
    /// Finder tags read so far, by path; refreshed when a folder is listed.
    private var local: [String: [TagColor]] = [:]
    @ObservationIgnored private let files: TagFiles

    init(files: TagFiles) {
        self.files = files
        remote = files.serverTags()
    }

    // MARK: Queries

    func tags(_ entry: FileEntry, site: Site) -> [TagColor] {
        site.protocol == .local ? local[entry.path] ?? [] : remote[Self.key(entry, site)] ?? []
    }

    // MARK: Commands

    /// Reads Finder tags for a freshly listed local folder.
    func loadFinderTags(_ entries: [FileEntry]) {
        for e in entries {
            let tags = files.finderTags(at: e.path)
            local[e.path] = tags.isEmpty ? nil : tags
        }
    }

    func toggle(_ color: TagColor, on entries: [FileEntry], site: Site) {
        let adding = entries.contains { !tags($0, site: site).contains(color) }
        for e in entries {
            let others = tags(e, site: site).filter { $0 != color }
            let new = TagColor.sorted(adding ? others + [color] : others)
            if site.protocol == .local {
                files.setFinderTags(new, at: e.path)
                local[e.path] = new.isEmpty ? nil : new
            } else {
                remote[Self.key(e, site)] = new.isEmpty ? nil : new
            }
        }
        if site.protocol != .local { files.saveServerTags(remote) }
    }

    /// Forgets the tags on server files. Finder tags belong to the files on this Mac and stay.
    func removeServerTags() {
        remote = [:]
        files.saveServerTags([:])
    }

    private static func key(_ entry: FileEntry, _ site: Site) -> String { "\(site.id)|\(entry.path)" }
}
