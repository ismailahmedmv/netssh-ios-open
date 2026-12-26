import Foundation
@preconcurrency import Citadel
import NIOCore
import NIOPosix
import NIOSSH

/// One Port Forwarding rule running over an open SSH connection. A session starts its host's rules when it
/// connects and stops them when it closes (see TerminalSession). No UIKit here, so ConnectionTests can run
/// this file against a real SSH server.
actor RunningForward {
    let rule: PortForward
    private let client: SSHClient
    private var listener: Channel?            // Local and Dynamic: the port open on this device
    private var remote: Task<Void, Never>?    // Remote: keeps the port open on the server until cancelled
    private var stopped = false

    private init(_ rule: PortForward, _ client: SSHClient) { self.rule = rule; self.client = client }

    static func start(_ rule: PortForward, over client: SSHClient) async throws -> RunningForward {
        let ports = rule.kind == .dynamic ? [rule.localPort] : [rule.localPort, rule.destinationPort]
        guard ports.allSatisfy((1...65535).contains) else { throw ForwardError("Ports must be between 1 and 65535.") }
        if rule.kind != .dynamic, rule.target.isEmpty { throw ForwardError("The rule has no destination address.") }
        let f = RunningForward(rule, client)
        if rule.kind == .remote { try await f.openOnServer() } else { try await f.listen() }
        return f
    }

    func stop() async {
        stopped = true
        remote?.cancel()
        try? await listener?.close().get()
    }

    /// iOS can take the open port away while the app is suspended, so it is opened again when the app comes back.
    func reopen() async throws {
        guard let listener else { return }
        try? await listener.close().get()
        if !stopped { try await listen() }
        if stopped { await stop() }   // stopped while the port was being opened again
    }

    // MARK: Local and Dynamic: a port on this device

    private func listen() async throws {
        let rule = rule, client = client
        do {
            listener = try await ServerBootstrap(group: client.eventLoop)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .childChannelInitializer { local in
                    if rule.kind == .dynamic { return local.pipeline.addHandler(SOCKS5Server(client: client)) }
                    // An error here closes `local`, so the app that connected sees that the destination can't be reached.
                    return client.openTunnel(to: rule.target, rule.destinationPort, for: local).flatMap { joint in
                        local.pipeline.addHandler(joint).flatMapErrorThrowing { joint.abandon(); throw $0 }
                    }
                }
                .bind(host: rule.listenAddress, port: rule.localPort).get()
        } catch { throw ForwardError.friendly(error, rule) }
    }

    // MARK: Remote: a port on the server

    private func openOnServer() async throws {
        let rule = rule, client = client
        let opened = client.eventLoop.makePromise(of: Void.self)
        let task = Task {
            do {
                // Returns only when the task is cancelled, which also closes the port on the server.
                try await client.withRemotePortForward(host: rule.listenAddress, port: rule.localPort, onOpen: { _ in opened.succeed(()) }) { incoming, _ in
                    // autoRead waits until the two ends are joined, so a service that speaks first loses nothing.
                    ClientBootstrap(group: incoming.eventLoop)
                        .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                        .channelOption(ChannelOptions.autoRead, value: false)
                        .connect(host: rule.target, port: rule.destinationPort)
                        .flatMap { service in
                            let (a, b) = Joint.pair()
                            return incoming.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                                .flatMap { incoming.pipeline.addHandlers([SSHDataCodec(), a]) }
                                .flatMap { service.pipeline.addHandler(b) }
                                .flatMap { service.setOption(ChannelOptions.autoRead, value: true) }
                                .flatMapError { service.close(promise: nil); return incoming.eventLoop.makeFailedFuture($0) }
                        }
                }
            } catch { opened.fail(error) }   // ignored when the port was open already
        }
        client.eventLoop.scheduleTask(in: .seconds(10)) { opened.fail(ForwardError("The server did not answer.")) }
        do { try await opened.futureResult.get() } catch { task.cancel(); throw ForwardError.friendly(error, rule) }
        remote = task
    }
}

struct ForwardError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }

    static func friendly(_ error: Error, _ rule: PortForward) -> ForwardError {
        if let e = error as? ForwardError { return e }
        if rule.kind == .remote { return ForwardError("The server refused to open port \(rule.localPort). It may be in use, or the server may not allow it.") }
        switch (error as? IOError)?.errnoCode {
        case EADDRINUSE: return ForwardError("Port \(rule.localPort) is already in use on this device.")
        case EACCES, EPERM: return ForwardError("Port \(rule.localPort) isn't allowed on this device. Use 1024 or higher.")
        case EADDRNOTAVAIL: return ForwardError("\(rule.listenAddress) isn't an address of this device.")
        default: return ForwardError("Could not open port \(rule.localPort): \(error.localizedDescription)")
        }
    }
}

