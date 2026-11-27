import Foundation
import Darwin

// MARK: - IDs

/// 128-bit Kademlia ID, stored big-endian (the same byte order as an MD4 hash).
/// eMule puts these on the wire as four 32-bit little-endian words, most significant word first.
struct KadID: Hashable, Comparable {
    let be: [UInt8]

    init(be: [UInt8]) { precondition(be.count == 16); self.be = be }
    init(wire: [UInt8]) { be = KadID.swapWords(wire) }

    static func random() -> KadID { KadID(be: (0..<16).map { _ in UInt8.random(in: 0...255) }) }

    var wire: [UInt8] { KadID.swapWords(be) }
    var hex: String { be.hex }

    func distance(to other: KadID) -> KadID { KadID(be: zip(be, other.be).map { $0 ^ $1 }) }

    static func < (a: KadID, b: KadID) -> Bool { a.be.lexicographicallyPrecedes(b.be) }

    private static func swapWords(_ b: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for w in 0..<4 { for i in 0..<4 { out[w * 4 + i] = b[w * 4 + 3 - i] } }
        return out
    }
}

/// Kad IPs are kept in host order: a.b.c.d has `a` in the high byte.
func kadIPString(_ v: UInt32) -> String { "\(v >> 24).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)" }

/// Kad keyword hash: MD4 of the lowercased UTF-8 word.
func kadKeywordID(_ word: String) -> KadID { KadID(be: md4(Array(word.lowercased().utf8))) }

/// Splits a query the way eMule does and picks the word to look up (the longest; Kad needs at least 3 bytes).
func kadKeywords(_ text: String) -> [String] {
    let separators = CharacterSet(charactersIn: " ()[]{}<>,._-!?:;\\/\"+&'#*~|@=%$^`\t\n")
    return text.lowercased().components(separatedBy: separators).filter { $0.utf8.count >= 3 }
}

// MARK: - Contacts

final class KadContact: Identifiable {
    let id: KadID
    var ip: UInt32
    var udpPort: UInt16
    var tcpPort: UInt16
    var version: UInt8
    var lastSeen: Date?
    var lastQueried: Date?
    var failures = 0

    init(id: KadID, ip: UInt32, udpPort: UInt16, tcpPort: UInt16, version: UInt8) {
        self.id = id; self.ip = ip; self.udpPort = udpPort; self.tcpPort = tcpPort; self.version = version
    }

    var endpointKey: UInt64 { UInt64(ip) << 16 | UInt64(udpPort) }

    static func read(_ r: inout ByteReader) throws -> KadContact {
        let id = KadID(wire: try r.raw(16))
        let ip = try r.u32()
        let udp = try r.u16()
        let tcp = try r.u16()
        let version = try r.u8()
        return KadContact(id: id, ip: ip, udpPort: udp, tcpPort: tcp, version: version)
    }

    /// Public, routable IPv4 address with a usable port.
    var isUsable: Bool {
        let a = ip >> 24, b = (ip >> 16) & 0xFF
        if udpPort == 0 || a == 0 || a == 10 || a == 127 || a >= 224 { return false }
        if a == 172 && (16...31).contains(b) { return false }
        if a == 192 && b == 168 { return false }
        if a == 169 && b == 254 { return false }
        if a == 100 && (64...127).contains(b) { return false }
        return true
    }
}

