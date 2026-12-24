import Foundation

extension Site: Identifiable {
    var displayName: String { name.isEmpty ? host : name }
    var summary: String {
        let who = username.isEmpty ? "" : "\(username)@"
        let portPart = port == defaultPort(protocol: self.protocol) ? "" : ":\(port)"
        return "\(self.protocol.label) · \(who)\(host)\(portPart)"
    }

    /// Changes whenever a detail in the Connect form does.
    var formKey: String { [id, name, "\(self.protocol)", host, username, remotePath, localPath, region].joined(separator: "\n") }

    static func newSite() -> Site {
        Site(id: UUID().uuidString, name: "", protocol: .sftp, host: "", port: 22, username: NSUserName(),
             auth: .password, remotePath: "", localPath: "", folder: "", region: "")
    }

    static var thisMac: Site {
        Site(id: "local", name: "This Mac", protocol: .local, host: "", port: 0, username: "",
             auth: .password, remotePath: "", localPath: NSHomeDirectory(), folder: "", region: "")
    }

    /// "ship.example.com · SFTP", as under the server name in the window header.
    var hostLine: String { "\(host.isEmpty && self.protocol == .s3 ? "Amazon S3" : host) · \(self.protocol.label)" }

    /// Whether connecting needs a secret from the Keychain or the user.
    var needsSecret: Bool {
        switch auth {
        case .password: return true
        case .privateKey: return false  // passphrase is optional
        case .agent: return false
        }
    }

    /// "sftp://user@host/path" for a server item.
    func url(forPath raw: String) -> String {
        let path = raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? raw
        // S3 objects are named the way the AWS tools write them: s3://bucket/key.
        if self.protocol == .s3 { return "s3:/" + path }
        let scheme = switch self.protocol {
        case .sftp: "sftp"
        case .ftp: "ftp"
        case .ftpsExplicit, .ftpsImplicit: "ftps"
        case .webDav: "http"
        case .webDavs: "https"
        case .s3: "s3"
        case .local: "file"
        }
        if self.protocol == .webDav || self.protocol == .webDavs {
            let port = port == defaultPort(protocol: self.protocol) ? "" : ":\(port)"
            return "\(scheme)://\(host)\(port)\(path)"
        }
        let user = username.isEmpty ? "" : "\(username)@"
        let port = port == defaultPort(protocol: self.protocol) ? "" : ":\(port)"
        return "\(scheme)://\(user)\(host)\(port)\(path)"
    }

    /// A copy under a new name, for "Duplicate".
    func duplicated() -> Site {
        var copy = self
        copy.id = UUID().uuidString
        copy.name = displayName + " copy"
        return copy
    }

    /// Whether this site signs in with the key at `path`.
    func uses(keyAt path: String) -> Bool {
        if case .privateKey(let p) = auth { return (p as NSString).expandingTildeInPath == path }
        return false
    }
}

extension TransferProtocol: CaseIterable, Identifiable {
    public static var allCases: [TransferProtocol] { [.sftp, .ftpsExplicit, .ftpsImplicit, .ftp, .webDavs, .webDav, .s3] }
    public var id: String { label }
    var label: String {
        switch self {
        case .sftp: "SFTP"
        case .ftp: "FTP"
        case .ftpsExplicit: "FTPS"
        case .ftpsImplicit: "FTPS (implicit)"
        case .local: "Local"
        case .webDav: "WebDAV"
        case .webDavs: "WebDAV (HTTPS)"
        case .s3: "S3"
        }
    }
}

extension TransferProtocol {
    var short: String {
        switch self {
        case .sftp: "SFTP"
        case .ftp: "FTP"
        case .ftpsExplicit, .ftpsImplicit: "FTPS"
        case .local: "Mac"
        case .webDav, .webDavs: "WebDAV"
        case .s3: "S3"
        }
    }
}
