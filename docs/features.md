# What Hop does

- **SFTP** (pure Rust SSH via `russh`, with Hop's own pipelined SFTP v3 client)
  - password, keyboard-interactive, private key (with passphrase), ssh-agent
  - host keys checked against Hop's `known_hosts` and `~/.ssh/known_hosts`;
    new keys need your OK; a **changed key is refused** with no override prompt
- **FTP / FTPS** (explicit and implicit TLS) via `suppaftp` + `rustls`
  - certificates verified by the macOS trust store, post-quantum key exchange
- **WebDAV** over HTTPS (or plain HTTP with a warning), Basic auth, redirects
  never followed so the password can't leak to another host
- **Amazon S3** and S3-compatible storage (AWS Signature V4, multipart uploads
  from 32 MiB, any endpoint and region)
- Pause, resume and retry for transfers. After a lost connection a transfer
  carries on by itself, partway through a large file if need be, and starts that
  file over if it changed in the meantime. WebDAV uploads restart the current
  file, because WebDAV has no standard way to send part of one
- Lost connections are noticed and reconnected automatically. Without a network,
  or after the Mac slept, transfers wait and go on as soon as it is back
- Faults stay small: a busy server is tried again, a silent one is given up on, a
  file that can't be copied doesn't stop the rest of its folder (the failure says
  how many), and a sync deletes nothing unless every copy made it
- Many small files are fast: one SFTP, WebDAV or S3 connection carries up to 16
  files at once, FTP uses up to four connections, and large S3 uploads send six
  parts at a time. Paused and speed-limited transfers hold no threads
- A connection log (Server > Show Connection Log, ⌥⌘K) kept in memory only,
  never with passwords or file contents
- Security: there is no "accept any certificate" switch
  - downloads get the macOS quarantine mark, so Gatekeeper checks programs
  - FTP data only comes from the server itself, whatever address it names
  - listings have size limits, so a hostile server can't fill the memory
  - Hop's own files and copies of opened files are readable only by you
  - plain FTP is allowed but flagged as unencrypted in the UI
- Tabs, each with two panes (this Mac on the left, the server on the right):
  browse, sort, filter, show hidden files, new folder, new file, rename,
  batch rename (replace text, add text, number), delete (local deletes go to the Trash;
  server deletes ask first unless you turn that off). A new file is empty, and never
  replaces one that is there
- The filter (⌘F) looks in the open folder. Choose Subfolders too, or press ⌥⌘F, to search
  every folder inside it by name
  - Results show up as they are found, each with its folder. Open, preview, download or change
    them as in any list, or choose Show in Its Folder in the right-click menu
  - Stop ends the search and keeps what was found. ⌘R searches again
  - Links are found but not followed. Some FTP servers don't say what is a link, so Hop can't tell there
  - On a server Hop reads at most 3 folders at once and 10,000 in all, on this Mac 200,000, and shows up
    to 5,000 results. It says so when it stops there, or when a folder couldn't be read
  - Folders and files that start with a dot are left out while hidden files are hidden
- Duplicate files and folders, on this Mac and on servers. Folders and files from 16 MB show in the
  transfer list, where they can be stopped
  - A folder's copy is called "site 2 (unfinished)" until all of it is there, and is deleted if it
    fails or is stopped. S3 can't rename, so there it has its real name from the start
  - On this Mac and S3 nothing travels: other servers send each file down and up again
  - Links are copied as links on this Mac and over SFTP. FTP can't, so there Hop refuses a folder
    with a link to a folder, if the server says that it is one
- A side panel with transfers in progress and recent ones, or details of the
  selection (kind, where, size, date, tags and permissions, which you can change with
  checkboxes or as a number such as 644)
- Permissions… in the right-click menu can also change everything inside a folder, on this Mac and
  over SFTP and FTP. Folders and files each get their own
  - Who can run a file stays as it is, unless you change Run for files. An FTP server that doesn't
    tell permissions leaves Hop nothing to keep, so those files count as failed until you choose Run
  - Links are left alone, if the server says that they are links
  - Hop shows how far it is. Stop ends it and says how many items were changed. It goes on after a
    failure and says how many items it couldn't change
- Quick locations above a pane that shows this Mac: your user folder, Downloads and Desktop
- Transfers: upload and download files or whole folders, by drag and drop or the
  toolbar; several run at once (each on its own connection or more), with progress,
  speed and stop. Downloads are written to a hidden `.hoppart` file and only
  moved into place when complete
- Drag files between the two sides, onto a folder in either list, and to and from
  Finder. Within this Mac a drag moves files (hold ⌥ to copy) and never replaces any
- Copy files with ⌘C and paste them with ⌘V into the folder a pane shows: within a pane, between
  panes, tabs and servers, and from Finder. ⌥⌘V (Edit > Move Items Here) moves them instead
  - Between this Mac and a server they are uploads and downloads, with the same questions about
    files that are there already. Within this Mac or one server nothing is replaced: where the
    originals are, or on a server where the name is taken, the copy is called "site 2"
  - Files copied on this Mac can be pasted in Finder. Files on a server can't, as Finder only takes
    files that are on this Mac: drag them there instead
  - The clipboard never holds a server's address or password, or the names of its files. Hop pastes
    them only while the same server is connected as the same user
  - Between this Mac and a server, or two servers, ⌥⌘V removes the originals only after it has
    compared everything with the copies. If anything was left out, renamed, changed or is a link, they
    stay. Originals on this Mac go to the Trash; those on a server are deleted for good
- Undo with ⌘Z: rename, move within this Mac or one server, new folder, new file, and move to the
  Trash. The Edit menu says which, such as Undo Rename. Each tab keeps its last 50 steps until it closes
  - Hop first checks that the item is as it left it and that its old place is free, and otherwise
    says why it won't. A new folder or file is only removed while it is empty
  - Not for anything deleted on a server or replaced, for moves to another disk, or for what a server
    can only move by copying, such as everything on S3. After those, ⌘Z doesn't reach back to older steps
- Move files and folders within a server: drag them onto a folder, or choose Move to… in the
  right-click or Server menu. Nothing is replaced, and a drag with ⌥ does nothing
  - S3 can't move folders or rename them, so Hop copies every object, checks the copies and
    only then deletes the originals. That shows in the transfer list, and can be stopped and
    tried again. Copies keep their type, metadata, tags and access list (ACL). If Hop can't
    read or set an access list, it asks before going on
- Space opens and closes Quick Look on both sides, and moving the selection updates it
  - a server file is downloaded to a private, read-only copy first. It is never uploaded, and is
    deleted a minute after Quick Look closes, or at once when Hop locks or quits
  - Hop asks before downloading 20 MB or more, and shows the first 20 of the selected files
  - folders on a server can't be shown
- Open a server file in any app, and each save goes back to where it came from, with the
  file's permissions kept and a notice when it is done. Works after closing the tab too
  - if the file changed on the server since you opened it, Hop asks before replacing it
  - S3 makes every upload private, so Hop gives the new version the access list of the one it
    replaces, here and in every other upload. If it can't, it asks before uploading
  - if an upload fails, your copy stays on this Mac and the notice offers Try again. Edits
    that didn't make it before Hop quit go up the next time it opens
  - Settings > Transfers > Upload changes when you save turns it off
- A Transfers window (⌥⌘L) with totals, speed, time left and Active /
  Finished / Failed lists
- Click a saved or pinned server to open it or switch to its tab. ⌘-click
  opens another session. Right-click to edit the saved connection.
- Drag tabs to reorder, double-click to rename, and hover to see both paths.
  Use ⌘1–9 to switch, ⌘W to close and ⌘E to disconnect without closing.
  Transfers continue independently when you close a tab.
- In Settings → General, enable Restore tabs on launch to reopen the main
  window’s tab order, names and folders after unlocking. Previously connected
  saved servers reconnect when credentials are available. Other saved servers
  wait for Reconnect. Unsaved connections are excluded.
- In Connect (⌘K), choose a folder under Save in, then use Save Server or
  Save Changes (⌘S) to save without connecting. Untick "Save when connecting"
  to connect without saving.
- Hover over Servers and use + to create a server or folder. Click the heading
  to collapse or expand the list. Use the … menu on a folder to rename it,
  add a server or delete it. Deleting a folder keeps its servers in the list.
  Each server shows its protocol. Hover over a server to pin or unpin it
  without changing its folder.
- Favorite folders at the top of the sidebar, on this Mac and on saved servers. Drag folders there from
  either pane or from Finder, or choose Add to Favorites in the right-click or Go menu (⌃⌘T)
  - Click one to open it, ⌘-click for a new tab. Hop connects to its server first if needed, and says
    so if the folder is no longer there
  - Drag them to reorder. Rename… changes only the name in the sidebar, and Remove from Favorites
    leaves the folder alone. Deleting a saved server takes its favorites along
- Drag rows in either sidebar to reorder servers or entire folders. A line
  shows the insertion point. Drop a server on the middle of a folder to put
  it inside. Drag it to the edge of a folder heading to move it back out.
  Pinned shortcuts keep their own order. Hop saves both orders automatically.
- Keyboard first:
  - Files: ⌘C copy, ⌘V paste, ⌥⌘V move here, ⌘Z undo, ⌘⌫ delete, ⇧⌘N new folder, Space Quick Look,
    ⌘I info, ⌘U upload, ⌘D download
  - Getting around: ⌘[ back, ⌘] forward, ⌘↑ up, ⇧⌘G type a path, ⌘F filter, ⌥⌘F search subfolders,
    ⌃⌘T add to favorites, ⌘R refresh
  - Tabs and windows: ⌘T new tab, ⌘1–9 switch, ⌘W close, ⌘K connect, ⌘E disconnect,
    ⌥⌘L transfers, ⌥⌘K connection log
- Settings: appearance, hidden files, delete confirmation, what double-click
  does, transfers at once, notifications, export and import of servers
- Asks before quitting while transfers are running
- Checks for Full Disk Access when it opens, and offers to open System Settings if it is
  missing. Settings → Advanced → Reset warnings brings the question back
- A passcode (Settings > Passcode, off at first): Hop then locks when it opens, after
  the Mac went unused for a while, and with ⌘L. While locked, every window shows only
  the lock, transfers go on, and notifications name no files or servers
- Saved sites in `~/Library/Application Support/Hop/sites.json` (no secrets);
  passwords and passphrases in the macOS Keychain
