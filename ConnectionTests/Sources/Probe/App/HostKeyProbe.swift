import Citadel
import Crypto
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

struct ProbeDone: Error {}

/// Reads a server's host key without signing in.
final class HostKeyProbe: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    var type = "", fp = ""
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        (type, fp) = Self.fingerprint(hostKey)
        validationCompletePromise.fail(ProbeDone())
    }

    static func fingerprint(_ hostKey: NIOSSHPublicKey) -> (String, String) {
        let openssh = String(openSSHPublicKey: hostKey)
        let parts = openssh.split(separator: " ")
        let type = parts.first.map(String.init) ?? "unknown"
        let blob = parts.count > 1 ? Data(base64Encoded: String(parts[1])) ?? Data() : Data()
        return (type, "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: ""))
    }

    /// Opens a throwaway connection only to read the server's host key (no authentication happens).
    /// With `jump` it goes through that connection, as the real one will.
    static func fetch(host: String, port: Int, through jump: SSHClient? = nil) async throws -> (String, String) {
        let probe = HostKeyProbe()
        do {
            let c: SSHClient
            if let jump {
                c = try await jump.jump(to: SSHClientSettings(host: host, port: port, authenticationMethod: { .passwordBased(username: "probe", password: "") },
                                                              hostKeyValidator: .custom(probe)))
            } else {
                // The library leaves a connection open whose host key wasn't accepted. Its own thread closes it when it ends.
                let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
                defer { group.shutdownGracefully { _ in } }
                c = try await SSHClient.connect(host: host, port: port, authenticationMethod: .passwordBased(username: "probe", password: ""),
                                                hostKeyValidator: .custom(probe), reconnect: .never, group: group)
            }
            try? await c.close()
        } catch { if probe.fp.isEmpty { throw error } }
        if probe.fp.isEmpty { throw SSHError.rejected }
        return (probe.type, probe.fp)
    }
}

/// Compares the server's host key with the saved one. A key that isn't saved is refused: the user is asked before connecting (see SignIn).
final class HostKeyCheck: NIOSSHClientServerAuthenticationDelegate, Sendable {
    let saved: String?
    init(saved: String?) { self.saved = saved }
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let (_, fp) = HostKeyProbe.fingerprint(hostKey)
        if saved == fp { validationCompletePromise.succeed(()) } else { validationCompletePromise.fail(saved == nil ? SSHError.rejected : SSHError.hostKeyChanged(fp)) }
    }
}

enum SSHError: LocalizedError {
    case rejected, hostKeyChanged(String), noCredentials, badKey(String), jumpHostGone, jump(String, String)
    case keyRefused, passwordRefused
    private static let noAnswer = "The server doesn't answer. Check the address and that the server is on and reachable."
    static func friendly(_ error: Error) -> String {
        if let e = error as? SSHError { return e.errorDescription ?? "\(e)" }
        // By type first: the text of these errors is for developers and changes between versions of the library.
        if let e = error as? NIOConnectionError {
            if let first = e.connectionErrors.first { return friendly(first.error) }
            return "Could not find a server with this address. Check the address and your internet connection."
        }
        if let e = error as? ChannelError {
            switch e {
            case .connectTimeout: return noAnswer
            case .eof, .ioOnClosedChannel, .alreadyClosed, .inputClosed, .outputClosed: return "The server closed the connection."
            default: break
            }
        }
        if let e = error as? IOError {
            switch e.errnoCode {
            case ECONNREFUSED: return "Connection refused. Is SSH running on that port?"
            case ETIMEDOUT: return noAnswer
            case ENETUNREACH, ENETDOWN, EHOSTUNREACH, EHOSTDOWN: return "The server can't be reached from here. Check your internet connection and the address."
            case ECONNRESET, EPIPE, ENOTCONN, ECONNABORTED: return "The server closed the connection."
            default: break
            }
        }
        if let e = error as? CitadelError {
            switch e {
            case .channelCreationFailed: return "The server took too long to answer. Try again."
            case .channelFailure: return "The server doesn't allow this for your user."
            default: break
            }
        }
        let d = String(describing: error)
        if d.localizedCaseInsensitiveContains("timeout") || d.contains("timedOut") { return noAnswer }
        if d.contains("Disconnected") || d.contains("tcpShutdown") { return "The server closed the connection." }
        if d.contains("allAuthenticationOptionsFailed") || d.contains("authentication") { return "Authentication failed. Check the username, password or key." }
        return error.localizedDescription
    }
    var errorDescription: String? {
        switch self {
        case .rejected: return "Host key was not trusted."
        case .hostKeyChanged(let fp): return "WARNING: the host key has CHANGED (\(fp)). Remove it from Known Hosts only if you trust this change."
        case .noCredentials: return "No password or key set for this host."
        case .badKey(let m): return "Could not read private key: \(m)"
        case .keyRefused: return "Authentication failed. The server did not accept this SSH key."
        case .passwordRefused: return "Authentication failed. Check the username and password."
        case .jump(let name, let problem): return "Jump host \(name): \(problem)"
        case .jumpHostGone: return "This host connects through a jump host that has been deleted. Choose another one, or None, in the host's settings."
        }
    }
}
