<p align="center">
  <img src="apple/Support/AppIcon-1024.png" width="128" alt="Hop's icon, a pale leaping kangaroo on midnight blue">
</p>

<h1 align="center">Hop</h1>

<p align="center">Free, open-source file transfer for Mac over SFTP, FTP, WebDAV and S3.</p>

<p align="center">
  <a href="https://github.com/kn-fedorov/hop-transfer-client/releases/latest"><img src="https://img.shields.io/github/v/release/kn-fedorov/hop-transfer-client?label=release" alt="Latest release"></a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screens/main-dark.png">
  <img src="docs/screens/main-light.png" alt="Hop's main window: favorite folders and servers in the sidebar, files on this Mac in the middle, files on the server on the right">
</picture>

Hop shows your Mac on one side and your server on the other, and moves files between them.
The app is SwiftUI, and the engine underneath is Rust.

It is at version 0.2, so expect some rough edges, and keep a backup of what matters.

## Download

Get the zip from the [latest release](https://github.com/kn-fedorov/hop-transfer-client/releases/latest),
unzip it and move Hop to Applications. You need a Mac with Apple silicon and macOS 14.4 or later.

Hop isn't notarized by Apple yet, so macOS blocks the first launch. Try to open it once, then
go to System Settings > Privacy & Security and click Open Anyway.

To check the download first, compare this with the SHA-256 in the release notes:

```bash
shasum -a 256 ~/Downloads/Hop-*-arm64.zip
```

The notes also list the app's own checksum, which Hop shows in Hop > About Hop. Rather build
it yourself? [That takes one command](#build).

Older versions are on the [releases page](https://github.com/kn-fedorov/hop-transfer-client/releases),
and [CHANGELOG.md](CHANGELOG.md) says what changed in each.

## What you get

- SFTP, FTP and FTPS, WebDAV, Amazon S3 and S3-compatible storage
- Tabs with two panes, and drag and drop between them and Finder
- Open a server file in any app, and each save goes back to the server
- Copy, paste, move and duplicate files and folders, also within a server, and undo with ⌘Z
- Quick Look with Space, favorite folders in the sidebar, and a search through subfolders
- Permissions for a file, or for everything inside a folder
- Transfers you can pause, resume and retry, which carry on by themselves after a lost
  connection or a sleeping Mac
- Many files at once, so folders full of small ones don't crawl
- Passwords in the macOS Keychain, and an optional passcode with Touch ID
- Host keys and certificates that are really checked. A changed host key is refused
- A `hop` command line client on the same engine

The [full feature list](docs/features.md) has the details, and there are
[more pictures](docs/screens).

## Build

Needs a Mac with Apple silicon, Rust (rustup) and the Xcode command line tools (macOS 14.4+).

```bash
scripts/build-macos.sh            # release build -> build/Hop.app
scripts/build-macos.sh debug      # faster debug build
open build/Hop.app
```

The app is a single self-contained binary (the Rust engine is linked
statically) and is signed ad hoc. To distribute it, sign with a Developer ID
identity: `HOP_SIGN_IDENTITY="Developer ID Application: …" scripts/build-macos.sh`,
then notarize.

## Command line

```bash
cargo build --release -p hop-cli
HOP_PASSWORD=… target/release/hop ls  sftp://user@host/path
HOP_KEY=~/.ssh/id_ed25519 target/release/hop get sftp://user@host/dir ./local
target/release/hop put ./site ftps://user@host/var/www
HOP_PASSWORD=… target/release/hop ls  davs://user@host/remote.php/dav
HOP_PASSWORD=<secret key> HOP_REGION=eu-west-1 target/release/hop ls s3://ACCESSKEY@/bucket
```

`HOP_HOME=/some/dir` points the engine at a different settings folder
(handy for tests).

## Next

- Google Drive, Dropbox and other cloud storage
- Universal (arm64 + x86_64) build, notarized releases
- Windows and Linux front ends on the same engine

## Contributing

Bug reports, ideas and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) covers
setup and tests, and [docs/internals.md](docs/internals.md) explains the code. Found a
security problem? Please [report it privately](SECURITY.md).

## Support

Hop is free, and nothing is locked behind paying. If it saves you some time and you feel
like buying me a coffee, you can [sponsor it on GitHub](https://github.com/sponsors/kn-fedorov).
If not, no worries. A star or a good bug report helps too.

## License

[MIT](LICENSE)
