# Copy of swift-nio-ssh for NET SSH

The SSH library under Citadel, copied into the app because the original can crash the app while it connects.

- **Copied from:** https://github.com/Wellz26/swift-nio-ssh, tag `0.3.7`, commit `d88989f3d3bb1dfb2a38ce4af598afbf7fc3095c`. That is a fork of Apple's https://github.com/apple/swift-nio-ssh with the additions Citadel needs.
- **License:** Apache 2.0, see `LICENSE.txt`. Copyright Apple Inc. and the SwiftNIO project authors. The original has no NOTICE file.
- **Copied:** `LICENSE.txt`, `Package.swift` and `Sources/NIOSSH`.

## What was changed

1. `Sources/NIOSSH/ByteBuffer+SSH.swift`, `writeCompositeSSHString`: one line. `moveWriterIndex(forwardBy: 4)` became `writeInteger(UInt32(0))`, as in Apple's version. The old line doesn't make the buffer bigger, so the app crashed when fewer than 4 bytes were free. While connecting, that depends on the length of the server's version text and algorithm list.
2. `Package.swift`: the examples, tests and documentation plugin were removed. The app doesn't use them.

`SSHPacketSerializer.swift` and `AESGCM.swift` also move the writer without making room, but can't run out in this app. They write into a buffer of at least 1024 bytes that is emptied before every write (`NIOSSHHandler.writeMessage`). A client puts two messages in one write only while exchanging keys, and the first of them is about 380 bytes.

To see every change, compare this folder with that commit. `python3 ConnectionTests/test.py` tests the fix.

## How the app uses it

Keep the folder name `swift-nio-ssh`. Citadel asks for a package with that name, and Xcode and SwiftPM use a local package with the same name instead of downloading it. Nothing else has to be set up.

## When Citadel is upgraded

Check which versions of swift-nio-ssh the new Citadel accepts (its `Package.swift`). If the fork has the fix by then, delete this folder and use the fork again. Otherwise copy the newer version here and make the change again.
