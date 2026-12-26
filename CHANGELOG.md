# Changelog

Each version here has a [release](https://github.com/kn-fedorov/hop-transfer-client/releases)
with the same number. New entries go under Unreleased.

## Unreleased

- Delete a server folder from its … menu in the sidebar. The servers in it stay in the list
- Show Connection Log is now ⌥⌘K. It shared ⌥⌘L with Transfers, so only one of them opened
- A new icon, Midnight: a pale kangaroo on dark blue, the same in light and dark
- Files you open from a server upload again each time you save them. Hop asks first if the file changed
  on the server, and keeps your copy if an upload fails. Settings > Transfers turns it off
- Move files and folders within a server: drag them onto a folder, or choose Move to… in the
  right-click or Server menu. Nothing is ever replaced
- Folders on S3 can be moved and renamed too. Hop copies everything first, checks the copies and only
  then deletes the originals, with progress in the transfer list. A public file stays public
- Duplicate copies folders with everything in them, on this Mac and on servers. A copy that is
  stopped or fails is deleted again
- Uploading over a file on S3, also by saving one you opened, keeps who can open it. If Hop can't
  keep that, it asks first
- Permissions of a folder can be applied to everything inside, with files set apart from folders
  and left as runnable as they are. It shows how far it is and can be stopped
- Permissions of files on FTP servers are shown, if the server tells them, and copies made there and
  files saved there keep them
- New File, next to New Folder, on this Mac and on servers. It never replaces a file
- Space opens and closes Quick Look, on this Mac and on servers, and it follows the selection. Hop asks
  before it downloads 20 MB or more for it
- Copy and paste files with ⌘C and ⌘V, between panes, tabs and servers, and with Finder. ⌥⌘V moves them
  instead, and removes the originals only once everything has arrived
- Undo with ⌘Z for renaming, moving, new folders and files, and moving to the Trash. Hop refuses, and says
  why, if something has changed since
- Favorite folders in the sidebar, on this Mac and on saved servers: drag a folder there, or choose Add to
  Favorites (⌃⌘T). Opening one connects first if needed. Removing one leaves the folder alone
- The filter can look in subfolders too, on this Mac and on servers (⌥⌘F). Results show up with their folder
  as they are found, and Hop says so if it couldn't look everywhere
- Copying two files with the same name into one folder at once is refused, as one would replace the other

## 0.1.0

The first public version.

- SFTP, FTP and FTPS, WebDAV, Amazon S3 and S3-compatible storage
- Tabs with two panes, and drag and drop between them and Finder
- Transfers that pause, resume, retry and carry on after a lost connection
- Passwords in the macOS Keychain, and an optional passcode with Touch ID
- The `hop` command line client, built from source for now
