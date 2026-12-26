import AppKit
import SwiftUI
import Testing
@testable import Hop

/// Draws every screen off screen, light and dark. Catches crashes, missing
/// environment values and blank views. Set HOP_SNAPSHOTS to keep the pictures.
@MainActor
@Suite("Every screen draws", .serialized)
struct ScreenTests {
    static func draw(_ name: String, _ view: some View, _ t: TestApp, width: CGFloat? = nil, height: CGFloat? = nil,
                     then act: () async -> Void = {}) async throws {
        let application = NSApplication.shared
        let oldIcon = application.applicationIconImage
        defer {
            if application.applicationIconImage !== oldIcon { application.applicationIconImage = oldIcon }
        }
        for look in ["light", "dark"] {
            if ProcessInfo.processInfo.environment["HOP_SNAPSHOTS"] != nil {
                // The test executable has no bundle icon, so it borrows Hop.app's.
                let support = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Support")
                let file = "AppIcon.icns"
                application.applicationIconImage = try #require(NSImage(contentsOf: support.appendingPathComponent(file)), "\(file)")
            }
            let host = NSHostingView(rootView: view.environment(t.app).frame(width: width, height: height)
                .background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
            window.contentView = host
            window.setContentSize(host.fittingSize)
            try await Task.sleep(for: .milliseconds(100))
            await act()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let size = host.bounds.size
            #expect(size.width > 40 && size.height > 20, "\(name) has no size: \(size)")
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds), "\(name)")
            host.cacheDisplay(in: host.bounds, to: rep)
            var colours = Set<String>()
            for x in stride(from: 0, to: rep.pixelsWide, by: 3) {
                for y in stride(from: 0, to: rep.pixelsHigh, by: 3) where colours.count < 9 {
                    if let c = rep.colorAt(x: x, y: y) { colours.insert(c.description) }
                }
            }
            #expect(colours.count > 8, "\(name) (\(look)) looks blank")
            if let folder = ProcessInfo.processInfo.environment["HOP_SNAPSHOTS"] {
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/\(name)-\(look).png"))
            }
            window.contentView = nil
        }
    }

    static func filled(locked: Bool = false) -> TestApp {
        let t = TestApp(sites: [server("shop", folder: "Work"), server("photos", protocol: .s3, port: 443)], rules: Rule.starter,
                        passcode: locked ? "1234" : nil, touchID: locked)
        t.connector.make = {
            FakeConnection($0, ["/home": [file("/home/images", dir: true), file("/home/index.html", size: 8_200), file("/home/app.js", size: 190_000)]])
        }
        _ = try? t.app.keys.generate(name: "Studio deploy", kind: .ed25519, passphrase: "x")
        for u in [transfer(1, .running, file: "a.jpg", name: "images"), transfer(2, .paused, .download), transfer(3, .done), transfer(4, .failed(message: "No room"))] {
            t.app.transfers.apply(u)
        }
        return t
    }

    @Test func serverSidebar() async throws {
        let site = server("Improve UI/UX design", folder: "Hop")
        let t = TestApp(sites: [site])
        let list = ServerList(library: t.app.servers, addServer: { _ in }) { server in
            ServerRow(site: server, selected: server.id == site.id, connected: false) {}
        }
        .frame(width: DS.serverSidebarWidth, height: 82, alignment: .top)
        .background(DS.side)
        try await Self.draw("server-sidebar", list, t)
        let hovered = VStack(spacing: 2) {
            ServerHeading(title: "Servers", expanded: .constant(true), newServer: {}, newFolder: {}, hovering: true)
            list
        }
        .padding(.top, 8).background(DS.side)
        try await Self.draw("servers-hover", hovered, t, width: DS.serverSidebarWidth)
    }

    @Test func serverRowActions() async throws {
        let site = server("Improve UI/UX design", folder: "Hop")
        let t = TestApp(sites: [site])
        let library = t.app.servers
        var opened = false
        func list(_ hover: ServerList<ServerRow>.HoverRow) -> some View {
            ServerList(library: library, addServer: { _ in }, row: { item in
                ServerRow(site: item, selected: true, connected: false) { opened = true }
            }, hovered: hover)
            .frame(width: DS.serverSidebarWidth, height: 76, alignment: .top)
            .background(DS.side)
        }
        let view = list(.server(site.id))
        try await Self.draw("server-pin", view, t)
        try await Self.draw("folder-actions", list(.folder("Hop")), t)
        let window = hostWindow(view)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        let y = window.frame.height - 47
        let point = NSPoint(x: DS.sidebarInsets.leading + 16, y: y)
        try await click(window, at: point)
        #expect(library.pins == [site.id])
        try await click(window, at: point)
        #expect(library.pins.isEmpty)
        #expect(!opened)
        // The protocol remains part of the row, even while the pin is visible.
        try await click(window, at: NSPoint(x: DS.serverSidebarWidth - DS.sidebarInsets.trailing - 19, y: y))
        #expect(opened && library.pins.isEmpty)
    }

    @Test func sidebarProtocolSpacing() async throws {
        let site = server("Server 1")
        let t = TestApp(sites: [site, server("Northwind Production Archive", protocol: .webDavs),
                                server("Studio", protocol: .ftpsExplicit), server("Backups", protocol: .s3)])
        t.app.servers.togglePin(site.id)
        let list = ServerList(library: t.app.servers, addServer: { _ in }, row: { item in
            ServerRow(site: item, selected: item.id == site.id, connected: false) {}
        }, hovered: .server(site.id))
        let view = VStack(spacing: 2) {
            ServerHeading(title: "Servers", expanded: .constant(true))
            list
        }
        .padding(.vertical, 8).frame(width: DS.serverSidebarWidth).background(DS.side)
        try await Self.draw("sidebar-protocols", view, t)
    }

    /// Route real mouse events to an invisible window without moving the pointer.
    private func hostWindow(_ view: some View) -> NSWindow {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.alphaValue = 0
        window.orderBack(nil)
        return window
    }

    private func click(_ window: NSWindow, at point: NSPoint, modifiers: NSEvent.ModifierFlags = [], count: Int = 1) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: count, pressure: 1))
            NSApplication.shared.sendEvent(event)
            try await Task.sleep(for: .milliseconds(25))
        }
        try await Task.sleep(for: .milliseconds(60))
    }

    /// Sends both clicks at once: with pauses between them, a slow computer turns them into two single clicks.
    private func doubleClick(_ window: NSWindow, at point: NSPoint) throws {
        let start = ProcessInfo.processInfo.systemUptime
        for (step, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp].enumerated() {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: start + Double(step) * 0.02, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1 + step / 2, pressure: 1))
            NSApplication.shared.sendEvent(event)
        }
    }

    @Test func savingAnOpenFormKeepsTheNewFolder() async throws {
        let site = server("Studio")
        let t = TestApp(sites: [site])
        t.app.servers.addFolder("Work")
        let view = ConnectView(selectedID: site.id) { _, _ in Issue.record("Unexpected connection") }
        let window = hostWindow(view.environment(t.app))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        #expect(t.app.servers.move(site, toFolder: "Work") == .saved)
        try await Task.sleep(for: .milliseconds(100))
        t.store.saved = [] // Require a fresh write from Save Changes.
        try await click(window, at: NSPoint(x: window.frame.width - 155, y: 34))
        #expect(t.store.saved == [server("Studio", folder: "Work")])
    }

    @Test func emptyServerFolderOpensAndAcceptsServers() async throws {
        let t = TestApp()
        let library = t.app.servers
        library.addFolder("Work")
        var addIn: String?, opened: String?
        let list = ServerList(library: library, addServer: { addIn = $0 }) { site in
            ServerRow(site: site, selected: false, connected: false) { opened = site.id }
        }
        try await Self.draw("empty-server-folder", list.frame(width: DS.serverSidebarWidth, height: 76, alignment: .top).background(DS.side), t)
        let window = hostWindow(ScrollView { list }.frame(width: DS.serverSidebarWidth, height: 96))
        defer { window.close() }
        func scroll(_ view: NSView) -> NSScrollView? {
            view as? NSScrollView ?? view.subviews.lazy.compactMap(scroll).first
        }
        func clickRow(_ row: Int) async throws {
            try await click(window, at: NSPoint(x: 64, y: window.frame.height - CGFloat(16 + row * 32)))
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(window.contentView.flatMap(scroll)?.verticalScroller is SlimScroller)
        try await clickRow(0)
        try await clickRow(1)
        #expect(addIn == nil)
        try await clickRow(0)
        try await clickRow(1)
        #expect(addIn == nil, "The empty folder message is not a button")
        try await clickRow(0)
        library.save(server("Studio", folder: "Work"), secret: nil)
        try await Task.sleep(for: .milliseconds(100))
        try await clickRow(1)
        #expect(opened == "Studio")
    }

    @Test func pinnedShortcutsAndServerDisclosure() async throws {
        let site = server("Studio", folder: "Work")
        let t = TestApp(sites: [site, server("Archive", protocol: .s3, port: 443)])
        let library = t.app.servers
        library.togglePin("Archive")
        library.togglePin(site.id)
        library.addFolder("Personal")
        var opened: String?
        let view = ServerSections(library: library, addServer: { _ in }, newFolder: {}) { item in
            ServerRow(site: item, selected: item.id == site.id, connected: false) { opened = item.id }
        }
        .frame(width: DS.serverSidebarWidth, height: 348, alignment: .top)
        .background(DS.side)
        try await Self.draw("pinned-servers", view, t)
        let window = hostWindow(view)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        func clickAt(_ top: CGFloat) async throws {
            try await click(window, at: NSPoint(x: 60, y: window.frame.height - top))
        }
        try await clickAt(50)
        #expect(opened == "Archive")
        try await clickAt(82)
        #expect(opened == "Studio")
        opened = nil
        try await clickAt(16) // Collapse Pinned, leaving Servers open.
        try await clickAt(98)
        #expect(opened == "Archive")
        opened = nil
        try await clickAt(64) // Collapse Servers.
        try await clickAt(98)
        #expect(opened == nil)
        try await clickAt(64)
        try await clickAt(98)
        #expect(opened == "Archive")
    }

    @Test func reorderedSidebarKeepsMembersTogether() async throws {
        let t = TestApp(sites: [server("Archive", protocol: .s3), server("Production", folder: "Work"),
                                server("Staging", folder: "Work"), server("Studio", folder: "Personal")])
        let library = t.app.servers
        var opened: String?
        func list(_ marker: SidebarDrop? = nil) -> some View {
            ServerList(library: library, addServer: { _ in }, row: { site in
                ServerRow(site: site, selected: false, connected: false) { opened = site.id }
            }, destination: marker)
            .padding(.vertical, 8).frame(width: DS.serverSidebarWidth, height: 206, alignment: .top)
            .background(DS.side)
        }
        let window = hostWindow(list())
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(library.place(.folder("Personal"), relativeTo: .server("Archive"), at: .before) == .saved)
        #expect(library.place(.server("Staging"), relativeTo: .server("Production"), at: .before) == .saved)
        try await Task.sleep(for: .milliseconds(100))
        for (row, expected) in [(1, "Studio"), (2, "Archive"), (4, "Staging"), (5, "Production")] {
            try await click(window, at: NSPoint(x: 64, y: window.frame.height - CGFloat(23 + row * 32)))
            #expect(opened == expected)
        }
        try await Self.draw("sidebar-reorder", list(SidebarDrop(item: .folder("Personal"), edge: .after)), t)
    }

    @Test func workspaceTabs() async throws {
        let a = server("Production"), b = server("Staging"), c = server("Development", folder: "Work")
        let t = TestApp(sites: [a, b, c]), w = WindowModel(app: t.app)
        t.secrets.kept = [a.id: "a", b.id: "b", c.id: "c"]
        let sidebar = TabSidebar(window: w, showTabs: .constant(true))
            .frame(width: DS.serverSidebarWidth, height: 600).environment(t.app)
            .background(TabShortcuts(model: w))
        let host = hostWindow(sidebar)
        defer { host.close(); w.tabs.forEach { $0.dispose() } }
        try await Task.sleep(for: .milliseconds(120))
        func select(_ y: CGFloat, command: Bool = false) async throws {
            try await click(host, at: NSPoint(x: 72, y: 600 - y), modifiers: command ? .command : [])
        }
        try await select(183)
        await eventually("one click to connect") { w.browser.connectedSite?.id == a.id }
        #expect(!w.showConnect && w.tabs.count == 1)
        try await select(215)
        await eventually("new server in its own tab") { w.browser.connectedSite?.id == b.id }
        #expect(w.tabs.count == 2)
        try await select(215)
        #expect(w.browser.connectedSite?.id == a.id && w.tabs.count == 2)
        try await select(215, command: true)
        #expect(w.tabs.count == 3)
        if w.tabs.count == 3 { w.close(w.browser) }
        try await select(102)
        try doubleClick(host, at: NSPoint(x: 72, y: 600 - 102))
        await eventually("a double-click renames the tab") { w.renaming != nil && w.renaming === w.tabs.first }
        w.renaming = nil
        func shortcut(_ key: String, code: UInt16) async throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            NSApplication.shared.sendEvent(event)
            try await Task.sleep(for: .milliseconds(80))
        }
        try await shortcut("2", code: 19)
        #expect(w.browser.connectedSite?.id == b.id)
        let blank = w.newTab()
        try await shortcut("w", code: 13)
        #expect(!w.tabs.contains { $0 === blank })
        w.openServer(c)
        await eventually("third server") { w.browser.connectedSite?.id == c.id }
        w.browser.disconnect()
        w.selectTab(at: 0)
        t.app.servers.togglePin(a.id)
        try await Self.draw("tabs-sidebar", sidebar, t)
    }

    @Test func restoringTheMainWindowAfterUnlock() async throws {
        let site = server("Studio")
        let t = TestApp(sites: [site], passcode: "1234")
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: Pref.restoreTabs)
        defaults.set(true, forKey: Pref.restoreTabs)
        defer { defaults.set(old, forKey: Pref.restoreTabs) }
        t.secrets.kept[site.id] = "saved"
        t.app.servers.remember([TabBookmark(serverID: site.id, name: "Assets", localPath: "/home",
                                           remotePath: "/home", reconnect: true, selected: true)])
        let host = hostWindow(ContentView().environment(t.app).frame(width: 1200, height: 700))
        defer { host.close() }
        try await Task.sleep(for: .milliseconds(120))
        #expect(t.connector.opened.isEmpty)
        await t.app.lock.unlock(with: "1234")
        await eventually("restored after unlock") { t.app.firstWindow?.browser.connectedSite?.id == site.id }
        let model = try #require(t.app.firstWindow)
        #expect(model.browser.title == "Assets")
        model.newTab().customTitle = "Files"
        await eventually("updated saved order") { t.store.data.session?.last?.name == "Files" }
        defaults.set(false, forKey: Pref.restoreTabs)
        await eventually("cleared when disabled") { t.store.data.session == nil }
    }

    @Test func workingFolders() async throws {
        let site = server("Studio", folder: "Work")
        let t = TestApp(sites: [site, server("Staging", folder: "Work"), server("Archive", protocol: .s3, port: 443)])
        t.connector.make = { target in
            let local = target.protocol == .local
            let folder = local ? "/home/Projects/Northwind" : "/home/www"
            let names = ["assets", "fonts", "images", "scripts", "styles", "about.html", "contact.html",
                         "favicon.png", "index.html", "journal.html", "logo.svg", "robots.txt", "sitemap.xml"]
                + (local ? ["README.md", "studio-collection.zip"] : [])
            let entries = names.enumerated().map { index, name in
                var entry = file(folder + "/" + name, dir: index < 5, size: UInt64(790 + index * 962))
                entry.modified = 1_796_500_000 - Int64(index * 123456)
                return entry
            }
            return FakeConnection(target, ["/home": [], folder: entries])
        }
        t.app.servers.addFavorite("/home/Projects/Northwind", on: .thisMac)
        t.app.servers.addFavorite("/home/www", on: site)
        let w = WindowModel(app: t.app)
        await eventually("local pane") { w.browser.local?.loading == false }
        w.browser.connect(to: site, secret: "pw")
        await eventually("remote pane") { w.browser.remote?.loading == false }
        w.browser.local?.navigate(to: "/home/Projects/Northwind")
        w.browser.remote?.navigate(to: "/home/www")
        await eventually("both folders") { w.browser.local?.loading == false && w.browser.remote?.loading == false }
        w.browser.remote?.selection = ["/home/www/index.html"]
        try await Self.draw("workspace", MainWindow(window: w).environment(w), t, width: 1296, height: 714)
        w.browser.activeSide = .local
        w.browser.local?.filter = "html"
        try await Self.draw("filter", MainWindow(window: w).environment(w), t, width: 1180, height: 620)
        UserDefaults.standard.set(true, forKey: "showSidePanel")
        defer { UserDefaults.standard.removeObject(forKey: "showSidePanel") }
        let progress = TransferUpdate(id: 1, name: "Images", destination: "/home/www", host: "Studio",
                                      direction: .upload, state: .running, bytesDone: 12_500_000, bytesTotal: 26_000_000,
                                      filesDone: 3, filesTotal: 8, bytesPerSecond: 2_400_000,
                                      currentFile: "harbour.jpg", nextFiles: ["morning.jpg", "shore.jpg"], whole: true)
        t.app.transfers.apply(progress)
        w.browser.local?.filter = ""
        try await Self.draw("activity", MainWindow(window: w).environment(w), t, width: 1376, height: 760)
        w.browser.disconnect()
    }

    /// Open folders, tags, links, hidden files, a selection of neighbours, and the Info panel with everything in it.
    @Test func filesAndInfo() async throws {
        let site = server("Studio")
        let t = TestApp(sites: [site])
        t.connector.make = { target in
            func item(_ path: String, dir: Bool = false, mode: UInt32 = 0o644) -> FileEntry {
                var entry = file(path, dir: dir, size: 48_200)
                entry.modified = 1_796_500_000
                entry.permissions = mode
                return entry
            }
            var link = item("/home/latest.html")
            link.isSymlink = true
            return FakeConnection(target, ["/home": [item("/home/images", dir: true, mode: 0o755), item("/home/styles", dir: true, mode: 0o755), item("/home/.env", mode: 0o600),
                                                     item("/home/index.html"), link, item("/home/a very long file name that has to be shortened somewhere.html")],
                                           "/home/images": [item("/home/images/large", dir: true, mode: 0o755), item("/home/images/shore.jpg")],
                                           "/home/images/large": [item("/home/images/large/shore@2x.jpg")]])
        }
        for color in [TagColor.red, .blue] { t.app.tags.toggle(color, on: [file("/home/index.html")], site: site) }
        for color in TagColor.order { t.app.tags.toggle(color, on: [file("/home/latest.html")], site: site) }
        let w = WindowModel(app: t.app)
        await eventually("this Mac") { w.browser.local?.loading == false }
        w.browser.connect(to: site, secret: "pw")
        await eventually("server") { w.browser.remote?.loading == false }
        let pane = try #require(w.browser.remote)
        pane.showHidden = true
        let folder = try #require(pane.entries.first)
        pane.toggleFolder(folder)
        await eventually("open") { pane.entries.contains { $0.name == "large" } }
        pane.toggleFolder(try #require(pane.entries.first { $0.name == "large" }))
        await eventually("deeper") { pane.entries.contains { $0.name == "shore@2x.jpg" } }
        w.panel = .info
        UserDefaults.standard.set(true, forKey: "showSidePanel")
        defer { UserDefaults.standard.removeObject(forKey: "showSidePanel") }
        pane.selection = ["/home/index.html"]
        try await Self.draw("files-info", MainWindow(window: w).environment(w), t, width: 1376, height: 700)
        pane.selection = ["/home/latest.html", "/home/index.html", folder.id]
        try await Self.draw("files-info-several", MainWindow(window: w).environment(w), t, width: 1376, height: 700)
        for (name, id) in [("info-link", "/home/latest.html"), ("info-folder", folder.id), ("info-long", "/home/a very long file name that has to be shortened somewhere.html")] {
            pane.selection = [id]
            try await Self.draw(name, InfoPanel(pane: pane), t, width: 300, height: 520)
        }
        w.browser.disconnect()
    }

    private func views<V: NSView>(_ kind: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(kind, in: $0) }
    }

    /// The real field and checkboxes: when they save, and to which file.
    @Test func changingPermissionsInTheInfoPanel() async throws {
        let site = server("Studio"), t = TestApp()
        t.connector.make = { target in
            FakeConnection(target, ["/home": ["a", "b"].map { var f = file("/home/\($0)"); f.permissions = 0o4644; return f }])
        }
        let b = await t.browser(on: site), pane = try #require(b.remote), connection = try #require(t.connector.last(site.id))
        var changes: [String] { connection.calls.filter { $0.hasPrefix("chmod") } }
        pane.selection = ["/home/a"]
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: InfoPanel(pane: pane).environment(t.app))
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        var field: NSTextField? { views(NSTextField.self, in: window.contentView).first { $0.isEditable } }
        func type(_ text: String) async throws {
            let field = try #require(field)
            #expect(window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            for key in text { editor.insertText(String(key), replacementRange: editor.selectedRange()); try await Task.sleep(for: .milliseconds(30)) }
        }
        await eventually("the field") { field?.stringValue == "644" }

        try await type("0600")
        #expect(field?.stringValue == "600" && changes.isEmpty, "typing alone saves nothing")
        window.makeFirstResponder(nil)
        await eventually("leaving saves") { changes == ["chmod a 4600"] }
        await eventually("listed again") { field?.stringValue == "644" }

        try await type("7x9")
        #expect(field?.stringValue == "7")
        window.makeFirstResponder(nil)
        await eventually("the last number is back") { field?.stringValue == "644" }
        #expect(changes.count == 1)

        try await click(window, at: NSPoint(x: 170, y: 600 - 336)) // Owner: Read
        await eventually("a checkbox saves") { changes.count == 2 }
        #expect(changes.last == "chmod a 4244")
        await eventually("listed") { pane.pendingChanges == 0 && !pane.loading }

        try await type("755")
        pane.selection = ["/home/b"]
        await eventually("saved to the file it was typed for") { changes.count == 3 }
        try await Task.sleep(for: .milliseconds(150))
        #expect(changes.last == "chmod a 4755" && changes.count == 3 && pane.selection == ["/home/b"])
        b.disconnect()
    }

    @Test func clickingLocationsAndFolderArrows() async throws {
        let t = TestApp()
        t.connector.make = { FakeConnection($0, ["/home": [file("/home/images", dir: true)], "/home/images": [file("/home/images/a.jpg")], "/home/Downloads": []]) }
        let w = WindowModel(app: t.app)
        await eventually("this Mac") { w.browser.local?.loading == false }
        let pane = try #require(w.browser.local)
        let window = hostWindow(PaneView(pane: pane, browser: w.browser, side: .local).environment(w).environment(t.app).frame(width: 500, height: 400))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        // 32 for locations, 44 for the path, 28 for headings, 6 above the first row.
        let arrow = NSPoint(x: 8 + 9, y: 400 - (32 + 44 + 28 + 6 + 10))
        let button = try #require(window.contentView?.hitTest(arrow) as? NSButton, "the arrow takes the click")
        #expect(button.frame.size == NSSize(width: 18, height: 20))
        // Not performClick: it can stop the main run loop later, which ends the test run early.
        button.sendAction(button.action, to: button.target)
        await eventually("the folder opened in place") { pane.entries.count == 2 }
        #expect(pane.path == "/home")
        try await click(window, at: NSPoint(x: 250, y: 400 - 20))
        await eventually("Downloads") { pane.path == "/home/Downloads" }
    }

    /// Real clicks on a Run box of the files inside a folder: each is one step, from the dash to on, off and back.
    @Test func clickingTheDash() async throws {
        @MainActor final class Box { var files = FilePermissions(besideFolders: 0o755) }
        struct Host: View {
            let box: Box
            @State var files = FilePermissions(besideFolders: 0o755)
            var body: some View {
                PermissionTable(mode: .constant(files.mode), columnWidth: 60, files: $files).onChange(of: files) { box.files = files }
                    .frame(width: 400, height: 200, alignment: .top)
            }
        }
        let box = Box(), window = hostWindow(Host(box: box))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        // The last column, 60 wide and 4 from the edge; the first row is below 28 of headings.
        let owner = NSPoint(x: 400 - 4 - 30, y: 200 - 28 - 1 - DS.Height.control / 2)
        for (mode, kept) in [(0o744, 0o011), (0o644, 0o011), (0o644, 0o111)] as [(UInt32, UInt32)] {
            try await click(window, at: owner)
            await eventually("one step") { box.files == FilePermissions(mode: mode, kept: kept) }
        }
    }

    @Test func compactBrowser() async throws {
        let t = TestApp(), w = WindowModel(app: t.app)
        await eventually("this Mac") { w.browser.local?.loading == false }
        try await Self.draw("main-first-launch", MainWindow(window: w).environment(w), t, width: 1180, height: 620)
    }

    @Test func mainWindow() async throws {
        let t = Self.filled(), w = WindowModel(app: t.app)
        await eventually("this Mac") { w.browser.local?.loading == false }
        try await Self.draw("main-empty", MainWindow(window: w).environment(w), t, width: 1376, height: 836)
        w.browser.connect(to: server("shop"), secret: "pw")
        await eventually("server") { w.browser.remote?.loading == false }
        w.browser.remote?.selection = ["/home/index.html"]
        try await Self.draw("main", MainWindow(window: w).environment(w), t, width: 1376, height: 836)
        UserDefaults.standard.set(true, forKey: "showSidePanel")
        defer { ["showTabs", "showSidePanel"].forEach(UserDefaults.standard.removeObject) }
        try await Self.draw("main-transfers", MainWindow(window: w).environment(w), t, width: 1376, height: 836)
        try await Self.draw("main-compact", MainWindow(window: w).environment(w), t, width: 1180, height: 620)
        try await Self.draw("sync", SyncSheet(browser: w.browser), t)
        w.panel = .info
        try await Self.draw("main-info", MainWindow(window: w).environment(w), t, width: 1376, height: 836)
        t.connector.last("shop")?.error = .Connection(message: "gone")
        w.browser.remote?.refresh()
        await eventually("lost") { w.browser.lost != nil }
        try await Self.draw("main-lost", MainWindow(window: w).environment(w), t, width: 1376, height: 836)
        UserDefaults.standard.set(false, forKey: "showTabs")
        UserDefaults.standard.set(false, forKey: "showSidePanel")
        try await Self.draw("main-bare", MainWindow(window: w).environment(w), t, width: 1100, height: 700)
        w.browser.disconnect()
    }

    @Test func emptyUtilityWindows() async throws {
        let t = TestApp()
        t.app.log.clear()
        try await Self.draw("transfers-empty", TransfersWindow(), t, width: 860, height: 420)
        try await Self.draw("log-empty", LogWindow(), t, width: 760, height: 380)
    }

    @Test func otherWindows() async throws {
        let t = Self.filled()
        try await Self.draw("transfers", TransfersWindow(), t, width: 1000, height: 560)
        try await Self.draw("log", LogWindow(), t, width: 920, height: 520)
        try await Self.draw("about", AboutView(), t)
        try await Self.draw("connect", ConnectView(selectedID: "shop") { _, _ in }, t)
        try await Self.draw("connect-new", ConnectView(selectedID: nil) { _, _ in }, t)
    }

    @Test func connectionTests() async throws {
        let t = Self.filled(), test = ConnectionTest(connector: t.connector)
        // The answer is checked while the window is up: closing it clears the test.
        func draw(_ name: String, _ expected: ConnectionTest.State) async throws {
            try await Self.draw(name, ConnectView(selectedID: "shop", connect: { _, _ in }, test: test), t) {
                test.run(server("shop"), secret: "pw")
                try? await Task.sleep(for: .milliseconds(50))
                #expect(test.state == expected)
            }
            #expect(test.state == .idle, "closing the window ends the test")
        }
        try await draw("connect-works", .worked("Connection works. Signed in as me."))
        t.connector.make = { _ in throw HopError.Connection(message: "Timed out connecting to shop.test:22.") }
        try await draw("connect-fails", .failed("No answer from shop.test on port 22. Check the address.", .server))
        t.connector.delay = .milliseconds(400)
        try await draw("connect-testing", .testing("Connecting to shop.test…"))
    }

    @Test func settings() async throws {
        let t = Self.filled()
        try await Self.draw("settings", SettingsView(), t)
        try await Self.draw("settings-general", GeneralSettings(), t, width: 640)
        t.workspace.access = true
        await t.app.folderAccess.check()
        try await Self.draw("settings-general-access", GeneralSettings(), t, width: 640)
        try await Self.draw("settings-transfers", TransferSettings(), t, width: 640)
        try await Self.draw("settings-sync", SyncSettings(), t, width: 640)
        try await Self.draw("settings-keys", KeySettings(), t, width: 640)
        try await Self.draw("settings-rules", RuleSettings(), t, width: 640)
        UserDefaults.standard.set("sync", forKey: Pref.settingsTab)
        defer { UserDefaults.standard.removeObject(forKey: Pref.settingsTab) }
        try await Self.draw("settings-saved-sync", SettingsView(), t)
        try await Self.draw("settings-advanced", AdvancedSettings(), t, width: 640)
        try await Self.draw("rule", RuleEditor(rule: Rule.starter[1], sites: t.app.servers.sites) { _ in }, t)
        try await Self.draw("generate-key", GenerateKeySheet { _, _ in }, t)
    }

    @Test func locked() async throws {
        let t = Self.filled(locked: true), lock = t.app.lock
        let size = (width: CGFloat(1376), height: CGFloat(836))
        try await Self.draw("locked", LockedView(), t, width: size.width, height: size.height)
        await lock.unlock(with: "nope")
        try await Self.draw("locked-wrong", LockedView(), t, width: size.width, height: size.height)
        for _ in 0..<4 { await lock.unlock(with: "nope") }
        try await Self.draw("locked-stopped", LockedView(), t, width: size.width, height: size.height)
        try await Self.draw("reset", ResetSheet(), t)
        // The other windows, and the main one, show nothing of their own.
        try await Self.draw("locked-main", ContentView(), t, width: size.width, height: size.height)
    }

    /// Locking takes an open sheet away with everything else, and a reset (of pretend data) starts the window over.
    @Test func lockingCoversSheets() async throws {
        let t = Self.filled(locked: true)
        await t.app.lock.unlock(with: "1234")
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1200, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ContentView().environment(t.app))
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        await eventually("the window's model") { t.app.firstWindow != nil }
        let model = try #require(t.app.firstWindow)
        model.browser.connect(to: server("shop"), secret: "pw")
        await eventually("server") { model.browser.remote?.loading == false }
        model.openConnect()
        await eventually("the sheet is up") { window.attachedSheet != nil }
        t.app.lock.lock()
        await eventually("the sheet is gone") { window.attachedSheet == nil }
        #expect(t.app.firstWindow === model && model.browser.remote != nil, "tabs live on")
        try await t.app.reset()
        await eventually("a new start") { t.app.firstWindow != nil && t.app.firstWindow !== model }
        #expect(model.browser.remote == nil && t.app.firstWindow?.showConnect == false)
    }

    @Test func passcodeSettings() async throws {
        let off = Self.filled(), on = Self.filled(locked: true)
        await on.app.lock.unlock(with: "1234")
        UserDefaults.standard.set("passcode", forKey: Pref.settingsTab)
        defer { UserDefaults.standard.removeObject(forKey: Pref.settingsTab) }
        try await Self.draw("settings-passcode-off", SettingsView(), off)
        try await Self.draw("settings-passcode-on", SettingsView(), on)
        try await Self.draw("passcode-turn-on", PasscodeSheet(changing: false), off)
        try await Self.draw("passcode-change", PasscodeSheet(changing: true), on)
        try await Self.draw("passcode-short", PasscodeSheet(changing: false, problem: off.app.lock.problem(with: "12", confirm: "")), off)
        try await Self.draw("passcode-turn-off", TurnOffPasscodeSheet(), on)
    }

    @Test func alerts() async throws {
        let t = Self.filled(), items = [file("/home/a 1.jpg"), file("/home/a 2.jpg")]
        try await Self.draw("name", NameSheet(title: "New folder", message: "In /home", symbol: "folder", initial: "untitled", action: "Create") { _ in }, t)
        try await Self.draw("new-file", NameSheet(title: "New file", message: "In “www” on shop.", symbol: "doc.badge.plus", initial: "untitled.txt", action: "Create") { _ in }, t)
        try await Self.draw("rename", NameSheet(title: "Rename “Annual report.pdf”", message: "", symbol: "pencil",
                                               initial: "Annual report.pdf", action: "Rename") { _ in }, t)
        try await Self.draw("delete", DeleteSheet(items: items, place: "shop") {}, t)
        try await Self.draw("delete-folder", DeleteFolderSheet(name: "Work", servers: 2) {}, t)
        try await Self.draw("host-key", HostKeySheet(prompt: HostKeyPrompt(key: HostKeyInfo(host: "h", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:x")) { _ in }), t)
        let failure = ConnectFailure(site: server("shop"), error: .Connection(message: "Timed out"),
                                     text: String(repeating: "Connection timed out while waiting for a response.\n", count: 20))
        try await Self.draw("failure-long", FailureSheet(failure: failure, retry: {}, edit: {}, askPassword: {}), t)
        try await Self.draw("password", PasswordSheet(site: server("shop")) { _, _ in }, t)
        try await Self.draw("batch-rename", BatchRenameSheet(items: items, existing: []) { _ in }, t)
        for tone in [StatusMessage.State.working, .ok, .bad] {
            try await Self.draw("status-\(tone)", StatusMessage(state: tone, text: "Connecting to shop.test…").padding(24), t)
        }
        let toasts = VStack(spacing: 8) {
            ToastView(toast: Toast(tone: .ok, title: "Upload finished", detail: "12 files to shop")) {}
            ToastView(toast: Toast(tone: .danger, title: "Couldn’t upload a.jpg", detail: "No room", action: .init(title: "Try again") {})) {}
        }
        try await Self.draw("toasts", toasts.padding(48), t)
        try await Self.draw("folder-access", FolderAccessSheet { _, _ in }, t)
        try await Self.draw("quit", QuitSheet(count: 2) { _ in }, t)
        let site = server("shop"), pane = PaneModel(app: t.app, connection: FakeConnection(site, ["/www": ["assets", "blog", "old"].map { file("/www/\($0)", dir: true) }]), startPath: "/www")
        try await Self.draw("move", MoveSheet(pane: pane, items: [file("/www/blog/index.html")], folder: "/www") { _ in }, t)
        try await Self.draw("quit-edits", QuitSheet(count: 1, edits: true) { _ in }, t)
        try await Self.draw("preview", PreviewSheet(files: [file("/srv/film.mov")], size: 1_234_000_000) { _ in }, t)
        try await Self.draw("uninstall", UninstallSheet(), t)
        try await Self.draw("uninstall-app-left", UninstallSheet(onlyAppLeft: true), t)
        try await Self.draw("permissions", PermissionsSheet(items: items, place: "shop") { _, _ in }, t)
        try await Self.draw("permission-progress", Banner(tone: .info, text: "Changing permissions in “www”: 1200 of 3400, 2 failed", action: ("Stop", {}), progress: .some(0.35)).frame(width: 420).padding(), t)
        try await Self.draw("permissions-inside", PermissionsSheet(items: [file("/srv/www", dir: true)], place: "shop", commit: { _, _ in }, everything: true), t)
        let clash = TransferConflict(transferId: 1, name: "a.jpg", direction: .upload, sourceSize: 1, sourceModified: 1, targetSize: 2, targetModified: nil, count: 1, changedSinceOpened: false)
        try await Self.draw("conflict", ConflictSheet(prompt: ConflictPrompt(conflict: clash, host: "h") { _ in }), t)
        let changed = TransferConflict(transferId: 1, name: "index.html", direction: .upload, sourceSize: 8200, sourceModified: 1_700_000_000, targetSize: 8100, targetModified: 1_700_003_600, count: 1, changedSinceOpened: true)
        try await Self.draw("conflict-edited", ConflictSheet(prompt: ConflictPrompt(conflict: changed, host: "shop.test") { _ in }), t)
        let access = AccessPrompt(transferID: 1, file: "/bucket/site/logo.png", message: "Anyone can open it now, but afterwards only you could. The server didn't keep the access list.") { _ in }
        try await Self.draw("access", AccessSheet(prompt: access), t)
        for (name, activity) in [("upload", .upload), ("edit", .edit("/copy"))] as [(String, AccessPrompt.Activity)] {
            let prompt = AccessPrompt(transferID: 1, activity: activity, file: access.file, message: "Hop can't tell who may open /bucket/site/logo.png: permission denied. If others can open it now, afterwards only you could.") { _ in }
            try await Self.draw("access-\(name)", AccessSheet(prompt: prompt), t)
        }
        for (i, e) in [HopError.Authentication(message: "no"), .Connection(message: "Timed out"), .HostKeyChanged(host: "h", fingerprint: "SHA256:x", file: "/k", line: 3)].enumerated() {
            try await Self.draw("failure-\(i)", FailureSheet(failure: ConnectFailure(site: server("shop"), error: e, text: describe(e)), retry: {}, edit: {}, askPassword: {}), t)
        }
    }
}
