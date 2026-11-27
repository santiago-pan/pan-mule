import Foundation

/// Our identity as presented to peers.
struct LocalIdentity {
    var userHash: [UInt8]
    var nick: String
    var port: UInt16
    var clientID: UInt32
    var serverIP: UInt32
    var serverPort: UInt16
}

/// One TCP session with another client, used to download a single file.
final class PeerSession {
    let conn: ED2KConnection
    let incoming: Bool
    weak var engine: Engine?
    private(set) var download: Download?
    private(set) var source: Source?

    private var helloDone = false
    private var fileRequested = false
    private var accepted = false
    private(set) var peerHash: [UInt8]?
    private(set) var peerID: UInt32 = 0
    private(set) var peerPort: UInt16 = 0
    private var peerSupportsLarge = false
    /// Blocks asked for in REQUESTPARTS, with bytes received so far.
    private var outstanding: [Int] = []
    private var received: [Int: UInt64] = [:]
    private var lastActivity = Date()
    private var watchdog: Timer?
    private(set) var isClosed = false

    var remoteIP: String { conn.remoteHost }

    /// Outgoing session to a known source.
    init(engine: Engine, download: Download, source: Source) {
        self.engine = engine
        self.download = download
        self.source = source
        incoming = false
        conn = ED2KConnection(host: ipString(source.clientID), port: source.port, packedProto: ED2K.protoEMule)
    }

    /// Session started by a remote peer (server callback or a queued upload slot opening).
    init(engine: Engine, incoming nw: ED2KConnection) {
        self.engine = engine
        incoming = true
        conn = nw
    }

