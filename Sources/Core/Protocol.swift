import Foundation
import Compression
import CommonCrypto

// MARK: - Constants

enum ED2K {
    static let protoEDonkey: UInt8 = 0xE3
    static let protoEMule: UInt8 = 0xC5
    static let protoPacked: UInt8 = 0xD4

    static let partSize: UInt64 = 9_728_000
    static let blockSize: UInt64 = 184_320
    static let blocksPerPart = Int((partSize + blockSize - 1) / blockSize) // 53

    static let lowIDLimit: UInt32 = 0x0100_0000

    // Client → server
    static let opLoginRequest: UInt8 = 0x01
    static let opGetServerList: UInt8 = 0x14
    static let opOfferFiles: UInt8 = 0x15
    static let opSearchRequest: UInt8 = 0x16
    static let opGetSources: UInt8 = 0x19
    static let opCallbackRequest: UInt8 = 0x1C
    static let opQueryMoreResult: UInt8 = 0x21
    // Server → client
    static let opReject: UInt8 = 0x05
    static let opServerList: UInt8 = 0x32
    static let opSearchResult: UInt8 = 0x33
    static let opServerStatus: UInt8 = 0x34
    static let opCallbackRequested: UInt8 = 0x35
    static let opCallbackFail: UInt8 = 0x36
    static let opServerMessage: UInt8 = 0x38
    static let opIDChange: UInt8 = 0x40
    static let opServerIdent: UInt8 = 0x41
    static let opFoundSources: UInt8 = 0x42
    static let opFoundSourcesObfu: UInt8 = 0x44

    // Client ↔ client (0xE3)
    static let opHello: UInt8 = 0x01
    static let opSendingPart: UInt8 = 0x46
    static let opRequestParts: UInt8 = 0x47
    static let opFileReqAnsNoFile: UInt8 = 0x48
    static let opHelloAnswer: UInt8 = 0x4C
    static let opSetReqFileID: UInt8 = 0x4F
    static let opFileStatus: UInt8 = 0x50
    static let opHashSetRequest: UInt8 = 0x51
    static let opHashSetAnswer: UInt8 = 0x52
    static let opStartUploadReq: UInt8 = 0x54
    static let opAcceptUploadReq: UInt8 = 0x55
    static let opCancelTransfer: UInt8 = 0x56
    static let opOutOfPartReqs: UInt8 = 0x57
    static let opRequestFilename: UInt8 = 0x58
    static let opReqFilenameAnswer: UInt8 = 0x59
    static let opQueueRank: UInt8 = 0x5C
    // Client ↔ client (0xC5)
    static let opEmuleInfo: UInt8 = 0x01
    static let opEmuleInfoAnswer: UInt8 = 0x02
    static let opCompressedPart: UInt8 = 0x40
    static let opQueueRanking: UInt8 = 0x60
    static let opSendingPartI64: UInt8 = 0xA2
    static let opRequestPartsI64: UInt8 = 0xA3

    // Tag ids
    static let tagName: UInt8 = 0x01
    static let tagSize: UInt8 = 0x02
    static let tagType: UInt8 = 0x03
    static let tagFormat: UInt8 = 0x04
    static let tagDescription: UInt8 = 0x0B
    static let tagPort: UInt8 = 0x0F
    static let tagVersion: UInt8 = 0x11
    static let tagSources: UInt8 = 0x15
    static let tagServerFlags: UInt8 = 0x20
    static let tagCompleteSources: UInt8 = 0x30
    static let tagSizeHi: UInt8 = 0x3A
    static let tagMediaArtist: UInt8 = 0xD0
    static let tagMediaAlbum: UInt8 = 0xD1
    static let tagMediaTitle: UInt8 = 0xD2
    static let tagMediaLength: UInt8 = 0xD3
    static let tagMediaBitrate: UInt8 = 0xD4
    static let tagMediaCodec: UInt8 = 0xD5
    static let tagEmuleMisc1: UInt8 = 0xFA
    static let tagEmuleVersion: UInt8 = 0xFB
    static let tagEmuleMisc2: UInt8 = 0xFE

