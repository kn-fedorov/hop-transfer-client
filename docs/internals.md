# How Hop works inside

## Layout

```
crates/hop-core        the engine
  domain/              rules, values and ports; no disk, network or Keychain
  application/         use cases: commands, queries, and the transfer queue
  infrastructure/      the ports, implemented: SFTP, FTP/FTPS, WebDAV, S3, local
                       disk, Keychain, known_hosts, SSH keys, connection log
  interface/           UniFFI exports, and the one place that wires it all up
crates/hop-cli         `hop` command line client on the same engine
crates/uniffi-bindgen  generates the Swift bindings
apple/Sources/Hop      the SwiftUI macOS app
  Domain/              servers, rules, tags, paths, and the ports the app needs
  Application/         server list, transfers, tabs and panes, prompts
  Infrastructure/      the ports, implemented: engine, user defaults, Finder
  Features/            the views, by feature
  DesignSystem/        colours, controls, glyphs, formatting
  App/                 entry point, menus, and the wiring (`Composition.swift`)
scripts/build-macos.sh builds everything into build/Hop.app
```

Both halves follow Domain-Driven Design. Dependencies point inwards:
`application` knows only `domain`, and `infrastructure` implements the domain's
ports. `cargo test` fails if a layer reaches where it shouldn't
(`crates/hop-core/tests/layers.rs`).

Commands and queries are kept apart (CQS). A query never changes anything. A
command returns nothing, except the identity of what it made: a new folder's
path, a transfer's id, a new key. Transfer progress comes back as events.

### The passcode

- Only a salted PBKDF2 hash is kept, in the login Keychain, with the count of wrong
  tries. A try counts before it is checked, and the wait after too many also holds in a
  reopened Hop.
- Length, tries and wait are the one `RULES` value in `crates/hop-core/src/domain/passcode.rs`;
  the texts in the app follow it. The Auto-Lock times are in `apple/Sources/Hop/Domain/Passcode.swift`.
- A forgotten passcode means a reset (`application/reset.rs`): saved servers, their
  passwords, the keys Hop made or imported, its trusted servers and the passcode. Files
  and keys elsewhere, such as in `~/.ssh`, are never touched. The passcode goes last, so a
  reset that fails leaves Hop locked.
- It keeps people out of the app; it doesn't encrypt anything. Someone who can use your
  Mac account outside Hop can still reach your files and, with your login password,
  your Keychain.
- With `HOP_HOME` set, Keychain items get names of their own, apart from the real ones.

### Where data is kept

Everything Hop keeps for you is in one container, `~/Library/Application Support/Hop`,
open to your account only: `sites.json`, `known_hosts`, `keys/`, `tags.json`, `rules.json`,
`folders.json` and `opened.json`. As with other Mac apps:

- passwords and the passcode's hash are in the Keychain
- switches, numbers and window positions are in `~/Library/Preferences/app.hop.Hop.plist`,
  and never name a server or a file
- copies of server files you opened are in `Opened/` next to those files, readable by other
  apps, as they have to open them. Not in Caches, which macOS may empty
- files on their way between two servers are in `~/Library/Caches/Hop`, for a week at most

The container isn't encrypted yet (the disk is, with FileVault). It is made ready for it:
all its files are read and written in `crates/hop-core/src/infrastructure/container.rs`
only, which a test checks, so encryption with a key from the Keychain goes in there.
New data that names servers or files belongs in the container (`DataKind`).

### Files opened in other apps

`Application/OpenedFiles.swift` follows every copy Hop made to open a server file. Its list,
`opened.json`, has what the server's file looked like when it was opened or last uploaded, and
which version of the copy that was.

- File events for the whole `Opened` folder say when to look. A copy counts as saved when its
  size or date differs, so it doesn't matter whether an app writes to it or replaces it.
- An upload (`application/transfers/edited.rs`) compares the server's file with the one in the
  list first. If its size or date differs, it asks, whatever the setting for clashes says.
- A week after its last use a copy is removed, but only if the list shows that the server has
  that version and nothing else was saved in its folder. Without a list nothing is removed.
- An upload you stop, or a question answered with Don't upload, leaves that version on this
  Mac. Opening the file again opens that copy. The next save is uploaded as usual.
- A reset removes the copies without changes. Uninstalling removes all of them, and says so
  when some have changes.

### Moving on a server

`Connection.moveTo` and `rename` ask the server to move something at once, after a look at whether
the new place is free. Where `movesSlowly` says so (S3 folders, and S3 files over 64 MB), the app
uses `TransferQueue.moveItem` instead (`application/transfers/moving.rs`):

1. list every object, by its exact key, so that nothing hidden from the file list stays behind
2. stop if anything is at the new place that this move didn't put there
3. copy each object, over 64 MB in parts, as S3 copies at most 5 GB in one request
   Every copy starts out private, so Hop then gives it the original's access list and reads it back.
   If the list can't be read or set, `TransferObserver.onAccessLost` asks once for the whole move.
   Buckets and services without access lists have nothing to lose
4. list both places again: each original, as it is now, must have a copy of the same version and
   size. If something changed meanwhile, go back to 1
5. delete the originals

Stopping or losing the connection before step 5 leaves all originals. During step 5 all copies are
there. Trying again carries on in either case. After quitting Hop halfway, some of it may be in both
places.

