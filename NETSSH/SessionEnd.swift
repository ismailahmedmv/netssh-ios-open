import Citadel
import Foundation
import NIOCore

/// Why a terminal isn't connected, in words for the user.
struct SessionEnd: Equatable {
    /// failed: it never connected. lost: the connection broke. ended: the shell ended on its own, for example with "exit".
    enum Kind { case failed, lost, ended }
    let kind: Kind, message: String

    var title: String {
        switch kind { case .failed: "Couldn't connect"; case .lost: "Connection lost"; case .ended: "Session ended" }
    }
    var again: String { kind == .failed ? "Try Again" : "Reconnect" }

    static func failed(_ error: Error) -> SessionEnd { SessionEnd(kind: .failed, message: SSHError.friendly(error)) }

    /// After a session that was connected. `ended`: the shell ended on its own, for example with "exit". `silent`: Keep Alive gave up on the server.
    /// `up`: the connection still works.
    static func after(_ seconds: TimeInterval, ended: Bool, silent: Bool, up: Bool, error: Error?) -> SessionEnd {
        let time = duration(seconds)
        if ended { return SessionEnd(kind: .ended, message: "You were connected for \(time).") }
        if silent { return SessionEnd(kind: .lost, message: "The server stopped answering after \(time).") }
        if up, let error { return failed(error) }   // the server doesn't give a shell
        return SessionEnd(kind: .lost, message: "The connection was closed after \(time).")
    }

    /// "less than a minute", "14 minutes", "2 hours"
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "less than a minute" }
        let (n, unit) = minutes < 60 ? (minutes, "minute") : minutes < 48 * 60 ? (minutes / 60, "hour") : (minutes / 60 / 24, "day")
        return "\(n) \(unit)\(n == 1 ? "" : "s")"
    }
}

extension TTYOutput {
    /// Hands out what the shell prints. Returns when the shell has ended, and throws when the connection broke before that.
    func untilShellEnds(_ show: (ByteBuffer) async -> Void) async throws {
        do {
            for try await chunk in self { switch chunk { case .stdout(let b), .stderr(let b): await show(b) } }
        } catch is SSHClient.CommandFailed {}   // "exit" after a command that failed
    }
}
