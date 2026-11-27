import Foundation

struct ServerEntry: Codable, Identifiable, Hashable {
    var host: String
    var port: UInt16
    var name: String
    var desc: String = ""
    var users: UInt32 = 0
    var files: UInt32 = 0
    var failures: Int = 0
    var id: String { "\(host):\(port)" }
}

enum FileType: String, CaseIterable, Identifiable {
    case any = "Any", audio = "Audio", video = "Video", image = "Image"
    case document = "Document", program = "Program", archive = "Archive", cdImage = "CD Image"
    var id: String { rawValue }

    /// The type string servers understand. Archives and CD images are indexed as programs.
    var serverValue: String? {
        switch self {
        case .any: return nil
        case .audio: return "Audio"
        case .video: return "Video"
        case .image: return "Image"
        case .document: return "Doc"
        case .program, .archive, .cdImage: return "Pro"
        }
    }
}

struct SearchQuery {
    var text: String
    var type: FileType = .any
    var minSize: UInt64? = nil
    var maxSize: UInt64? = nil
    var ext: String? = nil
    var minSources: UInt32? = nil

    /// Encodes the query as an ed2k prefix-notation search tree.
    func encode() -> [UInt8] {
        var terms: [[UInt8]] = []
        for word in text.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            var w = ByteWriter(); w.u8(0x01); w.string16(String(word)); terms.append(w.bytes)
        }
        func metaString(_ value: String, _ tag: UInt8) {
            var w = ByteWriter(); w.u8(0x02); w.string16(value); w.u16(1); w.u8(tag); terms.append(w.bytes)
        }
        func numeric(_ value: UInt64, op: UInt8, _ tag: UInt8) {
            var w = ByteWriter()
            if value > UInt64(UInt32.max) { w.u8(0x08); w.u64(value) } else { w.u8(0x03); w.u32(UInt32(value)) }
            w.u8(op); w.u16(1); w.u8(tag); terms.append(w.bytes)
        }
        if let t = type.serverValue { metaString(t, ED2K.tagType) }
        if let e = ext?.trimmingCharacters(in: CharacterSet(charactersIn: ". ")), !e.isEmpty { metaString(e, ED2K.tagFormat) }
        if let m = minSize, m > 0 { numeric(m, op: 0x01, ED2K.tagSize) }   // greater
        if let m = maxSize, m > 0 { numeric(m, op: 0x02, ED2K.tagSize) }   // less
        if let s = minSources, s > 0 { numeric(UInt64(s), op: 0x01, ED2K.tagSources) }

        var w = ByteWriter()
        for _ in 0..<max(0, terms.count - 1) { w.u8(0x00); w.u8(0x00) } // AND
        terms.forEach { w.raw($0) }
        return w.bytes
    }
}

struct SearchResult: Identifiable, Hashable {
    var hash: [UInt8]
    var name: String
    var size: UInt64
    var sources: UInt32
    var completeSources: UInt32
    var type: String
    var ext: String
    var length: UInt32
    var bitrate: UInt32
    var codec: String
    var artist: String
    var clientID: UInt32
    var clientPort: UInt16

    var id: String { hash.hex }
    var sizeText: String { formatBytes(size) }
    var lengthText: String {
        guard length > 0 else { return "" }
        return length >= 3600
            ? String(format: "%d:%02d:%02d", length / 3600, (length / 60) % 60, length % 60)
            : String(format: "%d:%02d", length / 60, length % 60)
    }

    static func parse(_ r: inout ByteReader) throws -> SearchResult {
        let hash = try r.raw(16)
        let cid = try r.u32()
        let port = try r.u16()
        let tags = try Tag.readList(&r)
        var size = tags[id: ED2K.tagSize]?.uint ?? 0
        if let hi = tags[id: ED2K.tagSizeHi]?.uint { size |= hi << 32 }
        let name = tags[id: ED2K.tagName]?.string ?? "(unnamed)"
        var ext = tags[id: ED2K.tagFormat]?.string ?? ""
        if ext.isEmpty, let dot = name.lastIndex(of: ".") { ext = String(name[name.index(after: dot)...]).lowercased() }
        return SearchResult(
            hash: hash, name: name, size: size,
            sources: UInt32(tags[id: ED2K.tagSources]?.uint ?? 0),
            completeSources: UInt32(tags[id: ED2K.tagCompleteSources]?.uint ?? 0),
            type: tags[id: ED2K.tagType]?.string ?? "",
            ext: ext,
            length: UInt32(tags[id: ED2K.tagMediaLength]?.uint ?? 0),
            bitrate: UInt32(tags[id: ED2K.tagMediaBitrate]?.uint ?? 0),
            codec: tags[id: ED2K.tagMediaCodec]?.string ?? "",
            artist: tags[id: ED2K.tagMediaArtist]?.string ?? "",
            clientID: cid, clientPort: port)
    }
}

