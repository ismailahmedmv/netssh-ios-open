@preconcurrency import Citadel
import Foundation
import NIOCore

/// Copies files over SFTP in pieces, so a large file never has to fit in memory. Several pieces are on their way at
/// the same time, because waiting for each answer makes a distant server very slow.
enum SFTPTransfer {
    static let piece = 32_000   // the most that Citadel sends in one write
    static let atOnce = 16

    /// A name from the server that can be used as a file name here. A server could also send one that points to another folder.
    static func isPlain(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    /// Fetches `remote` into `local`, which must not exist yet. Nothing is left behind if it fails.
    static func download(_ sftp: SFTPClient, _ remote: String, to local: URL) async throws {
        FileManager.default.createFile(atPath: local.path, contents: nil)
        do {
            let out = try FileHandle(forWritingTo: local)
            defer { try? out.close() }
            let file = try await sftp.openFile(filePath: remote, flags: .read)
            do { try await receive(file, into: out) } catch { try? await file.close(); throw error }
            try await file.close()
        } catch { try? FileManager.default.removeItem(at: local); throw error }
    }

    private static func receive(_ file: SFTPFile, into out: FileHandle) async throws {
        let file = Shared(file)
        try await withThrowingTaskGroup(of: (UInt64, ByteBuffer).self) { group in
            var next: UInt64 = 0, ended = false
            func ask() {
                let at = next
                next += UInt64(piece)
                group.addTask { (at, try await whole(file.value, at)) }
            }
            for _ in 0..<atOnce { ask() }
            while let (at, data) = try await group.next() {
                if data.readableBytes > 0 {
                    try out.seek(toOffset: at)
                    try out.write(contentsOf: Data(data.readableBytesView))
                }
                if data.readableBytes < piece { ended = true }
                if !ended { ask() }
            }
        }
    }

    /// One full piece. A server may answer with less than was asked for, which is not the end of the file.
    private static func whole(_ file: SFTPFile, _ start: UInt64) async throws -> ByteBuffer {
        var got = ByteBuffer()
        while got.readableBytes < piece {
            do {
                var more = try await file.read(from: start + UInt64(got.readableBytes), length: UInt32(piece - got.readableBytes))
                if more.readableBytes == 0 { break }
                got.writeBuffer(&more)
            } catch let s as SFTPMessage.Status where s.errorCode == .eof { break }
        }
        return got
    }

    /// Sends `local` to `remote`, replacing what is there. `isNew` removes the file again if it didn't arrive whole.
    static func upload(_ sftp: SFTPClient, _ local: URL, to remote: String, isNew: Bool) async throws {
        let from = try FileHandle(forReadingFrom: local)
        defer { try? from.close() }
        let file = try await sftp.openFile(filePath: remote, flags: [.write, .create, .truncate])
        do {
            let shared = Shared(file)
            try await withThrowingTaskGroup(of: Void.self) { group in
                var at: UInt64 = 0, running = 0
                while let data = try from.read(upToCount: piece), !data.isEmpty {
                    if running == atOnce { try await group.next(); running -= 1 }
                    let start = at
                    group.addTask { try await shared.value.write(ByteBuffer(bytes: data), at: start) }
                    at += UInt64(data.count); running += 1
                }
                try await group.waitForAll()
            }
            try await file.close()
        } catch {
            try? await file.close()
            if isNew { try? await sftp.remove(at: remote) }
            throw error
        }
    }

    /// Citadel's file sends each request on its own event loop, so using it from several tasks is safe.
    private struct Shared: @unchecked Sendable { let value: SFTPFile; init(_ value: SFTPFile) { self.value = value } }

    /// Why something failed, in words for the user.
    static func reason(_ error: Error) -> String {
        if let s = (error as? SFTPMessage.Status) ?? { if case .errorStatus(let s)? = error as? SFTPError { s } else { nil } }() {
            switch s.errorCode {
            case .noSuchFile: return "It does not exist on the server."
            case .permissionDenied: return "Permission denied."
            case .noConnection, .connectionLost: return "The connection was lost."
            case .unsupportedOperation: return "The server does not support this."
            default: return s.message.isEmpty || s.message == "Failure" ? "The server refused." : s.message
            }
        }
        if error is SFTPError || error is ChannelError { return "The connection was lost, or the server does not offer SFTP." }
        return error.localizedDescription
    }
}