    static let protocolVersion: UInt32 = 0x3C
    /// Reported as an eMule-compatible client, version 0.50.0.
    static let emuleVersion: UInt32 = (0 << 24) | (0 << 17) | (50 << 10) | (0 << 7)

    static func partCount(_ size: UInt64) -> Int { Int((size + partSize - 1) / partSize) }
    /// The ed2k hashset has an extra (empty) part when size is a multiple of partSize.
    static func ed2kPartCount(_ size: UInt64) -> Int { Int(size / partSize) + 1 }
}

// MARK: - Tags

enum TagValue {
    case string(String)
    case uint(UInt64)
    case float(Float)
    case blob([UInt8])
}

struct Tag {
    var id: UInt8?
    var name: String?
    var value: TagValue

    init(_ id: UInt8, _ value: TagValue) { self.id = id; self.value = value }
    init(name: String, _ value: TagValue) { self.name = name; self.value = value }

    var string: String? { if case .string(let s) = value { return s }; return nil }
    var uint: UInt64? { if case .uint(let v) = value { return v }; return nil }

    func write(_ w: inout ByteWriter) {
        let type: UInt8
        switch value {
        case .string: type = 0x02
        case .uint(let v): type = v > UInt64(UInt32.max) ? 0x0B : 0x03
        case .float: type = 0x04
        case .blob: type = 0x07
        }
        w.u8(type)
        if let id = id {
            w.u16(1); w.u8(id)
        } else {
            w.string16(name ?? "")
        }
        switch value {
        case .string(let s): w.string16(s)
        case .uint(let v): if type == 0x0B { w.u64(v) } else { w.u32(UInt32(v)) }
        case .float(let f): w.u32(f.bitPattern)
        case .blob(let b): w.u32(UInt32(b.count)); w.raw(b)
        }
    }

    static func read(_ r: inout ByteReader) throws -> Tag {
        let t = try r.u8()
        var type = t
        var id: UInt8?
        var name: String?
        if t & 0x80 != 0 {
            type = t & 0x7F
            id = try r.u8()
        } else {
            let len = Int(try r.u16())
            if len == 1 { id = try r.u8() } else { name = try r.string(len) }
        }
        let value: TagValue
        switch type {
        case 0x01: value = .blob(try r.raw(16))
        case 0x02: value = .string(try r.string16())
        case 0x03: value = .uint(UInt64(try r.u32()))
        case 0x04: value = .float(Float(bitPattern: try r.u32()))
        case 0x05: value = .uint(UInt64(try r.u8()))
        case 0x06:
            let bits = Int(try r.u16())
            value = .blob(try r.raw((bits + 7) / 8))
        case 0x07: value = .blob(try r.raw(Int(try r.u32())))
        case 0x08: value = .uint(UInt64(try r.u16()))
        case 0x09: value = .uint(UInt64(try r.u8()))
        case 0x0A: value = .blob(try r.raw(Int(try r.u8())))
        case 0x0B: value = .uint(try r.u64())
        case 0x11...0x20: value = .string(try r.string(Int(type - 0x10)))
        default: throw ParseError.invalid("tag type \(type)")
        }
        var tag = Tag(0, value)
        tag.id = id
        tag.name = name
        return tag
    }

    static func readList(_ r: inout ByteReader) throws -> [Tag] {
        let count = try r.u32()
        guard count < 1000 else { throw ParseError.invalid("tag count") }
        return try (0..<count).map { _ in try Tag.read(&r) }
    }

    static func writeList(_ tags: [Tag], _ w: inout ByteWriter) {
        w.u32(UInt32(tags.count))
        tags.forEach { $0.write(&w) }
    }
}

extension Array where Element == Tag {
    subscript(id id: UInt8) -> Tag? { first { $0.id == id } }
    subscript(name name: String) -> Tag? { first { $0.name == name } }
}

// MARK: - Packets

struct Packet {
    var proto: UInt8
    var opcode: UInt8
    var payload: [UInt8]