    func start() {
        conn.onEvent = { [weak self] ev in
            guard let self = self else { return }
            switch ev {
            case .ready:
                self.lastActivity = Date()
                if !self.incoming {
                    self.source?.state = .handshaking
                    self.sendHello(answer: false)
                }
            case .closed(let reason):
                self.didClose(reason)
            }
        }
        conn.onPacket = { [weak self] p in
            self?.lastActivity = Date()
            self?.handle(p)
        }
        conn.start(connectTimeout: 20)
        watchdog = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.checkTimeout() }
    }

    func close() {
        conn.close()
    }

    private func checkTimeout() {
        let idle = Date().timeIntervalSince(lastActivity)
        if accepted && !outstanding.isEmpty && idle > 60 { close(); return }
        if !helloDone && idle > 40 { close(); return }
        if incoming && download == nil && idle > 30 { close(); return }
        if let s = source, s.state == .handshaking && idle > 60 { close(); return }
        // eMule drops idle queued connections itself; give up on ours after 15 minutes.
        if let s = source, s.state == .queued && idle > 900 { close() }
    }

    private func didClose(_ reason: String?) {
        guard !isClosed else { return }
        isClosed = true
        watchdog?.invalidate()
        if let d = download { d.releaseBlocks(outstanding) }
        outstanding = []
        received = [:]
        engine?.sessionClosed(self, helloDone: helloDone, reason: reason)
        if let s = source, s.session === self { s.session = nil }
    }

    // MARK: sending

    private func helloPayload(_ w: inout ByteWriter) {
        guard let me = engine?.identity else { return }
        w.raw(me.userHash)
        w.u32(me.clientID)
        w.u16(me.port)
        Tag.writeList([
            Tag(ED2K.tagName, .string(me.nick)),
            Tag(ED2K.tagVersion, .uint(UInt64(ED2K.protocolVersion))),
            Tag(ED2K.tagEmuleVersion, .uint(UInt64(ED2K.emuleVersion))),
            // Unicode support only; no compression, secure ident, source exchange or extended requests.
            Tag(ED2K.tagEmuleMisc1, .uint(UInt64(1) << 28)),
            // Large file (>4 GB) support.
            Tag(ED2K.tagEmuleMisc2, .uint(UInt64(1) << 4)),
        ], &w)
        w.u32(me.serverIP)
        w.u16(me.serverPort)
    }

    private func sendHello(answer: Bool) {
        if answer {
            conn.send(Packet(ED2K.opHelloAnswer) { helloPayload(&$0) })
        } else {
            conn.send(Packet(ED2K.opHello) { w in w.u8(16); helloPayload(&w) })
        }
    }

    private func requestFile() {
        guard let d = download, !fileRequested else { return }
        fileRequested = true
        source?.state = .handshaking
        conn.send(Packet(ED2K.opRequestFilename, d.hash))
        conn.send(Packet(ED2K.opSetReqFileID, d.hash))
    }

    private func requestBlocks() {
        guard let d = download, let s = source, accepted, d.isActive else { return }
        let want = 3 - outstanding.count
        guard want > 0 else { return }
        let picked = d.pickBlocks(peerParts: s.partStatus, count: want, exclude: Set(outstanding))
        guard !picked.isEmpty else {
            if outstanding.isEmpty {
                // Nothing left that this peer can give us.
                s.state = d.status == .completed ? .idle : .noNeededParts
                close()
            }
            return
        }
        outstanding += picked
        let ranges = picked.map { d.blockRange($0) }
        let large = d.size > UInt64(UInt32.max)
        let p = Packet(large ? ED2K.opRequestPartsI64 : ED2K.opRequestParts,
                       proto: large ? ED2K.protoEMule : ED2K.protoEDonkey) { w in
            w.raw(d.hash)
            for k in 0..<3 { let v = k < ranges.count ? ranges[k].lowerBound : 0; large ? w.u64(v) : w.u32(UInt32(v)) }
            for k in 0..<3 { let v = k < ranges.count ? ranges[k].upperBound : 0; large ? w.u64(v) : w.u32(UInt32(v)) }
        }
        conn.send(p)
    }

    // MARK: receiving

    private func handle(_ p: Packet) {
        var r = p.reader
        do {
            if p.proto == ED2K.protoEDonkey {
                try handleEDonkey(p.opcode, &r)
            } else if p.proto == ED2K.protoEMule {
                try handleEMule(p.opcode, &r)
            }
        } catch {
            engine?.log("Peer \(conn.remoteHost): bad packet 0x\(String(format: "%02X", p.opcode)) (\(error))")
            close()
        }
    }

    private func parseHello(_ r: inout ByteReader, hasHashLength: Bool) throws {
        if hasHashLength { _ = try r.u8() }
        peerHash = try r.raw(16)
        peerID = try r.u32()
        peerPort = try r.u16()
        let tags = try Tag.readList(&r)
        let nick = tags[id: ED2K.tagName]?.string ?? ""
        if let misc2 = tags[id: ED2K.tagEmuleMisc2]?.uint { peerSupportsLarge = misc2 & (1 << 4) != 0 }
        var software = "eDonkey"
        if let v = tags[id: ED2K.tagEmuleVersion]?.uint {
            let names: [UInt64: String] = [0: "eMule", 1: "cDonkey", 2: "xMule", 3: "aMule", 4: "Shareaza", 5: "eMule+", 10: "MLDonkey", 20: "lphant"]
            software = "\(names[(v >> 24) & 0xFF] ?? "eMule compatible") \((v >> 17) & 0x7F).\(String(format: "%02d", (v >> 10) & 0x7F))"
        }
        source?.nick = nick
        source?.software = software
        source?.userHash = peerHash
        helloDone = true
    }

    private func handleEDonkey(_ op: UInt8, _ r: inout ByteReader) throws {
        switch op {
        case ED2K.opHello:
            try parseHello(&r, hasHashLength: true)
            sendHello(answer: true)
            if incoming && download == nil {
                guard let match = engine?.matchIncoming(self) else { return }
                attach(download: match.0, source: match.1)
            }
            requestFile()

        case ED2K.opHelloAnswer:
            try parseHello(&r, hasHashLength: false)
            requestFile()

        case ED2K.opReqFilenameAnswer:
            _ = try r.raw(16)
            let name = try r.string16()
            if let s = source, s.nick.isEmpty { s.nick = name }

        case ED2K.opFileReqAnsNoFile:
            source?.state = .noFile
            close()

        case ED2K.opFileStatus:
            guard let d = download, let s = source else { return }
            _ = try r.raw(16)
            let count = Int(try r.u16())
            var parts: [Bool]
            if count == 0 {
                parts = [Bool](repeating: true, count: d.partCount) // complete source
            } else {
                let bits = try r.raw((count + 7) / 8)
                parts = (0..<count).map { bits[$0 / 8] & (1 << UInt8($0 % 8)) != 0 }
            }
            s.partStatus = parts
            guard d.peerHasNeededParts(parts) else {
                s.state = .noNeededParts
                close()
                return
            }
            if d.needsHashset { conn.send(Packet(ED2K.opHashSetRequest, d.hash)) }
            if accepted {
                s.state = .downloading
                requestBlocks()
            } else {
                conn.send(Packet(ED2K.opStartUploadReq, d.hash))
            }

        case ED2K.opHashSetAnswer:
            guard let d = download else { return }
            _ = try r.raw(16)
            let n = Int(try r.u16())
            let hashes = try (0..<n).map { _ in try r.raw(16) }
            if d.needsHashset && !d.setHashset(hashes) {
                engine?.log("Peer \(conn.remoteHost) sent an invalid hashset for \(d.name)")
            }

        case ED2K.opAcceptUploadReq:
            accepted = true
            if let s = source, s.partStatus != nil {
                s.state = .downloading
                s.queueRank = 0
                requestBlocks()
            } else {
                requestFile() // need the part map first; FILESTATUS will start requests
            }

        case ED2K.opQueueRank:
            let rank = try r.u32()
            source?.state = .queued
            source?.queueRank = rank

        case ED2K.opSendingPart:
            let hash = try r.raw(16)
            let start = UInt64(try r.u32())
            let end = UInt64(try r.u32())
            receiveData(hash: hash, start: start, end: end, data: r.rest())

        case ED2K.opOutOfPartReqs, ED2K.opCancelTransfer:
            // Upload slot ended: go back to the queue.
            accepted = false
            if let d = download { d.releaseBlocks(outstanding) }
            outstanding = []
            received = [:]
            source?.state = .queued
            if let d = download, d.isActive { conn.send(Packet(ED2K.opStartUploadReq, d.hash)) }

        case ED2K.opRequestFilename, ED2K.opSetReqFileID:
            // The peer wants something from us; we share nothing.
            if r.remaining >= 16 {
                let hash = try r.raw(16)
                if hash != download?.hash { conn.send(Packet(ED2K.opFileReqAnsNoFile, hash)) }
            }

        default:
            break
        }
    }

    private func handleEMule(_ op: UInt8, _ r: inout ByteReader) throws {
        switch op {
        case ED2K.opEmuleInfo:
            conn.send(Packet(ED2K.opEmuleInfoAnswer, proto: ED2K.protoEMule) { w in
                w.u8(0x40); w.u8(0x01); w.u32(0)
            })
        case ED2K.opQueueRanking:
            let rank = try r.u16()
            source?.state = .queued
            source?.queueRank = UInt32(rank)
        case ED2K.opSendingPartI64:
            let hash = try r.raw(16)
            let start = try r.u64()
            let end = try r.u64()
            receiveData(hash: hash, start: start, end: end, data: r.rest())
        default:
            break
        }
    }

    private func receiveData(hash: [UInt8], start: UInt64, end: UInt64, data: [UInt8]) {
        guard let d = download, let s = source, hash == d.hash, end > start,
              UInt64(data.count) == end - start else { return }
        s.state = .downloading
        d.write(offset: start, data: data)
        s.downloaded += UInt64(data.count)
        s.bytesThisTick += UInt64(data.count)
        let range = start..<end
        for i in outstanding {
            let br = d.blockRange(i)
            let lo = max(br.lowerBound, range.lowerBound), hi = min(br.upperBound, range.upperBound)
            if lo < hi { received[i, default: 0] += hi - lo }
        }
        let finished = outstanding.filter { received[$0, default: 0] >= UInt64(d.blockRange($0).count) }
        if !finished.isEmpty {
            outstanding.removeAll { finished.contains($0) }
            for i in finished {
                received[i] = nil
                d.blockCompleted(i)
            }
            if d.status == .completed { return }
            requestBlocks()
        }
    }

    /// Binds an incoming session to the download and source it belongs to.
    func attach(download: Download, source: Source) {
        self.download = download
        self.source = source
        if let old = source.session, old !== self { old.close() }
        source.session = self
        source.state = .handshaking
        source.failures = 0
    }
}
