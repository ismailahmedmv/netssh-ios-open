import Foundation

// The same as in NETSSH/Store.swift, which can't be used here because it needs UIKit.
enum ForwardKind: String, Codable, CaseIterable { case local = "Local", remote = "Remote", dynamic = "Dynamic" }

struct PortForward: Codable, Identifiable, Hashable {
    var id = UUID()
    var label: String = ""
    var kind: ForwardKind = .local
    var hostID: UUID?
    var bindAddress: String = "127.0.0.1"
    var localPort: Int = 8080
    var destination: String = "127.0.0.1"
    var destinationPort: Int = 80
    var enabled: Bool?
}

/// The fields that signing in uses.
struct Host: Identifiable {
    var id = UUID()
    var label = ""
    var hostname = "127.0.0.1"
    var port = 22
    var username = ""
    var jumpHostID: UUID?
    var title: String { label.isEmpty ? hostname : label }
}
