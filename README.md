# NET SSH for iPhone, iPad and Mac

An SSH terminal and SFTP client for iOS 17 and later and for the Mac (Mac Catalyst), written in SwiftUI.

- Terminal with themes, snippets and several sessions at once
- Password and key sign-in, key generation and import
- SFTP file browser, port forwarding and jump hosts
- Hosts stay on the device, with passwords and keys in the Keychain
- Optional end-to-end encrypted sync through your own iCloud or Google Drive ([format](docs/sync-v2-format.md))
- Optional installer for AI coding tools on your servers

## Build

Open `NETSSH.xcodeproj` in Xcode 27 or later and run the `NETSSH` scheme on a simulator. Xcode fetches the packages.
To run on your own device, choose your own team and bundle identifier. iCloud and Google Drive sync then need your own
iCloud container and Google OAuth client.

`python3 ConnectionTests/test.py` tests the connection code against a local OpenSSH server.

`project.yml` is the source of the Xcode project. After changing it, or after adding or removing files, run
[`xcodegen generate`](https://github.com/yonaskolb/XcodeGen).

## Crash reports

Without a key, the app never sends a crash report and Settings doesn't show the switch. To get reports from your own builds
in your own [Sentry](https://sentry.io) project, make `Support/SentryKey.xcconfig` as explained in
[Support/Sentry.xcconfig](Support/Sentry.xcconfig), or pass `SENTRY_DSN='https://...'` to `xcodebuild`.

## License

NET SSH is released under the [MIT License](LICENSE). The libraries it uses keep their own licenses, listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
