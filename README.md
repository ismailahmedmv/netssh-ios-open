# NET SSH for iPhone, iPad and Mac

An SSH terminal and SFTP client for iOS 17 and later and for the Mac (Mac Catalyst), written in SwiftUI.

- Terminal with themes, snippets and several sessions at once
- Password and key sign-in, key generation and import
- SFTP file browser, port forwarding and jump hosts
- Hosts stay on the device, with passwords and keys in the Keychain
- Optional end-to-end encrypted sync

## Build

Open `NETSSH.xcodeproj` in Xcode 27 or later and run the `NETSSH` scheme on a simulator. Xcode fetches the packages.
To run on your own device, choose your own team and bundle identifier.

`project.yml` is the source of the Xcode project. After changing it, or after adding or removing files, run
[`xcodegen generate`](https://github.com/yonaskolb/XcodeGen).

## License

NET SSH is released under the [MIT License](LICENSE). The libraries it uses keep their own licenses, listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