protocol ServerSessionDelegate: AnyObject {
    func serverConnected(_ s: ServerSession)
    func serverClosed(_ s: ServerSession, reason: String?)
    func serverLog(_ s: ServerSession, _ message: String)
    func serverStatus(_ s: ServerSession, users: UInt32, files: UInt32)
    func serverIdent(_ s: ServerSession, name: String, desc: String)
    func serverList(_ s: ServerSession, servers: [(String, UInt16)])
    func searchResults(_ s: ServerSession, results: [SearchResult], moreAvailable: Bool)
    func foundSources(_ s: ServerSession, hash: [UInt8], sources: [(UInt32, UInt16)])
    /// A peer that can't reach us (we are Low-ID) asks us to connect to it.
    func callbackRequested(_ s: ServerSession, ip: UInt32, port: UInt16)
}

/// One TCP session with an ed2k server.
final class ServerSession {
    enum State { case connecting, loggingIn, connected }

    let entry: ServerEntry
    weak var delegate: ServerSessionDelegate?
    private let conn: ED2KConnection
    private(set) var state: State = .connecting
    private(set) var clientID: UInt32 = 0
    private(set) var tcpFlags: UInt32 = 0
    private var keepAlive: Timer?
    private let userHash: [UInt8]
    private let nick: String
    private let listenPort: UInt16

    var isLowID: Bool { clientID < ED2K.lowIDLimit }
    var serverIP: UInt32 { ipValue(entry.host) ?? 0 }

    init(entry: ServerEntry, userHash: [UInt8], nick: String, listenPort: UInt16) {
        self.entry = entry
        self.userHash = userHash
        self.nick = nick
        self.listenPort = listenPort
        conn = ED2KConnection(host: entry.host, port: entry.port, packedProto: ED2K.protoEDonkey)
    }

