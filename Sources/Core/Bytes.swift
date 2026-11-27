import Foundation

enum ParseError: Error {
    case eof
    case invalid(String)
}

/// Little-endian binary writer used for all ed2k packets.
struct ByteWriter {
    private(set) var bytes: [UInt8] = []

    init() {}

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) {
        bytes.append(UInt8(v & 0xFF)); bytes.append(UInt8(v >> 8))
    }
    mutating func u32(_ v: UInt32) {
        for i in 0..<4 { bytes.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) }
    }
    mutating func u64(_ v: UInt64) {
        for i in 0..<8 { bytes.append(UInt8((v >> (8 * UInt64(i))) & 0xFF)) }
    }
    mutating func raw(_ b: [UInt8]) { bytes.append(contentsOf: b) }
    /// uint16 length-prefixed UTF-8 string.
    mutating func string16(_ s: String) {
        let utf = Array(s.utf8)
        u16(UInt16(min(utf.count, 0xFFFF)))
        raw(Array(utf.prefix(0xFFFF)))
    }
}

/// Little-endian binary reader.
struct ByteReader {
    let bytes: [UInt8]
    private(set) var pos: Int = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count - pos }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw ParseError.eof }
        defer { pos += 1 }
        return bytes[pos]
    }
    mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw ParseError.eof }
        defer { pos += 2 }
        return UInt16(bytes[pos]) | UInt16(bytes[pos + 1]) << 8
    }
    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw ParseError.eof }
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(bytes[pos + i]) << (8 * UInt32(i)) }
        pos += 4
        return v
    }
    mutating func u64() throws -> UInt64 {
        guard remaining >= 8 else { throw ParseError.eof }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(bytes[pos + i]) << (8 * UInt64(i)) }
        pos += 8
        return v
    }
    mutating func raw(_ n: Int) throws -> [UInt8] {
        guard n >= 0, remaining >= n else { throw ParseError.eof }
        defer { pos += n }
        return Array(bytes[pos..<(pos + n)])
    }
    mutating func rest() -> [UInt8] {
        defer { pos = bytes.count }
        return Array(bytes[pos...])
    }
    mutating func skip(_ n: Int) throws {
        guard n >= 0, remaining >= n else { throw ParseError.eof }
        pos += n
    }
    mutating func string(_ n: Int) throws -> String {
        decodeString(try raw(n))
    }
    mutating func string16() throws -> String {
        try string(Int(try u16()))
    }
}

/// ed2k strings are UTF-8 on modern clients; old ones send Latin-1.
func decodeString(_ b: [UInt8]) -> String {
    if let s = String(bytes: b, encoding: .utf8) { return s }
    return String(bytes: b, encoding: .isoLatin1) ?? String(decoding: b, as: UTF8.self)
}

extension Array where Element == UInt8 {
    var hex: String { map { String(format: "%02X", $0) }.joined() }

    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = hexVal(chars[i]), let lo = hexVal(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        self = out
    }
}

private func hexVal(_ c: UInt8) -> UInt8? {
    switch c {
    case 48...57: return c - 48
    case 65...70: return c - 55
    case 97...102: return c - 87
    default: return nil
    }
}

/// IPv4 stored the ed2k way: first octet in the low byte.
func ipString(_ v: UInt32) -> String {
    "\(v & 0xFF).\((v >> 8) & 0xFF).\((v >> 16) & 0xFF).\((v >> 24) & 0xFF)"
}

func ipValue(_ s: String) -> UInt32? {
    let parts = s.split(separator: ".").compactMap { UInt32($0) }
    guard parts.count == 4, parts.allSatisfy({ $0 < 256 }) else { return nil }
    return parts[0] | parts[1] << 8 | parts[2] << 16 | parts[3] << 24
}

func formatBytes(_ n: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file)
}

func formatRate(_ bytesPerSec: Double) -> String {
    bytesPerSec < 1 ? "–" : formatBytes(UInt64(bytesPerSec)) + "/s"
}