    init(_ opcode: UInt8, proto: UInt8 = ED2K.protoEDonkey, _ payload: [UInt8] = []) {
        self.proto = proto; self.opcode = opcode; self.payload = payload
    }

    init(_ opcode: UInt8, proto: UInt8 = ED2K.protoEDonkey, build: (inout ByteWriter) -> Void) {
        var w = ByteWriter()
        build(&w)
        self.init(opcode, proto: proto, w.bytes)
    }

    var encoded: Data {
        var w = ByteWriter()
        w.u8(proto)
        w.u32(UInt32(payload.count + 1))
        w.u8(opcode)
        w.raw(payload)
        return Data(w.bytes)
    }

    var reader: ByteReader { ByteReader(payload) }
}

/// Splits a TCP byte stream into ed2k packets.
struct PacketDecoder {
    private var buffer: [UInt8] = []
    private var start = 0
    /// Protocol that zlib-packed packets (0xD4) unpack into.
    let packedProto: UInt8
    static let maxPacket = 8 * 1024 * 1024

    init(packedProto: UInt8) { self.packedProto = packedProto }

    mutating func feed(_ data: Data) throws -> [Packet] {
        buffer.append(contentsOf: data)
        var out: [Packet] = []
        while buffer.count - start >= 6 {
            let proto = buffer[start]
            guard proto == ED2K.protoEDonkey || proto == ED2K.protoEMule || proto == ED2K.protoPacked else {
                throw ParseError.invalid(String(format: "bad protocol byte %02X", proto))
            }
            let len = Int(buffer[start + 1]) | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3]) << 16 | Int(buffer[start + 4]) << 24
            guard len >= 1, len <= Self.maxPacket else { throw ParseError.invalid("bad packet length \(len)") }
            guard buffer.count - start >= 5 + len else { break }
            let opcode = buffer[start + 5]
            let payload = Array(buffer[(start + 6)..<(start + 5 + len)])
            start += 5 + len
            if proto == ED2K.protoPacked {
                guard let unpacked = zlibInflate(payload) else { throw ParseError.invalid("bad packed packet") }
                out.append(Packet(opcode, proto: packedProto, unpacked))
            } else {
                out.append(Packet(opcode, proto: proto, payload))
            }
        }
        if start > 0 && (start > 65536 || start == buffer.count) {
            buffer.removeFirst(start)
            start = 0
        }
        return out
    }
}

/// Inflates a zlib stream (2-byte header + raw deflate + adler32).
func zlibInflate(_ input: [UInt8]) -> [UInt8]? {
    guard input.count > 2 else { return nil }
    let body = Array(input.dropFirst(2))
    var capacity = max(body.count * 8, 64 * 1024)
    while capacity <= 64 * 1024 * 1024 {
        var out = [UInt8](repeating: 0, count: capacity)
        let n = body.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                compression_decode_buffer(dst.baseAddress!, capacity, src.baseAddress!, body.count, nil, COMPRESSION_ZLIB)
            }
        }
        if n == 0 { return nil }
        if n < capacity { return Array(out.prefix(n)) }
        capacity *= 4
    }
    return nil
}

// MARK: - Hashing

func md4(_ data: UnsafeRawBufferPointer) -> [UInt8] {
    var digest = [UInt8](repeating: 0, count: 16)
    _ = CC_MD4(data.baseAddress, CC_LONG(data.count), &digest)
    return digest
}

func md4(_ bytes: [UInt8]) -> [UInt8] {
    bytes.withUnsafeBytes { md4($0) }
}

/// ed2k root hash from a list of part hashes.
func ed2kRootHash(_ partHashes: [[UInt8]]) -> [UInt8] {
    partHashes.count == 1 ? partHashes[0] : md4(partHashes.flatMap { $0 })
}

/// Random user hash carrying the eMule markers (bytes 5 and 14).
func makeUserHash() -> [UInt8] {
    var h = (0..<16).map { _ in UInt8.random(in: 0...255) }
    h[5] = 14
    h[14] = 111
    return h
}
