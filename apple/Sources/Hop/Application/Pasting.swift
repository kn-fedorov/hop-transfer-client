import Foundation

// Copy and paste between panes, tabs and Finder. Each way uses what dragging, Duplicate or Move to…
// uses; only moving between two places is more than that.
extension BrowserModel {
    private func pane(on side: Side) -> PaneModel? { side == .local ? local : remote }

    func copy(_ items: [FileEntry], on side: Side) {
        guard !app.lock.isLocked, !items.isEmpty, let pane = pane(on: side) else { return }
        if pane.isLocal {
            app.copied.copy(items.topmost.map(\.path))
        } else {
            app.copied.copy(items.topmost, on: pane.site, from: side == .local ? leftServer ?? self : self)
        }
    }

    /// Whether there is something to paste and somewhere to put it.
    func canPaste(on side: Side) -> Bool {
        guard !app.lock.isLocked, let pane = pane(on: side) else { return false }
        return !isLost(pane) && !app.copied.isEmpty
    }

    /// Pastes into the folder a pane shows. `moving` takes the files away from where they were.
    func paste(on side: Side, moving: Bool = false) async {
        guard canPaste(on: side), let pane = pane(on: side), let content = app.copied.content() else { return }
        let folder = pane.path
        do {
            switch content {
            case .here(let paths):
                if moving { try await move(paths, to: pane, folder) } else { try await copy(paths, to: pane, folder) }
            case .onServer(let files):
                if !pane.isLocal, pane.site.address == files.address {
                    try await pasteWithin(files, pane, folder, moving: moving)
                } else {
                    try await paste(files, from: source(of: files), to: pane, folder, on: side, moving: moving)
                }
            case .forgotten:
                throw HopError.Local(message: "Hop no longer has these files. Copy them again.")
            }
        } catch {
            app.toasts.show(.danger, moving ? "Couldn’t move" : "Couldn’t paste", describe(error))
        }
    }

    /// The pane that is still connected to the server the files were copied on.
    private func source(of files: CopiedFiles.OnServer) throws -> BrowserModel {
        guard let source = files.source, let pane = source.remote, source.lost == nil, pane.site.address == files.address else {
            throw HopError.Local(message: "“\(files.server)” isn’t connected any more. Connect to it and copy the files again.")
        }
        return source
    }

    // MARK: Files on this Mac

    private func copy(_ paths: [String], to pane: PaneModel, _ folder: String) async throws {
        guard pane.isLocal else {
            app.transfers.upload(paths, to: folder, on: pane.site, secret: pane.secret)
            return
        }
        let (own, others) = (paths.filter { FilePath.parent(of: $0) == folder }, paths.filter { FilePath.parent(of: $0) != folder })
        if !own.isEmpty { await pane.duplicate(try await entries(own, on: pane.connection)) }
        if !others.isEmpty { try await place(others, in: folder, moving: false, on: pane) }
    }

    private func move(_ paths: [String], to pane: PaneModel, _ folder: String) async throws {
        if pane.isLocal {
            guard !paths.contains(where: { FilePath.parent(of: $0) == folder }) else {
                throw HopError.Local(message: paths.count == 1 ? "It is in this folder already." : "Some of them are in this folder already.")
            }
            try await place(paths, in: folder, moving: true, on: pane)
            for other in panes where other.isLocal && other !== pane { other.refresh() }
            return
        }
        guard let mac = macPane else { throw HopError.Local(message: "This Mac’s files aren’t open yet.") }
        try await moveAcross(try await entries(paths, on: mac.connection), from: mac, to: pane, folder) { item in
            try await self.app.transfers.uploadStaged(item.path, to: folder, on: pane.site, secret: pane.secret)
        }
    }

    /// As their folders list them, which tells links from what they point to.
    private func entries(_ paths: [String], on connection: ConnectionProtocol) async throws -> [FileEntry] {
        var lists: [String: [FileEntry]] = [:]
        var found: [FileEntry] = []
        for path in paths {
            let folder = FilePath.parent(of: path)
            if lists[folder] == nil { lists[folder] = try await connection.list(path: folder) }
            guard let entry = lists[folder]?.first(where: { $0.path == path }) else {
                throw HopError.Local(message: "“\(FilePath.leaf(of: path))” isn’t there any more.")
            }
            found.append(entry)
        }
        return found
    }

