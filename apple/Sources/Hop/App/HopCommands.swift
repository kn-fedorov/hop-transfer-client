import SwiftUI

/// The menu bar.
struct HopCommands: Commands {
    let app: AppModel
    @FocusedValue(\.windowModel) private var window
    @FocusedValue(\.activePane) private var pane
    @Environment(\.openWindow) private var openWindow
    @AppStorage(Pref.showHidden) private var showHidden = true

    private var isFavorite: Bool {
        pane.map { app.servers.favorite($0.folderForFavorites, on: $0.site) != nil } ?? false
    }

    private func tabName(_ index: Int) -> String {
        guard let window, window.tabs.indices.contains(index) else { return "Tab \(index + 1)" }
        return window.title(for: window.tabs[index])
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Hop") { openWindow(id: "about") }
                .disabled(app.lock.isLocked)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { openWindow(id: "settings") }
                .keyboardShortcut(",")
                .disabled(app.lock.isLocked)
            Divider()
            Button("Lock Hop") { app.lock.lock() }
                .keyboardShortcut("l")
                .disabled(!app.lock.isOn || app.lock.isLocked)
        }
        CommandGroup(after: .newItem) {
            Button("New Tab") { window?.newTab() }
                .keyboardShortcut("t")
                .disabled(window == nil)
            Button("Close Tab") { if let w = window { w.requestClose(w.browser) } }
                .keyboardShortcut("w")
                .disabled(window.map { !$0.canClose($0.browser) } ?? true)
            Menu("Select Tab") {
                ForEach(0..<9, id: \.self) { index in
                    Button(tabName(index)) { window?.selectTab(at: index) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                        .disabled((window?.tabs.count ?? 0) <= index)
                }
            }
            Divider()
            Button("Connect…") { window?.openConnect() }
                .keyboardShortcut("k")
                .disabled(window == nil)
            Button("New Folder") { pane?.newFolderRequest += 1 }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(pane == nil)
            Button("New File") { pane?.newFileRequest += 1 }
                .disabled(pane == nil)
        }
        CommandGroup(after: .pasteboard) {
            // Goes to the list with the keyboard, like Copy and Paste.
            Button("Move Items Here") { NSApp.sendAction(#selector(FileTable.Table.moveItemsHere(_:)), to: nil, from: nil) }
                .keyboardShortcut("v", modifiers: [.command, .option])
                .disabled(pane == nil || app.lock.isLocked)
        }
        CommandGroup(after: .textEditing) {
            Button("Filter Folder") { pane?.filterFocusRequest += 1 }
                .keyboardShortcut("f")
                .disabled(pane == nil)
            Button("Search Subfolders") {
                pane?.filterFocusRequest += 1
                pane?.searchesSubfolders = true
            }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(pane == nil)
        }
        CommandGroup(before: .toolbar) {
            Button(showHidden ? "Hide Hidden Files" : "Show Hidden Files") { showHidden.toggle() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(app.lock.isLocked)
            Divider()
        }
        CommandMenu("Server") {
            Button(window?.browser.paired == true ? "Copy Selection Right" : "Upload Selection") { window?.browser.upload(window?.browser.local?.selectedEntries ?? []) }
                .keyboardShortcut("u")
                .disabled(window?.browser.connectedSite == nil || (window?.browser.local?.selection.isEmpty ?? true))
            Button(window?.browser.paired == true ? "Copy Selection Left" : "Download Selection") { window?.browser.download(window?.browser.remote?.selectedEntries ?? []) }
                .keyboardShortcut("d")
                .disabled(window?.browser.remote?.selection.isEmpty ?? true)
            Divider()
            Button("Get Info") { window?.showInfo() }
                .keyboardShortcut("i")
                .disabled(window == nil)
            Button("Rename…") { pane?.renameRequest += 1 }
                .disabled(pane?.selection.isEmpty ?? true)
            Button("Move to…") { pane?.moveRequest += 1 }
                .disabled(pane.map { $0.isLocal || $0.selection.isEmpty } ?? true)
            Button(pane?.isLocal ?? true ? "Move to Trash" : "Delete…") { pane?.deleteRequest += 1 }
                .keyboardShortcut(.delete)
                .disabled(pane?.selection.isEmpty ?? true)
            Divider()
            Button("Disconnect") { window?.browser.disconnect() }
                .keyboardShortcut("e")
                .disabled(window?.browser.connectedSite == nil)
            Divider()
            Button("Stop All Transfers") { window?.app.transfers.cancelAll() }
                .disabled(window?.app.transfers.active.isEmpty ?? true)
            Button("Show Connection Log") { openWindow(id: "log") }
                .keyboardShortcut("k", modifiers: [.command, .option])
                .disabled(app.lock.isLocked)
        }
        CommandMenu("Go") {
            Button("Back") { pane?.goBack() }
                .keyboardShortcut("[")
                .disabled(!(pane?.canGoBack ?? false))
            Button("Forward") { pane?.goForward() }
                .keyboardShortcut("]")
                .disabled(!(pane?.canGoForward ?? false))
            Button("Enclosing Folder") { pane?.goUp() }
                .keyboardShortcut(.upArrow)
                .disabled(!(pane?.canGoUp ?? false))
            Divider()
            Button("Go to Folder…") { pane?.pathEditRequest += 1 }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(pane == nil)
            Button(isFavorite ? "Remove from Favorites" : "Add to Favorites") { if let pane { pane.toggleFavorite(pane.folderForFavorites) } }
                .keyboardShortcut("t", modifiers: [.command, .control])
                .disabled(pane == nil)
            Button("Switch Side") {
                guard let b = window?.browser, b.connectedSite != nil else { return }
                b.activeSide = b.activeSide == .local ? .remote : .local
            }
            .keyboardShortcut(.tab, modifiers: [.control])
            Divider()
            Button("Refresh") { pane?.reload() }
                .keyboardShortcut("r")
                .disabled(pane == nil)
        }
        CommandGroup(before: .windowList) {
            Button("Transfers") { openWindow(id: "transfers") }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(app.lock.isLocked)
            Divider()
        }
    }
}