/// Reads an eMule nodes.dat (all known versions) into contacts.
func parseNodesDat(_ data: [UInt8]) -> [KadContact] {
    var r = ByteReader(data)
    guard var count = try? r.u32() else { return [] }
    var version: UInt32 = 0
    if count == 0 {
        guard let v = try? r.u32() else { return [] }
        version = v
        if version == 3 { _ = try? r.u32() } // bootstrap edition
        guard let c = try? r.u32() else { return [] }
        count = c
    }
    var out: [KadContact] = []
    for _ in 0..<min(count, 50_000) {
        guard let raw = try? r.raw(16), let ip = try? r.u32(), let udp = try? r.u16(),
              let tcp = try? r.u16(), let ver = try? r.u8() else { break }
        if version == 2 {
            guard (try? r.skip(9)) != nil else { break } // UDP key (8) + verified flag (1)
        }
        // Version 0/1 files store a contact "type" instead of a Kad version; assume Kad 2.
        let kadVersion: UInt8 = version >= 2 ? ver : 8
        let c = KadContact(id: KadID(wire: raw), ip: ip, udpPort: udp, tcpPort: tcp, version: kadVersion)
        if c.isUsable && c.version >= 2 { out.append(c) }
    }
    return out
}

func writeNodesDat(_ contacts: [KadContact]) -> [UInt8] {
    var w = ByteWriter()
    w.u32(0); w.u32(2); w.u32(UInt32(contacts.count))
    for c in contacts {
        w.raw(c.id.wire); w.u32(c.ip); w.u16(c.udpPort); w.u16(c.tcpPort); w.u8(c.version)
        w.u32(0); w.u32(0); w.u8(c.lastSeen != nil ? 1 : 0)
    }
    return w.bytes
}

// MARK: - Lookups

/// One iterative Kademlia lookup that ends in search requests to the nodes closest to the target.
final class KadLookup {
    enum Kind {
        case keyword(String)
        case sources(size: UInt64)
    }

    let target: KadID
    let kind: Kind
    let started = Date()
    let duration: TimeInterval
    var candidates: [KadID: KadContact] = [:]
    var queried: [KadID: Date] = [:]
    var responded: Set<KadID> = []
    var searched: Set<KadID> = []
    var answers = 0
    var finished = false

    var onKeywordResults: (([SearchResult]) -> Void)?
    var onSources: (([(UInt32, UInt16)]) -> Void)?
    var onFinish: (() -> Void)?

    init(target: KadID, kind: Kind, duration: TimeInterval) {
        self.target = target; self.kind = kind; self.duration = duration
    }

    func closest(_ ids: some Sequence<KadID>, limit: Int) -> [KadID] {
        Array(ids.sorted { $0.distance(to: target) < $1.distance(to: target) }.prefix(limit))
    }
}

// MARK: - Node

/// A minimal Kad 2 client: it bootstraps, keeps a contact list, and runs keyword and source lookups.
/// It never stores or publishes anything and tells peers it is firewalled.
final class KadNode {
    enum State: Equatable { case stopped, noContacts, bootstrapping, connected }

    static let version: UInt8 = 8
    static let header: UInt8 = 0xE4
    static let packedHeader: UInt8 = 0xE5

    // Kad 2 opcodes
    static let opBootstrapReq: UInt8 = 0x01
    static let opBootstrapRes: UInt8 = 0x09
    static let opHelloReq: UInt8 = 0x11
    static let opHelloRes: UInt8 = 0x19
    static let opReq: UInt8 = 0x21
    static let opRes: UInt8 = 0x29
    static let opSearchKeyReq: UInt8 = 0x33
    static let opSearchSourceReq: UInt8 = 0x34
    static let opSearchRes: UInt8 = 0x3B
    static let opPing: UInt8 = 0x60
    static let opPong: UInt8 = 0x61

    let selfID: KadID
    private(set) var state: State = .stopped
    private(set) var contacts: [KadID: KadContact] = [:]
    private var byEndpoint: [UInt64: KadContact] = [:]
    private var lookups: [KadID: KadLookup] = [:]
    private var sock: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var timer: Timer?
    private var lastBootstrap = Date.distantPast
    private(set) var boundPort: UInt16 = 0
    private let storeURL: URL
    var tcpPort: UInt16 = 4662
    var onChange: (() -> Void)?
    var onLog: ((String) -> Void)?

