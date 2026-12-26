import Foundation
import CloudKit
import CryptoKit
import AuthenticationServices
import UIKit

// Sync v2 storage: the user's own iCloud (CloudKit private database) or Google Drive (hidden app folder).
// Both hold the same files: vault.json and dev-<id>.nsv (see docs/sync-v2-format.md).

struct SyncStoreError: LocalizedError { let message: String; var errorDescription: String? { message } }

// MARK: - iCloud

/// One CloudKit record per file, in a custom zone of the private database, so listing needs no query index.
final class CloudKitStore: SyncStore {
    static let containerID = "iCloud.com.picad.netssh"
    private let db = CKContainer(identifier: CloudKitStore.containerID).privateCloudDatabase
    private let zone = CKRecordZone(zoneName: "NETSSHVault")
    private let type = "VaultFile"
    private var zoneReady = false

    private func id(_ name: String) -> CKRecord.ID { CKRecord.ID(recordName: name, zoneID: zone.zoneID) }

    private func prepare() async throws {
        if zoneReady { return }
        switch try await CKContainer(identifier: Self.containerID).accountStatus() {
        case .available: break
        case .noAccount: throw SyncStoreError(message: "Sign in to iCloud in Settings to sync with iCloud.")
        case .restricted: throw SyncStoreError(message: "iCloud is restricted on this device.")
        default: throw SyncStoreError(message: "iCloud isn't available right now. Try again in a moment.")
        }
        _ = try await db.modifyRecordZones(saving: [zone], deleting: [])
        zoneReady = true
    }

    func list() async throws -> [String] {
        try await prepare()
        var names: [String] = [], token: CKServerChangeToken? = nil, more = true
        while more {
            let changes = try await db.recordZoneChanges(inZoneWith: zone.zoneID, since: token)
            for (rid, result) in changes.modificationResultsByID where (try? result.get()) != nil { names.append(rid.recordName) }
            token = changes.changeToken; more = changes.moreComing
        }
        return names
    }

    func read(_ name: String) async throws -> String? {
        try await prepare()
        do { return try await db.record(for: id(name))["text"] as? String }
        catch let e as CKError where e.code == .unknownItem { return nil }
    }

    func write(_ name: String, _ text: String) async throws {
        try await prepare()
        let rec: CKRecord
        do { rec = try await db.record(for: id(name)) } catch let e as CKError where e.code == .unknownItem { rec = CKRecord(recordType: type, recordID: id(name)) }
        rec["text"] = text as NSString
        _ = try await db.modifyRecords(saving: [rec], deleting: [], savePolicy: .allKeys)
    }

    func delete(_ name: String) async throws {
        try await prepare()
        do { _ = try await db.deleteRecord(withID: id(name)) } catch let e as CKError where e.code == .unknownItem {}
    }
}

// MARK: - Google sign-in (OAuth with PKCE, no client secret) for the drive.appdata scope

@MainActor final class GoogleAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = GoogleAuth()
    static let clientID = "770664565970-4f2trp9ippsm6fb4p2p7sb5gnq63cu1q.apps.googleusercontent.com"
    static let scheme = "com.googleusercontent.apps.770664565970-4f2trp9ippsm6fb4p2p7sb5gnq63cu1q"
    static let scope = "https://www.googleapis.com/auth/drive.appdata"
    private var redirect: String { Self.scheme + ":/oauth2redirect" }
    private var web: ASWebAuthenticationSession?
    private var accessToken: String?
    private var expires = Date.distantPast

    var connected: Bool { Secrets.get("gdrive-refresh") != nil }

    nonisolated func presentationAnchor(for s: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor() }
    }

    /// Shows Google's sign-in page and keeps a refresh token in the Keychain.
    func connect() async throws {
        var raw = Data(count: 32); _ = raw.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        let verifier = raw.base64URL
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [.init(name: "client_id", value: Self.clientID), .init(name: "redirect_uri", value: redirect),
                        .init(name: "response_type", value: "code"), .init(name: "scope", value: Self.scope),
                        .init(name: "code_challenge", value: challenge), .init(name: "code_challenge_method", value: "S256"),
                        .init(name: "prompt", value: "consent")]
        let callback: URL = try await withCheckedThrowingContinuation { cont in
            web = ASWebAuthenticationSession(url: c.url!, callbackURLScheme: Self.scheme) { url, err in
                if let url { cont.resume(returning: url) }
                else if let e = err as? ASWebAuthenticationSessionError, e.code == .canceledLogin { cont.resume(throwing: SyncStoreError(message: "Google sign-in was cancelled.")) }
                else { cont.resume(throwing: err ?? SyncStoreError(message: "Google sign-in failed.")) }
            }
            web?.presentationContextProvider = self
            web?.start()
        }
        let q = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let e = q.first(where: { $0.name == "error" })?.value { throw SyncStoreError(message: e == "access_denied" ? "Google Drive access wasn't allowed." : "Google sign-in failed (\(e)).") }
        guard let code = q.first(where: { $0.name == "code" })?.value else { throw SyncStoreError(message: "Google sign-in failed.") }
        let t = try await token(["code": code, "code_verifier": verifier, "grant_type": "authorization_code", "redirect_uri": redirect])
        guard let refresh = t["refresh_token"] as? String else { throw SyncStoreError(message: "Google didn't return a sign-in token. Try again.") }
        Secrets.set(refresh, for: "gdrive-refresh")
        remember(t)
    }

    func disconnect() {
        if let r = Secrets.get("gdrive-refresh") {   // best effort: revoke on Google's side too
            var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke?token=\(r.formEncoded)")!); req.httpMethod = "POST"
            URLSession.shared.dataTask(with: req).resume()
        }
        Secrets.set(nil, for: "gdrive-refresh"); accessToken = nil
    }

    func validToken() async throws -> String {
        if let a = accessToken, Date() < expires { return a }
        guard let r = Secrets.get("gdrive-refresh") else { throw SyncStoreError(message: "Connect Google Drive first.") }
        do { remember(try await token(["refresh_token": r, "grant_type": "refresh_token"])) }
        catch { throw SyncStoreError(message: "Google Drive needs you to connect again. (\(error.localizedDescription))") }
        return accessToken!
    }

    private func remember(_ t: [String: Any]) {
        accessToken = t["access_token"] as? String
        expires = Date().addingTimeInterval(Double(t["expires_in"] as? Int ?? 3600) - 120)
    }

    private func token(_ fields: [String: String]) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!); r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var all = fields; all["client_id"] = Self.clientID
        r.httpBody = all.map { "\($0.key)=\($0.value.formEncoded)" }.joined(separator: "&").data(using: .utf8)
        let (d, resp) = try await URLSession.shared.data(for: r)
        let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
        if (resp as? HTTPURLResponse)?.statusCode ?? 500 >= 400 { throw SyncStoreError(message: (o["error_description"] ?? o["error"]) as? String ?? "Google sign-in failed.") }
        return o
    }
}

