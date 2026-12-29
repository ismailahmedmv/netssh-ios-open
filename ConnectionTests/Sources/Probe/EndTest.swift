import Citadel
import Foundation
import NIOCore
import NIOSSH

/// Opens a shell as TerminalSession does, types one line, and prints how the session ended: "title|message".
func endTest(_ client: SSHClient, keepAlive seconds: Int, type line: String) async {
    let started = Date(), state = Silent()
    let keepAlive = Task {
        let k = try await KeepAlive.on(client)
        try await k.run { .seconds(seconds) }
        state.silent = true
        try? await client.close()
    }
    let pty = SSHChannelRequestEvent.PseudoTerminalRequest(wantReply: true, term: "xterm", terminalCharacterWidth: 80, terminalRowHeight: 24, terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: .init([:]))
    var failure: Error?
    do {
        try await client.withPTY(pty) { inbound, outbound in
            try await outbound.write(ByteBuffer(string: line + "\n"))
            print("typed")
            try await inbound.untilShellEnds { _ in }
            state.ended = true
        }
    } catch { failure = error }
    let end = SessionEnd.after(Date().timeIntervalSince(started), ended: state.ended, silent: state.silent, up: client.isConnected, error: failure)
    print("\(end.title)|\(end.message)")
    keepAlive.cancel()
    try? await client.close()
}
private final class Silent: @unchecked Sendable { var silent = false, ended = false }