    // MARK: Files on servers

    private func pasteWithin(_ files: CopiedFiles.OnServer, _ pane: PaneModel, _ folder: String, moving: Bool) async throws {
        if moving {
            if let reason = pane.whyNotMove(files.items, into: folder) { throw HopError.Local(message: reason) }
            app.copied.forget()
            await pane.move(files.items, into: folder)
            if let other = files.source?.remote, other !== pane { other.refresh() }
            return
        }
        let (own, others) = (files.items.filter { FilePath.parent(of: $0.path) == folder }, files.items.filter { FilePath.parent(of: $0.path) != folder })
        guard !others.contains(where: { $0.isDir && FilePath.contains($0.path, folder) }) else {
            throw HopError.Local(message: "A folder can’t be copied into itself.")
        }
        if !own.isEmpty { await pane.duplicate(own) }
        for item in others { app.transfers.copy(item, into: folder, on: pane.site, secret: pane.secret) }
    }

    private func paste(_ files: CopiedFiles.OnServer, from source: BrowserModel, to pane: PaneModel, _ folder: String, on side: Side, moving: Bool) async throws {
        guard let origin = source.remote else { return }
        guard moving else {
            (side == .local ? leftServer ?? self : self).copyFromServer(files.items, source: source, destination: pane, folder: folder)
            return
        }
        app.copied.forget()
        try await moveAcross(files.items, from: origin, to: pane, folder) { item in
            let transfers = self.app.transfers, workspace = self.app.workspace
            if pane.isLocal { return try await transfers.fetch(item, to: folder, from: origin.site, secret: origin.secret) }
            let staging = workspace.makeOpeningFolder(), copy = FilePath.joined(staging, item.name)
            defer { workspace.discardCopy(copy) }
            let here = try await transfers.fetch(item, to: staging, from: origin.site, secret: origin.secret)
            let there = try await transfers.uploadStaged(copy, to: folder, on: pane.site, secret: pane.secret)
            return here && there
        }
    }

    // MARK: Moving between two places

    /// Copies each item and removes the original only once all of it has arrived and neither has
    /// changed meanwhile. `send` returns whether nothing was left out or renamed. Originals on this
    /// Mac go to the Trash. Stops at the first failure.
    private func moveAcross(_ items: [FileEntry], from origin: PaneModel, to pane: PaneModel, _ folder: String,
                            send: (FileEntry) async throws -> Bool) async throws {
        undo.clear()
        var moved = 0
        defer {
            if moved > 0 {
                app.toasts.show(.ok, moved == 1 ? "Moved 1 item" : "Moved \(moved) items",
                                "To \(FilePath.leaf(of: folder)) on \(pane.isLocal ? "this Mac" : pane.site.displayName)")
            }
            transfersFinished()
            origin.refresh()
        }
        for item in items {
            do {
                let before = try await origin.connection.contents(entry: item)
                guard !before.contains(where: \.isSymlink) else { throw HopError.Local(message: "It has links in it, which a copy wouldn’t keep.") }
                guard try await send(item) else { throw HopError.Local(message: "Something was left out or got another name.") }
                let copy = try await pane.connection.stat(path: FilePath.joined(folder, item.name))
                guard try await pane.connection.contents(entry: copy).holdAll(of: before) else { throw HopError.Local(message: "The copy isn’t complete.") }
                guard try await origin.connection.contents(entry: item) == before else { throw HopError.Local(message: "It was changed while it was copied.") }
            } catch is CancellationError {
                app.toasts.show(.info, "Stopped moving “\(item.name)”", "The original is still there.")
                return
            } catch {
                if error.isConnectionLost { origin.connection.isAlive() ? pane.onConnectionLost?() : origin.onConnectionLost?() }
                throw HopError.Local(message: "“\(item.name)” is still where it was. \(describe(error))")
            }
            do {
                if origin.isLocal { _ = try app.workspace.trash(item.path) } else { try await origin.connection.delete(entries: [item]) }
            } catch {
                throw HopError.Local(message: "“\(item.name)” was copied, but the original couldn’t be removed. \(describe(error))")
            }
            moved += 1
        }
    }
}
