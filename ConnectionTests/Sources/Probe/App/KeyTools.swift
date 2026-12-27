import Citadel
import Crypto
import Foundation
import NIOCore

enum KeyTools {
    static func sshString(_ s: String) -> Data { var d = Data(); d.append(u32(UInt32(s.utf8.count))); d.append(Data(s.utf8)); return d }
    static func sshData(_ b: Data) -> Data { var d = Data(); d.append(u32(UInt32(b.count))); d.append(b); return d }
    static func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }

    /// Generates an unencrypted OpenSSH ED25519 private key + public key line.
    static func generateEd25519(comment: String) -> (privatePEM: String, publicLine: String) {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation
        let pubBlob = sshString("ssh-ed25519") + sshData(pub)
        let check = UInt32.random(in: 0...UInt32.max)
        var priv = u32(check) + u32(check) + sshString("ssh-ed25519") + sshData(pub) + sshData(key.rawRepresentation + pub) + sshString(comment)
        var pad: UInt8 = 1
        while priv.count % 8 != 0 { priv.append(pad); pad += 1 }
        var body = Data("openssh-key-v1".utf8); body.append(0)
        body += sshString("none") + sshString("none") + sshString("") + u32(1) + sshData(pubBlob) + sshData(priv)
        let b64 = body.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(b64)\n-----END OPENSSH PRIVATE KEY-----\n"
        return (pem, "ssh-ed25519 \(pubBlob.base64EncodedString()) \(comment)")
    }

    struct Unreadable: LocalizedError { let errorDescription: String? }

    enum Private {
        case ed25519(Curve25519.Signing.PrivateKey), rsa(Insecure.RSA.PrivateKey)
        /// As shown in the Keychain list.
        var type: String { if case .rsa = self { "RSA" } else { "ED25519" } }
        /// "ssh-rsa AAAA…", without a comment.
        var publicLine: String {
            switch self {
            case .ed25519(let k): return "ssh-ed25519 " + (sshString("ssh-ed25519") + sshData(k.publicKey.rawRepresentation)).base64EncodedString()
            case .rsa(let k):
                var b = ByteBuffer(); _ = k.publicKey.write(to: &b)
                return "ssh-rsa " + (sshString("ssh-rsa") + Data(b.readableBytesView)).base64EncodedString()
            }
        }
        func auth(_ user: String) -> SSHAuthenticationMethod {
            switch self {
            case .ed25519(let k): return .ed25519(username: user, privateKey: k)
            case .rsa(let k): return .rsa(username: user, privateKey: k)
            }
        }
    }

    /// Reads a private key. The text decides what kind it is: the saved type is only a label, and other apps write it differently.
    static func read(_ pem: String, passphrase: String?) throws -> Private {
        let text = pem.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        let pass = passphrase.flatMap { $0.isEmpty ? nil : Data($0.utf8) }
        if let k = try? Curve25519.Signing.PrivateKey(sshEd25519: text, decryptionKey: pass) { return .ed25519(k) }
        if let k = try? Insecure.RSA.PrivateKey(sshRsa: text, decryptionKey: pass) { return .rsa(k) }
        if !text.hasPrefix("-----BEGIN") { throw Unreadable(errorDescription: "This is not a private key. Use the file without .pub at the end.") }
        if !text.hasPrefix("-----BEGIN OPENSSH") {
            throw Unreadable(errorDescription: "This key is in an older format, which this app can't read. Convert it with: ssh-keygen -p -f keyfile")
        }
        throw Unreadable(errorDescription: "This key can't be read. Check the passphrase. Only ED25519 and RSA keys work in this app.")
    }
}