extension PortForward {
    var target: String { destination.trimmingCharacters(in: .whitespaces) }

    /// Where the port is opened: on this device, or on the server for a Remote rule. An empty address never means "everyone".
    var listenAddress: String {
        let a = bindAddress.trimmingCharacters(in: .whitespaces)
        if kind == .remote { return a.isEmpty ? "localhost" : a == "*" ? "" : a }   // "" is "all addresses" in the SSH protocol
        return a.isEmpty || a == "localhost" ? "127.0.0.1" : a == "*" ? "0.0.0.0" : a
    }

    /// Whether other devices can use the port too. There is no sign-in on it.
    var isShared: Bool { let a = listenAddress; return !(a.hasPrefix("127.") || a == "::1" || a == "localhost") }

    /// "8080 → db.lan:5432", for the rule list and the message in the terminal.
    func summary(host: String) -> String {
        let shared = isShared ? " (open to other devices)" : ""
        switch kind {
        case .local: return "\(localPort) → \(host) \(destination):\(destinationPort)\(shared)"
        case .remote: return "\(host) \(localPort) → \(destination):\(destinationPort)\(shared)"
        case .dynamic: return "SOCKS5 proxy \(localPort) → \(host)\(shared)"
        }
    }
}

private extension SSHClient {
    /// Opens a connection from the server to `host:port`. The result is the handler that `local` needs to be joined to it.
    func openTunnel(to host: String, _ port: Int, for local: Channel) -> EventLoopFuture<Joint> {
        let (near, far) = Joint.pair()
        return local.eventLoop.makeFutureWithTask {
            let from = try local.remoteAddress ?? SocketAddress(ipAddress: "127.0.0.1", port: 0)
            _ = try await self.createDirectTCPIPChannel(using: .init(targetHost: host, targetPort: port, originatorAddress: from)) { $0.pipeline.addHandler(far) }
            return near
        }
    }
}

// MARK: - Joining two connections

/// Passes data both ways between two channels on the same event loop. It reads from one side only while the
/// other can take more, and passes on "no more data" separately from "closed", so nothing is cut off.
private final class Joint: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private var other: Joint?
    private var context: ChannelHandlerContext?
    private var readWaiting = false
    private var sentEnd: EventLoopFuture<Void>?

    static func pair() -> (Joint, Joint) {
        let a = Joint(), b = Joint()
        a.other = b; b.other = a
        return (a, b)
    }

    private var ready: Bool { context.map { $0.channel.isActive && $0.channel.isWritable } ?? false }
    private func becameReady() { if readWaiting { readWaiting = false; context?.read() } }

    /// Sends "no more data" after everything written so far.
    @discardableResult private func end() -> EventLoopFuture<Void>? {
        if sentEnd == nil, let context {
            let done = context.eventLoop.makePromise(of: Void.self)
            sentEnd = done.futureResult
            context.flush()   // closing would drop what was written but not flushed yet
            context.close(mode: .output, promise: done)
        }
        return sentEnd
    }
    private func finish() { end()?.whenComplete { [self] _ in context?.close(promise: nil) } }
    /// Closes the other side when this one is gone before it could be joined.
    func abandon() { other?.finish(); other = nil }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context; if ready { other?.becameReady() } }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil; abandon() }   // this side has closed
    func channelActive(context: ChannelHandlerContext) { if ready { other?.becameReady() }; context.fireChannelActive() }
    func channelWritabilityChanged(context: ChannelHandlerContext) { if ready { other?.becameReady() } }

    func read(context: ChannelHandlerContext) { if other?.ready == true { context.read() } else { readWaiting = true } }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) { other?.context?.write(wrapOutboundOut(unwrapInboundIn(data)), promise: nil) }
    func channelReadComplete(context: ChannelHandlerContext) { other?.context?.flush() }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .inputClosed? = event as? ChannelEvent { other?.end() }
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}

/// SSH channels carry SSHChannelData, sockets carry plain bytes. Citadel adds its own version of this to the
/// channels it opens, but not to the ones a server opens for a Remote rule.
private final class SSHDataCodec: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let d = unwrapInboundIn(data)
        if case .channel = d.type, case .byteBuffer(let bytes) = d.data { context.fireChannelRead(wrapInboundOut(bytes)) }
    }
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(unwrapOutboundIn(data)))), promise: promise)
    }
}

