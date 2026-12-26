// swift-tools-version:5.9
import PackageDescription

// Runs the app's connection code (no UIKit) on a Mac or Linux against a real SSH server. Start it with test.py.
// The files under Sources/Probe/App are links to the app's own files. Keep the versions the same as the app's Package.resolved.
let package = Package(
    name: "ConnectionTests",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/Citadel", exact: "0.12.1"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.3"),
        .package(path: "../Packages/swift-nio-ssh"),
    ],
    targets: [
        .executableTarget(name: "Probe", dependencies: [
            "Citadel",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
        ]),
    ]
)
