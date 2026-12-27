import Foundation

/// Reads what people type or paste as a server address, and checks it before it is saved or used.
enum HostAddress {
    struct Parsed: Equatable { var user = "", host = "", port = 22 }

    /// Reads "ssh user@host -p 2222", "user@host:port", "ssh://user@host:port", "[2001:db8::1]:22" or just "host".
    /// Options that Quick Connect has no use for are skipped, with their value. nil when there is no address in it.
    static func parse(_ text: String) -> Parsed? {
        var words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.first?.lowercased() == "ssh" { words.removeFirst() }
        var out = Parsed(), target: String?, portOption: Int?, userOption: String?
        let takesValue = Set("BbcDEeFIiJLlmOoPpQRSWw")
        var i = 0
        while i < words.count {
            let w = words[i]; i += 1
            guard w.hasPrefix("-"), w.count > 1 else {
                if target == nil { target = w }   // anything after the address is a command to run, which isn't supported
                else { break }
                continue
            }
            let letters = Array(w.dropFirst())
            guard let at = letters.firstIndex(where: takesValue.contains) else { continue }
            var value = String(letters[(at + 1)...])
            if value.isEmpty { guard i < words.count else { return nil }; value = words[i]; i += 1 }
            if letters[at] == "p" { guard let p = Int(value) else { return nil }; portOption = p }
            if letters[at] == "l" { userOption = value }
        }
        guard var rest = target else { return nil }
        if rest.lowercased().hasPrefix("ssh://") {
            rest.removeFirst(6)
            if let slash = rest.firstIndex(of: "/") { rest = String(rest[..<slash]) }
        }
        if let at = rest.lastIndex(of: "@") { out.user = String(rest[..<at]); rest = String(rest[rest.index(after: at)...]) }
        if rest.hasPrefix("["), let end = rest.firstIndex(of: "]") {
            let after = rest[rest.index(after: end)...]
            out.host = String(rest[rest.index(after: rest.startIndex)..<end])
            if after.hasPrefix(":") { guard let p = Int(after.dropFirst()) else { return nil }; out.port = p }
        } else if rest.filter({ $0 == ":" }).count == 1, let colon = rest.firstIndex(of: ":") {   // more than one: an IPv6 address
            guard let p = Int(rest[rest.index(after: colon)...]) else { return nil }
            out.host = String(rest[..<colon]); out.port = p
        } else { out.host = rest }
        if let userOption, out.user.isEmpty { out.user = userOption }
        if let portOption { out.port = portOption }
        return out.host.isEmpty ? nil : out
    }

    /// What is wrong with an address, as a sentence for the user. nil when it is fine.
    static func problem(host: String, port: Int) -> String? {
        let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:[]%"))
        if host.isEmpty || host.hasPrefix("-") || host.unicodeScalars.contains(where: { !ok.contains($0) }) {
            return "\"\(host)\" is not a valid IP address or hostname."
        }
        return (1...65535).contains(port) ? nil : "Port must be between 1 and 65535."
    }
}