// MARK: - Google Drive

/// Files live in Drive's hidden app folder (`appDataFolder`): only NET SSH can see them, and NET SSH can't see anything else.
final class GoogleDriveStore: SyncStore {
    private let api = "https://www.googleapis.com/drive/v3/files"
    private let upload = "https://www.googleapis.com/upload/drive/v3/files"
    private var ids: [String: String] = [:]

    private func call(_ method: String, _ url: String, body: Data? = nil, type: String? = nil) async throws -> Data {
        var r = URLRequest(url: URL(string: url)!); r.httpMethod = method; r.timeoutInterval = 30
        r.setValue("Bearer \(try await GoogleAuth.shared.validToken())", forHTTPHeaderField: "Authorization")
        if let type { r.setValue(type, forHTTPHeaderField: "Content-Type") }
        r.httpBody = body
        let (d, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 500
        if code == 404 { throw SyncStoreError(message: "404") }
        if code >= 400 {
            let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            let msg = ((o?["error"] as? [String: Any])?["message"] as? String) ?? "Google Drive error \(code)"
            throw SyncStoreError(message: msg)
        }
        return d
    }

    func list() async throws -> [String] {
        var found: [String: String] = [:], page: String? = nil
        repeat {
            var u = "\(api)?spaces=appDataFolder&pageSize=1000&fields=nextPageToken,files(id,name)"
            if let page { u += "&pageToken=\(page.formEncoded)" }
            let o = try JSONSerialization.jsonObject(with: try await call("GET", u)) as? [String: Any] ?? [:]
            for f in o["files"] as? [[String: Any]] ?? [] { if let n = f["name"] as? String, let id = f["id"] as? String, found[n] == nil { found[n] = id } }
            page = o["nextPageToken"] as? String
        } while page != nil
        ids = found
        return Array(found.keys)
    }

    private func fileID(_ name: String) async throws -> String? {
        if let id = ids[name] { return id }
        _ = try await list(); return ids[name]
    }

    func read(_ name: String) async throws -> String? {
        guard let id = try await fileID(name) else { return nil }
        do { return String(decoding: try await call("GET", "\(api)/\(id)?alt=media"), as: UTF8.self) }
        catch let e as SyncStoreError where e.message == "404" { ids[name] = nil; return nil }
    }

    func write(_ name: String, _ text: String) async throws {
        if let id = try await fileID(name) {
            _ = try await call("PATCH", "\(upload)/\(id)?uploadType=media", body: Data(text.utf8), type: "text/plain")
            return
        }
        let boundary = "netssh-\(UUID().uuidString)"
        let meta = try JSONSerialization.data(withJSONObject: ["name": name, "parents": ["appDataFolder"]])
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8) + meta
        body += Data("\r\n--\(boundary)\r\nContent-Type: text/plain\r\n\r\n".utf8) + Data(text.utf8) + Data("\r\n--\(boundary)--\r\n".utf8)
        let d = try await call("POST", "\(upload)?uploadType=multipart&fields=id", body: body, type: "multipart/related; boundary=\(boundary)")
        if let id = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["id"] as? String { ids[name] = id }
    }

    func delete(_ name: String) async throws {
        guard let id = try await fileID(name) else { return }
        do { _ = try await call("DELETE", "\(api)/\(id)") } catch let e as SyncStoreError where e.message == "404" {}
        ids[name] = nil
    }
}

extension Data {
    var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
}
extension String {
    var formEncoded: String { addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? self }
}