    var aliveCount: Int {
        let cutoff = Date().addingTimeInterval(-15 * 60)
        return contacts.values.filter { ($0.lastSeen ?? .distantPast) > cutoff }.count
    }
    var activeLookups: Int { lookups.values.filter { !$0.finished }.count }

    init(selfID: KadID, storeURL: URL) {
        self.selfID = selfID
        self.storeURL = storeURL
    }

    // MARK: lifecycle

    func start(port: UInt16) {
        guard sock < 0 else { return }
        sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { onLog?("Kad: cannot create UDP socket"); return }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        if !bind(port: port) && !bind(port: 0) {
            onLog?("Kad: cannot bind a UDP port"); Darwin.close(sock); sock = -1; return
        }
        _ = fcntl(sock, F_SETFL, fcntl(sock, F_GETFL) | O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: sock, queue: .main)
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.resume()
        readSource = src
        if let data = try? Data(contentsOf: storeURL) { addContacts(parseNodesDat([UInt8](data))) }
        state = contacts.isEmpty ? .noContacts : .bootstrapping
        onLog?("Kad: UDP port \(boundPort), \(contacts.count) known contacts")
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        bootstrap()
        onChange?()
    }

    func stop() {
        save()
        timer?.invalidate(); timer = nil
        readSource?.cancel(); readSource = nil
        if sock >= 0 { Darwin.close(sock); sock = -1 }
        lookups.values.forEach { $0.finished = true }
        lookups = [:]
        state = .stopped
        onChange?()
    }

