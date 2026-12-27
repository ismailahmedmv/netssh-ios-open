import Foundation

// "Import hosts from a file": reads an SSH config file.

/// What to tell after "Import hosts from a file".
struct ImportResult: Equatable { let title: String; var message: String? }

extension Vault {
    /// Adds the hosts of an SSH config file that aren't in the list yet. `text`: nil when the file can't be read as text.
    func importHosts(_ text: String?) -> ImportResult {
        let found = text.map(SSHConfigImporter.parse) ?? []
        if found.isEmpty { return ImportResult(title: "No hosts were found in this file", message: "Choose an SSH config file. On a computer it is usually ~/.ssh/config.") }
        let new = found.filter { f in !hosts.contains { $0.label == f.label && $0.hostname == f.hostname && $0.port == f.port && $0.username == f.username } }
        hosts += new
        let old = found.count - new.count
        if new.isEmpty { return ImportResult(title: "Nothing new to add", message: old == 1 ? "The host in this file is already in your list." : "All \(old) hosts in this file are already in your list.") }
        return ImportResult(title: "Added \(counted(new.count, "host", "hosts"))",
                            message: old == 0 ? nil : old == 1 ? "1 was already in your list, so it was left as it is." : "\(old) were already in your list, so they were left as they are.")
    }
}

enum SSHConfigImporter {
    static func parse(_ text: String) -> [Host] {
        var out: [Host] = []; var cur: Host?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            // Keyword and value may be separated by spaces, tabs or "=", and the value may be in quotes.
            let p = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: " \t=\"")) }
            guard p.count == 2 else { continue }
            switch p[0].lowercased() {
            case "host":
                if let c = cur, !c.hostname.isEmpty { out.append(c) }
                // "Host web www": the first name is the label. Patterns are rules for other hosts, not hosts.
                let name = p[1].split(whereSeparator: \.isWhitespace).map(String.init).first { !$0.contains(where: "*?!".contains) }
                cur = name.map { Host(label: $0, hostname: $0) }
            case "hostname": cur?.hostname = p[1]
            case "user": cur?.username = p[1]
            case "port": cur?.port = Int(p[1]).flatMap { (1...65535).contains($0) ? $0 : nil } ?? 22
            default: break
            }
        }
        if let c = cur, !c.hostname.isEmpty { out.append(c) }
        return out
    }
}
