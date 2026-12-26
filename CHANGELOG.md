# Changelog

Each version here has a [release](https://github.com/coralroad/hop/releases)
with the same number. New entries go under Unreleased.

## Unreleased

- Hop's code and downloads are now at [coralroad/hop](https://github.com/coralroad/hop). Old links still lead there

## 0.2.0

New:

- Files you open from a server upload again each time you save them. Hop asks first if the file
  changed on the server, and keeps your copy if an upload fails. Settings > Transfers turns it off
- Copy and paste files with ⌘C and ⌘V, between panes, tabs and servers, and from Finder. ⌥⌘V moves
  them instead, and removes the originals only once everything has arrived
- Undo with ⌘Z for renaming, moving, new folders and files, and moving to the Trash. Hop refuses, and
  says why, if something has changed since
- Move files and folders within a server: drag them onto a folder, or choose Move to… in the
  right-click or Server menu. Nothing is ever replaced
- Move and rename folders on S3. Hop copies everything first, checks the copies and only then deletes
  the originals, with progress in the transfer list
- Duplicate folders with everything in them, on this Mac and on servers. A copy that is stopped or
  fails is deleted again
- New File, next to New Folder, on this Mac and on servers. It never replaces a file
- Quick Look with Space, on this Mac and on servers. It follows the selection, and Hop asks before it
  downloads 20 MB or more
- Favorite folders in the sidebar, on this Mac and on saved servers: drag a folder there, or choose
  Add to Favorites (⌃⌘T). Opening one connects first if needed
- Search subfolders from the filter, on this Mac and on servers (⌥⌘F). Results show up as they are
  found, each with its folder
- Change the permissions of everything inside a folder, on this Mac and over SFTP and FTP, with files
  set apart from folders. Files stay as runnable as they are, unless you change that
- Delete a server folder from its … menu in the sidebar. The servers in it stay in the list
- A new icon, Midnight: a pale kangaroo on dark blue, the same in light and dark

Changed and fixed:

- Files on S3 keep who can open them when they are moved, renamed or replaced by an upload. Before, a
  public file became private. If Hop can't keep that, it asks first
- Permissions of files on FTP servers are shown, if the server tells them, and kept when you duplicate
  or save a file there
- Copying two files with the same name into one folder at once is refused, as one would replace the other
- Show Connection Log is now ⌥⌘K. It shared ⌥⌘L with Transfers, so only one of them opened

Good to know:

- What you delete or replace on a server is gone: Undo can't bring it back. It can't take back moves
  and renames on S3 or moves to another disk either
- Files on a server can't be pasted in Finder. Drag them there instead
- Quick Look can't show folders on a server
- A search on a server stops after 10,000 folders, and shows up to 5,000 results. Hop says so when that
  happens
- Some FTP servers don't say what is a link or tell permissions, so Hop can't leave links alone or keep
  permissions there
- Tested on servers made for testing, not yet with every hosting service. Keep a backup of what matters
- For Macs with Apple silicon only, and not notarized by Apple yet

## 0.1.0

The first public version.

- SFTP, FTP and FTPS, WebDAV, Amazon S3 and S3-compatible storage
- Tabs with two panes, and drag and drop between them and Finder
- Transfers that pause, resume, retry and carry on after a lost connection
- Passwords in the macOS Keychain, and an optional passcode with Touch ID
- The `hop` command line client, built from source for now