    private func bind(port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else { return false }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(sock, $0, &len) }
        }
        boundPort = UInt16(bigEndian: bound.sin_port)
        return true
    }

    // MARK: contacts

    @discardableResult
    func addContacts(_ list: [KadContact]) -> Int {
        var added = 0
        for c in list where c.isUsable && c.id != selfID {
            if let existing = contacts[c.id] {
                existing.ip = c.ip; existing.udpPort = c.udpPort; existing.tcpPort = c.tcpPort
                continue
            }
            if let other = byEndpoint[c.endpointKey], other.id != c.id { contacts[other.id] = nil }
            contacts[c.id] = c
            byEndpoint[c.endpointKey] = c
            added += 1
        }
        if added > 0 && state == .noContacts { state = .bootstrapping; onChange?() }
        return added
    }

    func importNodesDat(_ data: Data) -> Int {
        let n = addContacts(parseNodesDat([UInt8](data)))
        if n > 0 { bootstrap(force: true); save() }
        return n
    }

    func save() {
        let ranked = contacts.values.sorted { ($0.lastSeen ?? .distantPast) > ($1.lastSeen ?? .distantPast) }
        let keep = ranked.filter { $0.failures < 3 }.prefix(2000)
        guard !keep.isEmpty else { return }
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(writeNodesDat(Array(keep))).write(to: storeURL, options: .atomic)
    }

    /// Asks a handful of contacts for their neighbours to learn who is online.
    func bootstrap(force: Bool = false) {
        guard sock >= 0, force || Date().timeIntervalSince(lastBootstrap) > 20 else { return }
        lastBootstrap = Date()
        let fresh = contacts.values.filter { $0.failures < 3 }
        let recent = fresh.filter { $0.lastSeen != nil }.shuffled().prefix(10)
        let untried = fresh.filter { $0.lastSeen == nil && $0.lastQueried == nil }.shuffled().prefix(20)
        for c in recent + untried {
            c.lastQueried = Date()
            send(Self.opBootstrapReq, [], to: c)
        }
        // A random self-lookup spreads our contacts across the ID space.
        if !lookupsContain(selfID) { _ = startLookup(target: KadID.random(), kind: .sources(size: 0), duration: 12) }
    }

    private func lookupsContain(_ id: KadID) -> Bool { lookups[id] != nil }

    /// Bootstraps from a single node given by address (e.g. a friend's eMule).
    func bootstrap(ip: UInt32, port: UInt16) {
        if state == .noContacts { state = .bootstrapping; onChange?() }
        send(Self.opBootstrapReq, [], ip: ip, port: port)
    }

    var liveContacts: [KadContact] {
        contacts.values.filter { $0.lastSeen != nil }.sorted { ($0.lastSeen ?? .distantPast) > ($1.lastSeen ?? .distantPast) }
    }

    // MARK: searches

    /// Keyword search. Results arrive in batches; `onFinish` fires when the lookup ends.
    func searchKeyword(_ text: String, onResults: @escaping ([SearchResult]) -> Void, onFinish: @escaping () -> Void) -> Bool {
        guard let word = kadKeywords(text).max(by: { $0.utf8.count < $1.utf8.count }) else { return false }
        let l = startLookup(target: kadKeywordID(word), kind: .keyword(word), duration: 30)
        l.onKeywordResults = onResults
        l.onFinish = onFinish
        return true
    }

    func searchSources(hash: [UInt8], size: UInt64, onSources: @escaping ([(UInt32, UInt16)]) -> Void) {
        let l = startLookup(target: KadID(be: hash), kind: .sources(size: size), duration: 30)
        l.onSources = onSources
    }

    private func startLookup(target: KadID, kind: KadLookup.Kind, duration: TimeInterval) -> KadLookup {
        lookups[target]?.finished = true
        let l = KadLookup(target: target, kind: kind, duration: duration)
        let usable = contacts.values.filter { $0.failures < 3 }
        for id in l.closest(usable.map(\.id), limit: 50) { l.candidates[id] = contacts[id] }
        lookups[target] = l
        step(l)
        return l
    }

    private func step(_ l: KadLookup) {
        let now = Date()
        let inFlight = l.queried.filter { !l.responded.contains($0.key) && now.timeIntervalSince($0.value) < 3 }.count
        var budget = max(0, 4 - inFlight)
        // Ask the closest nodes we haven't asked yet for nodes even closer to the target.
        for id in l.closest(l.candidates.keys.filter { l.queried[$0] == nil }, limit: 8) where budget > 0 {
            guard let c = l.candidates[id] else { continue }
            l.queried[id] = now
            c.lastQueried = now
            var w = ByteWriter()
            w.u8(0x0B) // FIND_NODE: up to 11 contacts
            w.raw(l.target.wire)
            w.raw(c.id.wire)
            send(Self.opReq, w.bytes, to: c)
            budget -= 1
        }
        // After a few seconds, also send the actual search to the closest nodes that answered.
        if now.timeIntervalSince(l.started) > 4 {
            for id in l.closest(l.responded, limit: 6) where !l.searched.contains(id) {
                if let c = l.candidates[id] { sendSearch(l, to: c) }
            }
        }
    }

    private func sendSearch(_ l: KadLookup, to c: KadContact) {
        guard !l.searched.contains(c.id) else { return }
        l.searched.insert(c.id)
        var w = ByteWriter()
        w.raw(l.target.wire)
        switch l.kind {
        case .keyword:
            w.u16(0) // start position 0, no extra search terms
            send(Self.opSearchKeyReq, w.bytes, to: c)
        case .sources(let size):
            guard size > 0 else { return } // routing-only lookup
            w.u16(0)
            w.u64(size)
            send(Self.opSearchSourceReq, w.bytes, to: c)
        }
    }

    private func tick() {
        let now = Date()
        for l in lookups.values where !l.finished {
            if now.timeIntervalSince(l.started) > l.duration {
                l.finished = true
                l.onFinish?()
            } else {
                step(l)
            }
        }
        lookups = lookups.filter { !$0.value.finished }
        // Contacts that never answered several queries are dropped from the routing set.
        for c in contacts.values where c.lastQueried.map({ now.timeIntervalSince($0) > 5 }) == true
            && (c.lastSeen ?? .distantPast) < c.lastQueried! {
            c.failures += 1
            c.lastQueried = nil
        }
        let alive = aliveCount
        let newState: State = contacts.isEmpty ? .noContacts : (alive >= 5 ? .connected : .bootstrapping)
        if alive < 30 { bootstrap() }
        if newState != state { state = newState; onLog?(state == .connected ? "Kad: connected (\(alive) live contacts)" : "Kad: \(state)") }
        if Int(now.timeIntervalSince1970) % 300 == 0 { save() }
        onChange?()
    }

    // MARK: networking

    private func send(_ opcode: UInt8, _ payload: [UInt8], to c: KadContact) {
        send(opcode, payload, ip: c.ip, port: c.udpPort)
    }

    private func send(_ opcode: UInt8, _ payload: [UInt8], ip: UInt32, port: UInt16) {
        guard sock >= 0 else { return }
        var packet = [Self.header, opcode]
        packet += payload
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = ip.bigEndian
        _ = packet.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(sock, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 65536)
        while sock >= 0 {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { b in
                withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(sock, b.baseAddress, b.count, 0, $0, &len) }
                }
            }
            guard n > 0 else { return }
            let ip = UInt32(bigEndian: from.sin_addr.s_addr)
            let port = UInt16(bigEndian: from.sin_port)
            handle(Array(buf[0..<n]), ip: ip, port: port)
        }
    }

    private func handle(_ data: [UInt8], ip: UInt32, port: UInt16) {
        guard data.count >= 2 else { return }
        var payload: [UInt8]
        if data[0] == Self.header {
            payload = Array(data[2...])
        } else if data[0] == Self.packedHeader {
            guard let p = zlibInflate(Array(data[2...])) else { return }
            payload = p
        } else {
            return // obfuscated or not Kad
        }
        let opcode = data[1]
        let sender = byEndpoint[UInt64(ip) << 16 | UInt64(port)]
        sender?.lastSeen = Date()
        sender?.failures = 0
        var r = ByteReader(payload)
        do {
            switch opcode {
            case Self.opBootstrapRes:
                let id = KadID(wire: try r.raw(16))
                let tcp = try r.u16()
                let ver = try r.u8()
                markAlive(id: id, ip: ip, udpPort: port, tcpPort: tcp, version: ver)
                let n = Int(try r.u16())
                var list: [KadContact] = []
                for _ in 0..<n { list.append(try KadContact.read(&r)) }
                addContacts(list.filter { $0.version >= 2 })

            case Self.opRes:
                let target = KadID(wire: try r.raw(16))
                let n = Int(try r.u8())
                var list: [KadContact] = []
                for _ in 0..<n { list.append(try KadContact.read(&r)) }
                let usable = list.filter { $0.version >= 2 && $0.isUsable && $0.id != selfID }
                addContacts(usable)
                if let l = lookups[target], !l.finished, let s = sender {
                    l.responded.insert(s.id)
                    l.candidates[s.id] = s
                    for c in usable where l.candidates[c.id] == nil { l.candidates[c.id] = contacts[c.id] ?? c }
                    // Within eMule's search tolerance (top 8 bits of the distance are zero): search right away.
                    if s.id.distance(to: target).be[0] == 0 { sendSearch(l, to: s) }
                    step(l)
                }

            case Self.opSearchRes:
                _ = try r.raw(16) // sender id
                let target = KadID(wire: try r.raw(16))
                let n = Int(try r.u16())
                guard let l = lookups[target] else { return }
                var keyword: [SearchResult] = []
                var sources: [(UInt32, UInt16)] = []
                for _ in 0..<n {
                    let answer = KadID(wire: try r.raw(16))
                    let tagCount = Int(try r.u8())
                    var tags: [Tag] = []
                    for _ in 0..<tagCount { tags.append(try Tag.read(&r)) }
                    switch l.kind {
                    case .keyword:
                        if let res = kadSearchResult(hash: answer.be, tags: tags) { keyword.append(res) }
                    case .sources:
                        if let s = kadSource(tags: tags) { sources.append(s) }
                    }
                }
                l.answers += n
                if !keyword.isEmpty { l.onKeywordResults?(keyword) }
                if !sources.isEmpty { l.onSources?(sources) }

            case Self.opHelloReq:
                // Answer politely so we stay reachable for replies; we flag ourselves as firewalled.
                let id = KadID(wire: try r.raw(16))
                let tcp = try r.u16()
                let ver = try r.u8()
                markAlive(id: id, ip: ip, udpPort: port, tcpPort: tcp, version: ver)
                send(Self.opHelloRes, helloPayload(), ip: ip, port: port)

            case Self.opPing:
                var w = ByteWriter(); w.u16(port)
                send(Self.opPong, w.bytes, ip: ip, port: port)

            default:
                break
            }
        } catch {
            // Malformed packet from a peer: ignore it.
        }
    }

    private func helloPayload() -> [UInt8] {
        var w = ByteWriter()
        w.raw(selfID.wire)
        w.u16(tcpPort)
        w.u8(Self.version)
        w.u8(1)
        Tag(0xF2, .uint(0x03)).write(&w) // misc options: UDP and TCP firewalled
        return w.bytes
    }

    private func markAlive(id: KadID, ip: UInt32, udpPort: UInt16, tcpPort: UInt16, version: UInt8) {
        guard version >= 2 else { return }
        if contacts[id] == nil {
            addContacts([KadContact(id: id, ip: ip, udpPort: udpPort, tcpPort: tcpPort, version: version)])
        }
        if let c = contacts[id] {
            c.lastSeen = Date(); c.failures = 0; c.version = version
        }
    }
}

