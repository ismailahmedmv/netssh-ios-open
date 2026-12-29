@preconcurrency import Citadel
import NIOCore
import NIOSSH

/// Settings › Keep Alive: asks the server for an answer every few seconds, so routers and servers don't drop an
/// idle connection, and notices when the server has stopped answering. Used only on the connection's event loop.
final class KeepAlive: @unchecked Sendable {
    /// The same limit as OpenSSH's ServerAliveCountMax.
    static let maxUnanswered = 3

    private let ssh: NIOSSHHandler
    private let channel: Channel
    private var loop: EventLoop { channel.eventLoop }
    private var unanswered = 0, everAnswered = false

    private init(_ ssh: NIOSSHHandler, _ channel: Channel) { self.ssh = ssh; self.channel = channel }

    /// Citadel has no keep-alive and doesn't show its connection, but every channel knows the one it runs on. So this
    /// prepares a channel, takes the connection from it, and gives up before anything is sent to the server.
    static func on(_ client: SSHClient) async throws -> KeepAlive {
        struct GotIt: Error {}
        let found = client.eventLoop.makePromise(of: KeepAlive.self)
        let nowhere = SSHChannelType.DirectTCPIP(targetHost: "", targetPort: 0, originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0))
        _ = try? await client.createDirectTCPIPChannel(using: nowhere) { channel in
            if let parent = channel.parent, let ssh = try? parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self) { found.succeed(KeepAlive(ssh, parent)) }
            return channel.eventLoop.makeFailedFuture(GotIt())
        }
        found.fail(ChannelError.ioOnClosedChannel)   // ignored when it was found
        return try await found.futureResult.get()
    }

    /// Returns when the server has stopped answering. `interval` is read before every wait, so a changed setting
    /// counts from the next one. 0 means off.
    func run(interval: @escaping @Sendable () async -> Duration) async throws {
        if await interval() > .zero { _ = try await ask() }   // so `answers` knows soon whether this server answers at all
        while true {
            let wait = await interval()
            try await Task.sleep(for: wait > .zero ? wait : .seconds(15))
            if wait > .zero, try await !ask() { return }
        }
    }

    /// Asks once and waits for the answer. True also for a server that never answered such a question, because then nothing can be said.
    func answers(within limit: TimeAmount) async -> Bool {
        let result = loop.makePromise(of: Bool.self)
        loop.execute { [self] in
            guard channel.isActive else { return result.succeed(false) }
            guard everAnswered else { return result.succeed(true) }
            question().whenComplete { [self] _ in result.succeed(channel.isActive) }   // it also ends when the connection does
            loop.scheduleTask(in: limit) { result.succeed(false) }                      // ignored after an answer
        }
        return (try? await result.futureResult.get()) ?? false
    }

    /// Sends one request. Returns false when the server has left too many without an answer.
    private func ask() async throws -> Bool {
        try await loop.submit { [self] in
            // A server that never answers these at all is only odd, not gone.
            if everAnswered, unanswered >= Self.maxUnanswered { return false }
            _ = question()
            return true
        }.get()
    }

    private func question() -> EventLoopFuture<GlobalRequest.TCPForwardingResponse?> {
        unanswered += 1
        let answer = loop.makePromise(of: GlobalRequest.TCPForwardingResponse?.self)
        answer.futureResult.whenComplete { [self] _ in unanswered = 0; everAnswered = true }
        // OpenSSH sends "keepalive@openssh.com", which the library can't. Cancelling a forward that doesn't exist
        // does the same job: every server must answer it, with "no", and it changes nothing.
        ssh.sendTCPForwardingRequest(.cancel(host: "keepalive", port: 0), promise: answer)
        return answer.futureResult
    }
}
