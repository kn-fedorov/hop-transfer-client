import Foundation
import Testing
@testable import Hop

@Suite("Domain rules")
struct DomainTests {
    @Test(arguments: [("/", "/", "/"), ("/a", "a", "/"), ("/a/b c", "b c", "/a"), ("/a/b/", "b", "/a")])
    func paths(path: String, leaf: String, parent: String) {
        #expect(FilePath.leaf(of: path) == leaf)
        #expect(FilePath.parent(of: path) == parent)
    }

    @Test func serverAddresses() {
        #expect(server("a").url(forPath: "/x y/ü#1") == "sftp://me@a.test/x%20y/%C3%BC%231")
        #expect(server("a", port: 2222).url(forPath: "/x") == "sftp://me@a.test:2222/x")
        #expect(server("a", protocol: .webDavs, port: 443).url(forPath: "/x") == "https://a.test/x")
        #expect(server("a", protocol: .webDav, port: 8080).url(forPath: "/x") == "http://a.test:8080/x")
        #expect(server("a", protocol: .s3, port: 443).url(forPath: "/bucket/k") == "s3://bucket/k")
        #expect(server("a", protocol: .ftpsImplicit, port: 990).url(forPath: "/x") == "ftps://me@a.test/x")
        #expect(server("a", port: 2222).summary == "SFTP · me@a.test:2222")
    }

    @Test func sites() {
        let key = server("a", auth: .privateKey(path: "~/.ssh/id"))
        #expect(!key.needsSecret && server("a").needsSecret && !server("a", auth: .agent).needsSecret)
        #expect(key.uses(keyAt: NSHomeDirectory() + "/.ssh/id") && !key.uses(keyAt: "/id") && !server("a").uses(keyAt: "/id"))
        let copy = key.duplicated()
        #expect(copy.id != key.id && copy.name == "a copy" && copy.auth == key.auth)
        #expect(Set(TransferProtocol.allCases.map(\.label)).count == 7)
    }

    @Test func rulesBecomeEngineOptions() {
        let rules = [Rule(patterns: [".env"], action: .neverUpload), Rule(patterns: ["*.sh"], action: .setPermissions, mode: "755"),
                     Rule(patterns: ["*.map"], action: .skipDuringSync), Rule(patterns: ["*.sql"], action: .neverUpload, siteID: "a"),
                     Rule(patterns: ["bad"], action: .setPermissions, mode: "9x")]
        let p = FakePreferences().transfers
        #expect(p.options(rules: rules).skip == [".DS_Store", ".env"])
        #expect(p.options(rules: rules, siteID: "a").skip == [".DS_Store", ".env", "*.sql"])
        #expect(p.options(rules: rules, siteID: "b").skip == [".DS_Store", ".env"])
        #expect(p.options(rules: rules).modeRules == [ModeRule(patterns: ["*.sh"], mode: 0o755)])
        #expect(p.syncSkip(rules: rules, siteID: "a") == [".DS_Store", ".env", "*.map", "*.sql"])
    }

    @Test func rulesSurviveSaving() throws {
        let rules = Rule.starter + [Rule(patterns: ["ü*"], action: .skipDuringSync, siteID: "s")]
        #expect(try JSONDecoder().decode([Rule].self, from: JSONEncoder().encode(rules)) == rules)
    }

    @Test func tags() {
        for c in TagColor.allCases { #expect(TagColor(finderName: c.finderName) == c) }
        #expect(TagColor(finderName: "Work") == nil)
        #expect(TagColor.sorted([.gray, .red]) == [.red, .gray])
    }

    @Test func errorsAndFormats() {
        #expect(HopError.Connection(message: "x").isConnectionLost && !HopError.Remote(message: "x").isConnectionLost)
        #expect(describe(HopError.InvalidName(name: "a/b")).contains("a/b"))
        #expect(Format.permissions(0o754) == "rwxr-xr--" && Format.permissions(nil) == "")
        #expect(Format.permissions(0o4644) == "rw-r--r--")
        #expect(Format.duration(0) == "About 1 s" && Format.duration(3700).contains("1h"))
        _ = Format.bytes(.max)
    }
}

@Suite("Renaming many files")
struct BatchRenameTests {
    let items = [file("/IMG_4021.jpg"), file("/IMG_4022.jpg"), file("/notes"), file("/dir.d", dir: true)]
    func names(_ change: (inout BatchRename) -> Void) -> [String] {
        var r = BatchRename()
        change(&r)
        return r.changes(items).map(\.1)
    }

    @Test func replace() {
        #expect(names { _ in } == items.map(\.name))
        #expect(names { $0.find = "IMG_"; $0.replace = "p" }[0] == "p4021.jpg")
        #expect(names { $0.find = "img_"; $0.replace = "p" }[0] == "IMG_4021.jpg")
        #expect(names { $0.find = "img_"; $0.replace = "p"; $0.matchCase = false }[0] == "p4021.jpg")
        #expect(names { $0.find = "(\\d+)"; $0.replace = "<$1>"; $0.regex = true }[1] == "IMG_<4022>.jpg")
        #expect(names { $0.find = "("; $0.regex = true } == items.map(\.name), "half a pattern changes nothing")
    }

    @Test func add() {
        #expect(names { $0.mode = .add; $0.addText = "-x" } == ["IMG_4021-x.jpg", "IMG_4022-x.jpg", "notes-x", "dir.d-x"])
        #expect(names { $0.mode = .add; $0.addText = "x-"; $0.position = .before }[0] == "x-IMG_4021.jpg")
    }

    @Test func number() {
        #expect(BatchRename.suggestedBase(for: items) == "IMG")
        #expect(names { $0.mode = .number; $0.baseName = "p" } == ["p-1.jpg", "p-2.jpg", "p-3", "p-4"])
        #expect(names { $0.mode = .number; $0.baseName = "p"; $0.start = "98" }[2] == "p-100")
        // Any number typed is safe: this one used to crash.
        for start in ["9223372036854775807", "-9223372036854775808", "-5", "", "x"] {
            #expect(Set(names { $0.mode = .number; $0.start = start }).count == 4)
        }
    }

    @Test func clashes() {
        var r = BatchRename()
        r.find = "4021"; r.replace = "4022"
        let c = r.changes(items)
        #expect(r.clashes("IMG_4022.jpg", in: c, existing: []))
        #expect(!r.clashes("notes", in: c, existing: ["notes"]), "keeps its own name")
        #expect(r.clashes("taken", in: c, existing: ["taken"]))
        for bad in ["", ".", "..", "a/b"] { #expect(r.clashes(bad, in: c, existing: [])) }
    }
}