// MARK: - Result parsing

private func tagUInt64(_ t: Tag?) -> UInt64? {
    guard let t = t else { return nil }
    switch t.value {
    case .uint(let v): return v
    case .blob(let b) where b.count <= 8:
        return b.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
    default: return nil
    }
}

func kadSearchResult(hash: [UInt8], tags: [Tag]) -> SearchResult? {
    guard let name = tags[id: ED2K.tagName]?.string, let size = tagUInt64(tags[id: ED2K.tagSize]), size > 0 else { return nil }
    var ext = tags[id: ED2K.tagFormat]?.string ?? ""
    if ext.isEmpty, let dot = name.lastIndex(of: ".") { ext = String(name[name.index(after: dot)...]).lowercased() }
    return SearchResult(
        hash: hash, name: name, size: size,
        sources: UInt32(clamping: tagUInt64(tags[id: ED2K.tagSources]) ?? 0),
        completeSources: UInt32(clamping: tagUInt64(tags[id: ED2K.tagCompleteSources]) ?? 0),
        type: tags[id: ED2K.tagType]?.string ?? "",
        ext: ext,
        length: UInt32(clamping: tagUInt64(tags[id: ED2K.tagMediaLength]) ?? 0),
        bitrate: UInt32(clamping: tagUInt64(tags[id: ED2K.tagMediaBitrate]) ?? 0),
        codec: tags[id: ED2K.tagMediaCodec]?.string ?? "",
        artist: tags[id: ED2K.tagMediaArtist]?.string ?? "",
        clientID: 0, clientPort: 0)
}

/// Turns a Kad source entry into an ed2k-style (clientID, TCP port), skipping firewalled sources.
func kadSource(tags: [Tag]) -> (UInt32, UInt16)? {
    let type = tagUInt64(tags[id: 0xFF]) ?? 0
    guard type == 1 || type == 4, let ip = tagUInt64(tags[id: 0xFE]), let port = tagUInt64(tags[id: 0xFD]),
          ip != 0, port != 0 else { return nil }
    return (UInt32(truncatingIfNeeded: ip).byteSwapped, UInt16(truncatingIfNeeded: port))
}