### Uploading over a file on S3

A new version of an object is private, whatever the one before was. So `Tracker.send_over` first calls
`keepable_access`, which reads the access list and sets it to what it is already: that shows whether these
keys may do so while nothing has changed. If not, `onAccessLost` asks. The list then goes along with the
upload as headers, so that there is no moment without it, and is read back at the end. Files that
weren't in the folder's list are uploaded without a question: with keys that can't list a folder, Hop
doesn't know that it replaces something.

### Duplicating a folder

`TransferQueue.duplicate` (`application/transfers/duplicate.rs`) makes "site 2 (unfinished)" and
renames it to "site 2" when all of it is there. S3 can't rename, so its objects get their real names at
once. A copy that fails or is stopped is deleted by `clean_up` before the transfer ends; if that fails,
the message says what is left. `onSaved` tells the app the copy's name. `copyInto` is the same into
another folder, for pasting.

### Copy and paste

The list's table answers `copy:`, `paste:`, `moveItemsHere:` and `undo:` itself, so whatever else has the
keyboard, such as a text field, keeps its own. Files on this Mac go on the clipboard as file URLs. For
server files the clipboard gets a random mark, and `CopiedFiles` keeps what it stands for in memory.
`Pasting.swift` compares `Site.address` before it uses them.

Moving between two places (`moveAcross`) deletes originals, so it does so only when

1. the transfer ended with `whole`: nothing was left out or renamed because of a rule or a clash
2. `Connection.contents` finds everything in the copy, in the same sizes
3. the originals are listed the same as before the transfer

### Undo

`UndoHistory` keeps a tab's steps in memory, each with a `stat` of the item right after the change. The
engine compares that with what is there now, in `putBack` and `removeUntouched`
(`application/file_commands.rs`). A step whose `stat` failed can't be checked, so it isn't offered.
Servers have no way to check and rename in one go, so a change in the moment between the two isn't noticed.

### Moving from Drift

Hop was called Drift before. The first time it opens, it moves what Drift saved: the
folder, copies of opened files, settings, passwords and the passcode with its count of
wrong tries (`application/move_from_drift.rs`, called from `App/Main.swift` before anything
reads data). If Hop has data of its own, that wins and Drift's stays where it is.

- Keychain items and settings are copied and read back first. Then renaming the folder
  makes it all Hop's, and only after that are Drift's copies removed. A mark in the folder,
  `.moving-to-hop`, tells a later launch how far a move got.
- If Drift is open or a step fails, Hop says so and doesn't open. Drift's data is then
  still in use, and the next launch tries again.
- With `HOP_HOME` set nothing is moved. The `hop` command waits for the app to do it.
- A reset and Uninstall Hop also remove what is left of Drift's data.

### Removing Hop

macOS tells an app nothing when it is dragged to the Trash, so its data would stay. Use
Settings > Advanced > Uninstall Hop instead. It stops transfers, then removes:

- the servers, passwords, passcode and keys, as a reset does, and every other password
  item Hop has in the Keychain
- `~/Library/Application Support/Hop`, `~/Library/Caches/Hop`, the settings, saved
  window state, web caches and crash reports of `app.hop.Hop`, and the same of Drift
- the app itself (to the Trash), and, once it has quit, the few files macOS writes meanwhile

If any data can't be removed, the app stays, so it can be tried again. The places are listed
in `apple/Sources/Hop/Infrastructure/MacInstallation.swift`; add new ones there. It is
off while `HOP_HOME` is set. Finder tags you set, exported server lists and files you
downloaded are yours and stay. macOS keeps its own notes about permissions you gave.

Quitting removes the hidden `.hoppart` files of unfinished downloads and unfinished
multipart uploads on S3. Only a crash or a power cut can leave one of those behind.

## Design

Hop keeps tabs, favorite folders and saved servers in the sidebar. Favorites are kept with the order
of the sidebar (`ServerSidebarData`): a name, a path and the ID of a saved server, never a password.

Each pane has its own path and filter (⌘F). Press Escape in the filter to clear it.
Searching subfolders is one engine call (`application/search.rs`): the engine lists the folders, nearest
first, and asks the app which names match, so both ways of filtering agree. A pane runs one search at a
time, and its results replace the list until the filter is closed or another folder opened.

Upload and Download share the toolbar. Sync is off for now: `Feature.sync` brings it back. Click
Info or Transfers to show the side panel, and click the selected button again to hide it.

The browser uses Finder's file icons and macOS controls. Shared typography,
colours and dialog layouts live in `apple/Sources/Hop/DesignSystem/Theme.swift`.
`HOP_SNAPSHOTS=<folder> scripts/test-app.sh` saves a picture of every screen.

The Connect window's Test connection button signs in for real, opens the start folder
and hangs up (`Application/ConnectionTest.swift`). It saves nothing.

The app icon, Midnight, is a pale leaping kangaroo on a dark blue tile, the same in light and
dark. Its eye is a hole that shows the tile. `scripts/make-icon.swift` draws it from the
designed path; rerun it to regenerate `apple/Support/Hop`, `apple/Support/AppIcon.icns` and
`apple/Support/AppIcon-1024.png`.

Pictures of the main screens are in [`docs/screens`](screens).
