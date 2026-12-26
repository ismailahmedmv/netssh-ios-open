@preconcurrency import Citadel
import NIOCore
import NIOSSH

/// Settings › Keep Alive: asks the server for an answer every few seconds, so routers and servers don't drop an
/// idle connection, and notices when the server has stopped answering.
enum KeepAlive {
    /// The same limit as OpenSSH's ServerAliveCountMax.
    static let maxUnanswered = 3

    /// Returns when the server has stopped answering. `interval` is read before every wait, so a changed setting
    /// counts from the next one. 0 means off.
    static func run(_ client: SSHClient, interval: @escaping @Sendable () async -> Duration) async throws {
        let line = try await Line.under(client)
        while true {
            let wait = await interval()
            try await Task.sleep(for: wait > .zero ? wait : .seconds(15))
            if wait > .zero, try await !line.ask() { return }
        }
    }

    /// The SSH connection underneath a client. Used only on its event loop.
    private final class Line: @unchecked Sendable {
        private let ssh: NIOSSHHandler
        private let loop: EventLoop
        private var unanswered = 0, everAnswered = false

        private init(_ ssh: NIOSSHHandler, _ loop: EventLoop) { self.ssh = ssh; self.loop = loop }

        /// Citadel has no keep-alive and doesn't show its connection, but every channel knows the one it runs on. So this
        /// prepares a channel, takes the connection from it, and gives up before anything is sent to the server.
        static func under(_ client: SSHClient) async throws -> Line {
            struct GotIt: Error {}
            let found = client.eventLoop.makePromise(of: Line.self)
            let nowhere = SSHChannelType.DirectTCPIP(targetHost: "", targetPort: 0, originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0))
            _ = try? await client.createDirectTCPIPChannel(using: nowhere) { channel in
                if let ssh = try? channel.parent?.pipeline.syncOperations.handler(type: NIOSSHHandler.self) { found.succeed(Line(ssh, channel.eventLoop)) }
                return channel.eventLoop.makeFailedFuture(GotIt())
            }
            found.fail(ChannelError.ioOnClosedChannel)   // ignored when it was found
            return try await found.futureResult.get()
        }

        /// Sends one request. Returns false when the server has left too many without an answer.
        func ask() async throws -> Bool {
            try await loop.submit { [self] in
                // A server that never answers these at all is only odd, not gone.
                if everAnswered, unanswered >= maxUnanswered { return false }
                unanswered += 1
                let answer = loop.makePromise(of: GlobalRequest.TCPForwardingResponse?.self)
                answer.futureResult.whenComplete { [self] _ in unanswered = 0; everAnswered = true }
                // OpenSSH sends "keepalive@openssh.com", which the library can't. Cancelling a forward that doesn't exist
                // does the same job: every server must answer it, with "no", and it changes nothing.
                ssh.sendTCPForwardingRequest(.cancel(host: "keepalive", port: 0), promise: answer)
                return true
            }.get()
        }
    }
}
