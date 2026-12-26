import Foundation

/// Edit Host › Charset. The terminal speaks UTF-8, so text to and from a server that uses an older single-byte
/// charset is translated on the way. ASCII, and with it every control sequence, is the same in all of them.
struct HostCharset {
    private let toScalar: [Unicode.Scalar]        // for bytes 0x80...0xFF
    private let toByte: [Unicode.Scalar: UInt8]

    /// nil for UTF-8, which needs no translation.
    init?(_ name: String) {
        var high = (0x80...0xff).map { UInt32($0) }   // ISO-8859-1: the byte is the character's number
        switch name.lowercased() {
        case "iso-8859-1": break
        case "windows-1252":
            // The same, except for 0x80...0x9F. The five unused bytes keep their number.
            high.replaceSubrange(0..<32, with: [0x20ac, 0x81, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021, 0x2c6, 0x2030, 0x160, 0x2039, 0x152, 0x8d, 0x17d, 0x8f,
                                                0x90, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x2dc, 0x2122, 0x161, 0x203a, 0x153, 0x9d, 0x17e, 0x178])
        default: return nil
        }
        toScalar = high.map { Unicode.Scalar($0)! }
        toByte = Dictionary(uniqueKeysWithValues: zip(toScalar, UInt8(0x80)...0xff))
    }

    /// Server to terminal.
    func decode(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.contains(where: { $0 >= 0x80 }) else { return bytes }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            if b < 0x80 { out.append(b) } else { out.append(contentsOf: UTF8.encode(toScalar[Int(b) - 0x80])!) }
        }
        return out
    }

    /// Terminal to server. A character the charset doesn't have becomes "?".
    func encode(_ bytes: [UInt8]) -> [UInt8] {
        // Bytes that aren't text, such as old-style mouse reports, go out as they are.
        guard bytes.contains(where: { $0 >= 0x80 }), let text = String(bytes: bytes, encoding: .utf8) else { return bytes }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        // Composed first, so an accent typed or pasted as a separate mark still finds its letter.
        for character in text.precomposedStringWithCanonicalMapping {
            let mapped = character.unicodeScalars.map { $0.isASCII ? UInt8($0.value) : toByte[$0] }
            if mapped.contains(nil) { out.append(UInt8(ascii: "?")) } else { out += mapped.map { $0! } }
        }
        return out
    }
}
