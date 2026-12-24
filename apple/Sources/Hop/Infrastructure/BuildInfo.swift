import CryptoKit
import Foundation

/// What the About window shows: version, build, commit, licence and the app's own checksum.
enum BuildInfo {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? coreVersion() }
    static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–" }
    static var commit: String { Bundle.main.object(forInfoDictionaryKey: "HopCommit") as? String ?? "–" }
    static var license: String { Bundle.main.object(forInfoDictionaryKey: "HopLicense") as? String ?? "–" }
    static var sourceURL: URL? { (Bundle.main.object(forInfoDictionaryKey: "HopSourceURL") as? String).flatMap(URL.init(string:)) }

    /// SHA-256 of the app's executable, so it can be compared with the published one.
    static func checksum() async -> String {
        guard let url = Bundle.main.executableURL else { return "" }
        return await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return "" }
            return sha256Hex(data)
        }.value
    }
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
