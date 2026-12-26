import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The list of files in a pane, on the Mac's own table: it scrolls under its own header,
/// draws only the rows in view, and drags files in and out like Finder does.
struct FileTable: NSViewRepresentable {
    let pane: PaneModel
    let browser: BrowserModel
    let side: BrowserModel.Side
    var showDate = true
    /// Tags to draw, by path.
    let tags: [String: [TagColor]]
    @Binding var dropTargeted: Bool
    let open: (FileEntry) -> Void
    let rename: ([FileEntry]) -> Void
    let delete: ([FileEntry]) -> Void
    var preview: () -> Void = {}
    let menu: ([FileEntry]) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = Table()
        table.style = .plain
        table.headerView = nil
        table.rowHeight = TableInset.row
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.focusRingType = .none
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (column, width) in [(Column.name, 200), (.size, sizeWidth), (.date, pane.dateWidth + TableInset.value)] {
            let c = NSTableColumn(identifier: .init(column.rawValue))
            c.width = width
            c.minWidth = column == .name ? 60 : 44
            if column != .name { c.maxWidth = 480 }
            c.resizingMask = column == .name ? .autoresizingMask : []
            if column == .date { c.isHidden = !showDate }
            c.title = column.title
            table.addTableColumn(c)
        }
        let coordinator = context.coordinator
        table.coordinator = coordinator
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked)
        table.registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        table.setDraggingSourceOperationMask(pane.isLocal ? [.copy, .move, .generic, .link] : .copy, forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setAccessibilityLabel(pane.isLocal ? "Files on this Mac" : "Files on \(pane.site.displayName)")
        coordinator.table = table

        let scroll = Scroll()
        // The window's title bar must not push the list or its scroller around.
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: TableInset.top, left: 0, bottom: 0, right: 0)
        scroll.scrollerInsets = NSEdgeInsets(top: -TableInset.top, left: 0, bottom: 0, right: 0)
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.verticalScroller = SlimScroller()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.documentView = table
        coordinator.show(pane.entries, in: pane.path, tags: tags, selection: pane.selection)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let date = (scroll.documentView as? NSTableView)?.tableColumns.last, date.isHidden == showDate {
            date.isHidden = !showDate
            scroll.tile()
        }
        if let table = scroll.documentView as? NSTableView {
            let size = sizeWidth, date = pane.dateWidth + TableInset.value
            if table.tableColumns[1].width != size || table.tableColumns[2].width != date {
                table.tableColumns[1].width = size
                table.tableColumns[2].width = date
                scroll.tile()
            }
        }
        context.coordinator.parent = self
        context.coordinator.show(pane.entries, in: pane.path, tags: tags, selection: pane.selection)
    }

    /// Without dates, the sizes are what ends at the selection's edge.
    private var sizeWidth: CGFloat { pane.sizeWidth + (showDate ? 0 : TableInset.value) }

    enum Column: String {
        case name, size, date
        var title: String { self == .name ? "Name" : self == .size ? "Size" : "Date modified" }
    }

    /// Keeps the rows exactly as wide as the list: the names take what the other columns leave.
    private final class Scroll: NSScrollView {
        override func tile() {
            super.tile()
            guard let table = documentView as? NSTableView, let names = table.tableColumns.first else { return }
            let width = max(names.minWidth, contentView.bounds.width - table.tableColumns.dropFirst().filter { !$0.isHidden }.reduce(0) { $0 + $1.width })
            if names.width != width { names.width = width }
        }
    }

    final class Table: NSTableView {
        weak var coordinator: Coordinator?

        override func becomeFirstResponder() -> Bool {
            coordinator?.activate()
            return super.becomeFirstResponder()
        }

        override func mouseDown(with event: NSEvent) {
            coordinator?.activate()
            super.mouseDown(with: event)
        }

        override func keyDown(with event: NSEvent) {
            let plain = event.modifierFlags.intersection([.command, .option, .control]).isEmpty
            switch event.specialKey {
            case .carriageReturn? where plain, .enter? where plain: coordinator?.renameSelection()
            case .leftArrow? where plain, .rightArrow? where plain:
                if coordinator?.disclose(open: event.specialKey == .rightArrow) != true { super.keyDown(with: event) }
            case nil where plain && event.charactersIgnoringModifiers == " ":
                if !event.isARepeat { coordinator?.parent.preview() }
            case .delete? where plain, .deleteForward? where plain: coordinator?.deleteSelection()
            default: super.keyDown(with: event)
            }
        }

        // The Edit menu sends these to whatever has the keyboard, so text fields keep their own.
        @objc func copy(_ sender: Any?) { coordinator?.copySelection() }
        @objc func paste(_ sender: Any?) { coordinator?.paste(moving: false) }
        @objc func moveItemsHere(_ sender: Any?) { coordinator?.paste(moving: true) }
        @objc func undo(_ sender: Any?) { coordinator?.undo() }

        override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            guard let coordinator else { return false }
            switch item.action {
            case #selector(copy(_:)): return coordinator.canCopy
            case #selector(paste(_:)), #selector(moveItemsHere(_:)): return coordinator.canPaste
            case #selector(undo(_:)):
                let name = coordinator.undoName
                (item as? NSMenuItem)?.title = name.map { "Undo \($0)" } ?? "Undo"
                return name != nil
            default: return super.validateUserInterfaceItem(item)
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            coordinator?.activate()
            return coordinator?.menu(forRow: row(at: convert(event.locationInWindow, from: nil)))
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: FileTable
        weak var table: NSTableView?
        private var entries: [FileEntry] = []
        private var tags: [String: [TagColor]] = [:]
        private var folder: String?
        private var showsDate = true
        private var expanded: Set<String> = []
        /// Set while the table is told the selection, so it doesn't tell it back.
        private var telling = false
        /// What is being dragged out of this table.
        private(set) var dragged: [FileEntry] = []
        /// The list whose files are being dragged, for the sidebar.
        static weak var dragging: Coordinator?

        init(_ parent: FileTable) { self.parent = parent }

        // MARK: Showing

        func show(_ new: [FileEntry], in path: String, tags newTags: [String: [TagColor]], selection: Set<String>) {
            guard let table else { return }
            telling = true
            defer { telling = false }
            if new != entries || newTags != tags || expanded != parent.pane.expanded || showsDate != parent.showDate {
                showsDate = parent.showDate
                expanded = parent.pane.expanded
                entries = new
                tags = newTags
                table.reloadData()
            }
            defer {
                if let item = parent.pane.revealing, let row = entries.firstIndex(where: { $0.path == item }) {
                    parent.pane.revealing = nil
                    table.scrollRowToVisible(row)
                }
            }
            let rows = IndexSet(entries.indices.filter { selection.contains(entries[$0].id) })
            if rows != table.selectedRowIndexes { table.selectRowIndexes(rows, byExtendingSelection: false) }
            if path != folder {
                folder = path
                table.scroll(NSPoint(x: 0, y: -TableInset.top))
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, let kind = Column(rawValue: column.identifier.rawValue), entries.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? Cell ?? Cell(kind)
            cell.show(entries[row], tags: tags[entries[row].path] ?? [], pane: parent.pane, atEnd: !parent.showDate)
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { Row() }

        func tableView(_ tableView: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? {
            entries.indices.contains(row) ? entries[row].name : nil
        }

        // MARK: Choosing

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !telling else { return }
            parent.pane.selection = Set(selected.map(\.id))
        }

        private var selected: [FileEntry] {
            (table?.selectedRowIndexes ?? []).filter(entries.indices.contains).map { entries[$0] }
        }

        func activate() { if parent.browser.activeSide != parent.side { parent.browser.activeSide = parent.side } }

        @objc func doubleClicked() {
            guard let row = table?.clickedRow, entries.indices.contains(row) else { return }
            parent.open(entries[row])
        }

        func disclose(open: Bool) -> Bool {
            guard selected.count == 1, let entry = selected.first, entry.isDir, !entry.isSymlink else { return false }
            if open != parent.pane.expanded.contains(entry.path) { parent.pane.toggleFolder(entry) }
            return true
        }

        func renameSelection() { if !selected.isEmpty { parent.rename(selected) } }
        func deleteSelection() { if !selected.isEmpty { parent.delete(selected) } }

        // MARK: Copying, pasting and undoing

        private var isLocked: Bool { parent.browser.app.lock.isLocked }
        var canCopy: Bool { !isLocked && !selected.isEmpty }
        var canPaste: Bool { parent.browser.canPaste(on: parent.side) }
        var undoName: String? { isLocked ? nil : parent.browser.undo.next?.name }

        func copySelection() { parent.browser.copy(selected, on: parent.side) }
        func paste(moving: Bool) {
            let (browser, side) = (parent.browser, parent.side)
            Task { await browser.paste(on: side, moving: moving) }
        }
        func undo() {
            let browser = parent.browser
            Task { await browser.undoLast() }
        }

        func menu(forRow row: Int) -> NSMenu? {
            var items: [FileEntry] = []
            if entries.indices.contains(row) {
                if table?.isRowSelected(row) == false { table?.selectRowIndexes([row], byExtendingSelection: false) }
                items = selected
            }
            return NSHostingMenu(rootView: parent.menu(items))
        }

        // MARK: Dragging out

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard entries.indices.contains(row) else { return nil }
            let entry = entries[row]
            if parent.pane.isLocal { return URL(fileURLWithPath: entry.path) as NSURL }
            return Promise(entry, from: parent.side == .local ? parent.browser.leftServer ?? parent.browser : parent.browser)
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt point: NSPoint, forRowIndexes rows: IndexSet) {
            dragged = rows.filter(entries.indices.contains).map { entries[$0] }
            Self.dragging = self
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
            dragged = []
            Self.dragging = nil
            target(false)
            // Finder may have moved the files away.
            if operation != [], parent.pane.isLocal { parent.pane.refresh() }
        }

        // MARK: Dropping in

        private func dropped(_ info: any NSDraggingInfo) -> DroppedFiles? {
            if let from = (info.draggingSource as? Table)?.coordinator {
                return from.parent.pane.isLocal ? .here(from.dragged.map(\.path), fromHop: true) : .onServer(from.dragged, from.parent.side == .local ? from.parent.browser.leftServer ?? from.parent.browser : from.parent.browser)
            }
            let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            return urls.isEmpty ? nil : .here(urls.map(\.path), fromHop: false)
        }

        private func effect(of info: any NSDraggingInfo, into folder: String) -> DropEffect? {
            guard let files = dropped(info) else { return nil }
            // Option leaves only copying.
            return parent.browser.effect(of: files, on: parent.side, into: folder, copying: !info.draggingSourceOperationMask.contains(.move))
        }

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            // A folder under the pointer takes the files; anywhere else means the folder on screen.
            let under = tableView.row(at: tableView.convert(info.draggingLocation, from: nil))
            if entries.indices.contains(under), entries[under].isDir, let effect = effect(of: info, into: entries[under].path) {
                tableView.setDropRow(under, dropOperation: .on)
                target(false)
                return effect == .move ? .move : .copy
            }
            guard let effect = effect(of: info, into: parent.pane.path) else { target(false); return [] }
            tableView.setDropRow(-1, dropOperation: .on)
            target(true)
            return effect == .move ? .move : .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            target(false)
            let folder = entries.indices.contains(row) ? entries[row].path : parent.pane.path
            guard let files = dropped(info), let effect = effect(of: info, into: folder) else { return false }
            parent.browser.drop(files, on: parent.side, into: folder, effect: effect)
            return true
        }

        func tableView(_ tableView: NSTableView, draggingExited info: (any NSDraggingInfo)?) { target(false) }

        fileprivate func target(_ on: Bool) { if parent.dropTargeted != on { parent.dropTargeted = on } }
    }

    // MARK: Rows

    /// The selection as in the design: inset, rounded, and one shape for rows next to each other.
    private final class Row: NSTableRowView {
        override func drawSelection(in dirtyRect: NSRect) {
            let r = DS.Corner.control
            var box = bounds.insetBy(dx: TableInset.value, dy: 0)
            // Taller than the row where the shape goes on, so its corners fall outside.
            if isPreviousRowSelected { box.origin.y -= r; box.size.height += r }
            if isNextRowSelected { box.size.height += r }
            (isEmphasized ? NSColor(DS.accent) : .unemphasizedSelectedContentBackgroundColor).setFill()
            NSBezierPath(roundedRect: box, xRadius: r, yRadius: r).fill()
        }

        override func drawDraggingDestinationFeedback(in dirtyRect: NSRect) {
            NSColor(DS.accent).setStroke()
            let box = NSBezierPath(roundedRect: bounds.insetBy(dx: TableInset.value + 1, dy: 1), xRadius: DS.Corner.control, yRadius: DS.Corner.control)
            box.lineWidth = 2
            box.stroke()
        }

        override var isNextRowSelected: Bool { didSet { needsDisplay = true } }
        override var isPreviousRowSelected: Bool { didSet { needsDisplay = true } }
    }

    private final class Cell: NSTableCellView {
        private let kind: Column
        private let host: Host
        private var entry: FileEntry?
        private var tags: [TagColor] = []
        private weak var pane: PaneModel?
        private let disclosure = NSButton()
        private var indent: CGFloat = 0
        /// The last column on screen.
        private var atEnd = false
        /// The folder of a search result.
        private var place: String?

        /// Clicks and drags belong to the table.
        private final class Host: NSHostingView<FileCell> {
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }

        init(_ kind: Column) {
            self.kind = kind
            host = Host(rootView: FileCell(kind: kind, entry: nil, tags: [], selected: false))
            super.init(frame: .zero)
            identifier = .init(kind.rawValue)
            host.sizingOptions = []
            host.safeAreaRegions = []
            addSubview(host)
            if kind == .name {
                disclosure.isBordered = false
                disclosure.imagePosition = .imageOnly
                disclosure.target = self
                disclosure.action = #selector(toggle)
                addSubview(disclosure)
            }
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        @objc private func toggle() { if let entry { pane?.toggleFolder(entry) } }

        func show(_ entry: FileEntry, tags: [TagColor], pane: PaneModel, atEnd: Bool) {
            self.pane = pane
            self.atEnd = atEnd
            place = kind == .name ? pane.search?.place(of: entry) : nil
            toolTip = place == nil ? nil : entry.path
            let depth = pane.search != nil ? 0 : max(0, entry.path.split(separator: "/").count - pane.path.split(separator: "/").count - 1)
            indent = CGFloat(min(depth, 8)) * TableInset.indent
            if kind == .name {
                disclosure.isHidden = !entry.isDir || entry.isSymlink || pane.search != nil
                let open = pane.expanded.contains(entry.path)
                disclosure.image = open ? Self.down : Self.right
                disclosure.setAccessibilityLabel(open ? "Collapse folder" : "Expand folder")
            }
            needsLayout = true
            self.entry = entry
            self.tags = tags
            draw()
        }

        override func layout() {
            super.layout()
            let start = kind == .name ? TableInset.icon + indent : 0
            host.frame = NSRect(x: start, y: 0, width: max(0, bounds.width - start), height: bounds.height)
            disclosure.frame = NSRect(x: TableInset.value + indent, y: 0, width: TableInset.arrow, height: bounds.height)
        }

        private static let right = arrow(NSSize(width: 5, height: 9), [(0.75, 0.75), (4.25, 4.5), (0.75, 8.25)])
        private static let down = arrow(NSSize(width: 9, height: 5), [(0.75, 4.25), (4.5, 0.75), (8.25, 4.25)])

        private static func arrow(_ size: NSSize, _ points: [(CGFloat, CGFloat)]) -> NSImage {
            let image = NSImage(size: size, flipped: false) { _ in
                let line = NSBezierPath()
                line.lineWidth = 1.5
                line.lineCapStyle = .round
                line.lineJoinStyle = .round
                line.move(to: NSPoint(x: points[0].0, y: points[0].1))
                for point in points.dropFirst() { line.line(to: NSPoint(x: point.0, y: point.1)) }
                line.stroke()
                return true
            }
            image.isTemplate = true
            return image
        }

        override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { draw() } } }

        private func draw() {
            let selected = backgroundStyle == .emphasized
            host.rootView = FileCell(kind: kind, entry: entry, tags: tags, selected: selected, atEnd: atEnd, place: place)
            disclosure.contentTintColor = selected ? .white : NSColor(DS.muted)
        }
    }

    /// Hands a server file to Finder, which says where it wants it once it is dropped.
    private final class Promise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
        private let entry: FileEntry
        private let browser: BrowserModel
        private static let queue = OperationQueue()

        @MainActor
        init(_ entry: FileEntry, from browser: BrowserModel) {
            self.entry = entry
            self.browser = browser
            super.init()
            fileType = (entry.isDir ? .folder : UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data).identifier
            delegate = self
        }

        override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
            super.writableTypes(for: pasteboard) + [.init(SidebarDrag.serverFiles.identifier)]
        }

        override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
            type.rawValue == SidebarDrag.serverFiles.identifier ? Data() : super.pasteboardPropertyList(forType: type)
        }

        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String { FilePath.leaf(of: entry.name) }

        func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler done: @escaping (Error?) -> Void) {
            let entry = entry, browser = browser
            nonisolated(unsafe) let done = done
            Task { @MainActor in
                do {
                    try await browser.download(entry, as: url.path)
                    done(nil)
                } catch { done(error) }
            }
        }
    }
}