    func start() {
        conn.onEvent = { [weak self] ev in
            guard let self = self else { return }
            switch ev {
            case .ready:
                self.state = .loggingIn
                self.sendLogin()
            case .closed(let reason):
                self.keepAlive?.invalidate()
                self.delegate?.serverClosed(self, reason: reason)
            }
        }
        conn.onPacket = { [weak self] p in self?.handle(p) }
        conn.start(connectTimeout: 15)
        // Servers that accept TCP but never assign an ID are useless.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self = self, self.state != .connected else { return }
            self.conn.close()
        }
    }

    func close() {
        keepAlive?.invalidate()
        conn.close()
    }

    private func sendLogin() {
        let p = Packet(ED2K.opLoginRequest) { w in
            w.raw(userHash)
            w.u32(0)
            w.u16(listenPort)
            Tag.writeList([
                Tag(ED2K.tagName, .string(nick)),
                Tag(ED2K.tagVersion, .uint(UInt64(ED2K.protocolVersion))),
                Tag(ED2K.tagPort, .uint(UInt64(listenPort))),
                // zlib | newtags | unicode | large files
                Tag(ED2K.tagServerFlags, .uint(0x0001 | 0x0008 | 0x0010 | 0x0100)),
                Tag(ED2K.tagEmuleVersion, .uint(UInt64(ED2K.emuleVersion))),
            ], &w)
        }
        conn.send(p)
    }

    func search(_ q: SearchQuery) {
        conn.send(Packet(ED2K.opSearchRequest, q.encode()))
    }

    func searchMore() {
        conn.send(Packet(ED2K.opQueryMoreResult))
    }

    func getSources(hash: [UInt8], size: UInt64) {
        let p = Packet(ED2K.opGetSources) { w in
            w.raw(hash)
            if size > UInt64(UInt32.max) { w.u32(0); w.u64(size) } else { w.u32(UInt32(size)) }
        }
        conn.send(p)
    }

    func requestCallback(lowID: UInt32) {
        conn.send(Packet(ED2K.opCallbackRequest) { $0.u32(lowID) })
    }

    private func offerEmptyFileList() {
        conn.send(Packet(ED2K.opOfferFiles) { $0.u32(0) })
    }

    private func handle(_ p: Packet) {
        if ProcessInfo.processInfo.environment["PANMULE_DEBUG"] != nil { print(String(format: "<< proto %02X op %02X len %d", p.proto, p.opcode, p.payload.count)) }
        guard p.proto == ED2K.protoEDonkey else { return }
        var r = p.reader
        do {
            switch p.opcode {
            case ED2K.opServerMessage:
                let msg = try r.string16()
                for line in msg.split(whereSeparator: \.isNewline) where !line.isEmpty {
                    delegate?.serverLog(self, String(line))
                }
            case ED2K.opIDChange:
                clientID = try r.u32()
                if r.remaining >= 4 { tcpFlags = try r.u32() }
                let wasConnected = state == .connected
                state = .connected
                if !wasConnected {
                    offerEmptyFileList()
                    conn.send(Packet(ED2K.opGetServerList))
                    keepAlive = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
                        self?.offerEmptyFileList()
                    }
                    delegate?.serverConnected(self)
                }
            case ED2K.opServerStatus:
                let users = try r.u32()
                let files = try r.u32()
                delegate?.serverStatus(self, users: users, files: files)
            case ED2K.opServerIdent:
                _ = try r.raw(16); _ = try r.u32(); _ = try r.u16()
                let tags = try Tag.readList(&r)
                delegate?.serverIdent(self, name: tags[id: ED2K.tagName]?.string ?? "",
                                      desc: tags[id: ED2K.tagDescription]?.string ?? "")
            case ED2K.opServerList:
                let n = Int(try r.u8())
                var list: [(String, UInt16)] = []
                for _ in 0..<n {
                    let ip = try r.u32(); let port = try r.u16()
                    list.append((ipString(ip), port))
                }
                delegate?.serverList(self, servers: list)
            case ED2K.opSearchResult:
                let n = try r.u32()
                var results: [SearchResult] = []
                for _ in 0..<n {
                    guard let res = try? SearchResult.parse(&r) else { break }
                    results.append(res)
                }
                let more = r.remaining >= 1 ? (try r.u8()) != 0 : false
                delegate?.searchResults(self, results: results, moreAvailable: more)
            case ED2K.opFoundSources, ED2K.opFoundSourcesObfu:
                let hash = try r.raw(16)
                let n = Int(try r.u8())
                var list: [(UInt32, UInt16)] = []
                for _ in 0..<n {
                    let id = try r.u32(); let port = try r.u16()
                    if p.opcode == ED2K.opFoundSourcesObfu {
                        let opts = try r.u8()
                        if opts & 0x80 != 0 { _ = try r.raw(16) }
                    }
                    list.append((id, port))
                }
                delegate?.foundSources(self, hash: hash, sources: list)
            case ED2K.opReject:
                delegate?.serverLog(self, "Server rejected the last command")
            case ED2K.opCallbackRequested:
                let ip = try r.u32()
                let port = try r.u16()
                delegate?.callbackRequested(self, ip: ip, port: port)
            case ED2K.opCallbackFail:
                break
            default:
                break
            }
        } catch {
            delegate?.serverLog(self, "Malformed packet 0x\(String(format: "%02X", p.opcode)): \(error)")
        }
    }
}

/// Parses an eMule server.met file.
func parseServerMet(_ data: [UInt8]) -> [ServerEntry] {
    var r = ByteReader(data)
    guard let header = try? r.u8(), header == 0x0E || header == 0xE0, let count = try? r.u32() else { return [] }
    var out: [ServerEntry] = []
    for _ in 0..<count {
        guard let ip = try? r.u32(), let port = try? r.u16(), let tags = try? Tag.readList(&r) else { break }
        var e = ServerEntry(host: ipString(ip), port: port, name: tags[id: ED2K.tagName]?.string ?? ipString(ip))
        e.desc = tags[id: ED2K.tagDescription]?.string ?? ""
        e.users = UInt32(tags[name: "users"]?.uint ?? tags[id: 0x87]?.uint ?? 0)
        e.files = UInt32(tags[name: "files"]?.uint ?? tags[id: 0x88]?.uint ?? 0)
        out.append(e)
    }
    return out
}