// MARK: - SOCKS5

/// The proxy behind Dynamic rules (RFC 1928). No sign-in and only CONNECT, which is what browsers and curl use.
private final class SOCKS5Server: ChannelDuplexHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum Step { case greeting, request, opening }
    private struct Refused: Error { let code: UInt8 }

    private let client: SSHClient
    private var step = Step.greeting
    private var bytes = ByteBuffer()
    private var readWaiting = false, inputEnded = false

    init(client: SSHClient) { self.client = client }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        bytes.writeImmutableBuffer(unwrapInboundIn(data))
        do {
            if step == .greeting, let methods = try greeting() {
                guard methods.contains(0) else { throw Refused(code: 0xff) }   // the app insists on a password
                step = .request
                reply(context, [5, 0])
            }
            if step == .request, let (host, port) = try request() {
                step = .opening
                open(context, host, port)
            }
        } catch {
            let code = (error as? Refused)?.code ?? 1
            reply(context, step == .greeting ? [5, code] : [5, code, 0, 1, 0, 0, 0, 0, 0, 0])
            context.close(promise: nil)
        }
    }

    /// The sign-in methods the app offers, or nil when more bytes have to arrive first.
    private func greeting() throws -> [UInt8]? {
        guard let version = bytes.getInteger(at: bytes.readerIndex, as: UInt8.self) else { return nil }
        guard version == 5 else { throw Refused(code: 0xff) }
        guard let count = bytes.getInteger(at: bytes.readerIndex + 1, as: UInt8.self), bytes.readableBytes >= 2 + Int(count) else { return nil }
        bytes.moveReaderIndex(forwardBy: 2)
        return bytes.readBytes(length: Int(count))
    }

    /// Where the app wants to connect, or nil when more bytes have to arrive first.
    private func request() throws -> (String, Int)? {
        guard let head = bytes.getBytes(at: bytes.readerIndex, length: 5) else { return nil }
        guard head[0] == 5 else { throw Refused(code: 1) }
        guard head[1] == 1 else { throw Refused(code: 7) }   // 1 = CONNECT; 7 = command not supported
        let length: Int
        switch head[3] {
        case 1: length = 4
        case 3: length = 1 + Int(head[4])   // a name, with its length in front
        case 4: length = 16
        default: throw Refused(code: 8)     // address type not supported
        }
        guard bytes.readableBytes >= 4 + length + 2 else { return nil }
        bytes.moveReaderIndex(forwardBy: 4)
        guard var address = bytes.readSlice(length: length), let port = bytes.readInteger(as: UInt16.self) else { return nil }
        if head[3] == 3 {
            address.moveReaderIndex(forwardBy: 1)
            return (String(buffer: address), Int(port))
        }
        guard let ip = try SocketAddress(packedIPAddress: address, port: 0).ipAddress else { throw Refused(code: 8) }
        return (ip, Int(port))
    }

    private func reply(_ context: ChannelHandlerContext, _ b: [UInt8]) {
        context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(bytes: b)), promise: nil)
    }

    private func open(_ context: ChannelHandlerContext, _ host: String, _ port: Int) {
        let pipeline = context.pipeline
        client.openTunnel(to: host, port, for: context.channel).whenComplete { [self] result in
            switch result {
            case .failure:
                reply(context, [5, 5, 0, 1, 0, 0, 0, 0, 0, 0])   // 5 = connection refused
                context.close(promise: nil)
            case .success(let joint):
                reply(context, [5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
                do { try pipeline.syncOperations.addHandler(joint, position: .after(self)) } catch { return joint.abandon() }   // the app hung up
                // Pass on what arrived in the meantime, then step out of the way.
                if bytes.readableBytes > 0 { context.fireChannelRead(wrapInboundOut(bytes)); context.fireChannelReadComplete() }
                if inputEnded { context.fireUserInboundEventTriggered(ChannelEvent.inputClosed) }
                let read = readWaiting
                pipeline.syncOperations.removeHandler(self).whenComplete { _ in if read { pipeline.read() } }
            }
        }
    }

    func read(context: ChannelHandlerContext) { if step == .opening { readWaiting = true } else { context.read() } }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard case .inputClosed? = event as? ChannelEvent else { return context.fireUserInboundEventTriggered(event) }
        if step == .opening { inputEnded = true } else { context.close(promise: nil) }
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}