/// One cell of the file list.
struct FileCell: View {
    let kind: FileTable.Column
    let entry: FileEntry?
    let tags: [TagColor]
    let selected: Bool
    /// The last column on screen, which leaves out the selection's inset.
    var atEnd = false
    /// The folder of a search result.
    var place: String?

    var body: some View {
        if let entry {
            switch kind {
            case .name:
                HStack(spacing: TableInset.gap) {
                    FileGlyph(name: entry.name, isDir: entry.isDir, size: TableInset.glyph)
                        .opacity(entry.name.hasPrefix(".") ? 0.55 : 1)
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(selected ? Color.white : DS.text)
                        .layoutPriority(1)
                    if entry.isSymlink {
                        Image(systemName: "arrow.turn.up.right").font(.system(size: 9)).foregroundStyle(selected ? Color.white : DS.muted)
                    }
                    if let place {
                        Text(place).font(.detail).lineLimit(1).truncationMode(.head)
                            .foregroundStyle(selected ? Color.white.opacity(0.8) : DS.muted)
                            .padding(.leading, 4)
                            // Long names leave it some room.
                            .frame(minWidth: 72, alignment: .leading)
                    }
                    Spacer(minLength: 4)
                    TagDots(tags: tags, selected: selected)
                }
                .font(.plain)
                .frame(maxHeight: .infinity)
            case .size:
                muted(entry.isDir ? "—" : Format.bytes(entry.size)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .padding(.trailing, TableInset.size + (atEnd ? TableInset.value : 0))
            case .date:
                muted(entry.modifiedDate.map { Format.date.string(from: $0) } ?? "")
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).padding(.leading, TableInset.date)
            }
        }
    }

    private func muted(_ text: String) -> some View {
        Text(text).font(.detail).monospacedDigit().lineLimit(1).foregroundStyle(selected ? Color.white : DS.muted)
    }
}
