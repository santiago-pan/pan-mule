import Foundation

enum SourceState: String {
    case idle = "Waiting"
    case connecting = "Connecting"
    case waitingCallback = "Callback requested"
    case handshaking = "Asking"
    case queued = "On queue"
    case downloading = "Downloading"
    case noNeededParts = "No needed parts"
    case noFile = "File not found"
    case failed = "Unreachable"
    case lowIDUnreachable = "Low-ID (unreachable)"
}

/// A peer known to have (part of) a file.
final class Source: Identifiable {
    let key: String
    var clientID: UInt32
    var port: UInt16
    var state: SourceState = .idle
    var nextTry = Date()
    var failures = 0
    var userHash: [UInt8]?
    var nick = ""
    var software = ""
    var queueRank: UInt32 = 0
    var partStatus: [Bool]?
    var session: PeerSession?
    var downloaded: UInt64 = 0
    var rate: Double = 0
    var bytesThisTick: UInt64 = 0
    var callbackDeadline: Date?

    var id: String { key }
    var isLowID: Bool { clientID < ED2K.lowIDLimit }
    var ip: String? { isLowID ? nil : ipString(clientID) }
    var address: String { isLowID ? "Low-ID \(clientID)" : "\(ipString(clientID)):\(port)" }

    init(clientID: UInt32, port: UInt16) {
        self.clientID = clientID
        self.port = port
        key = clientID >= ED2K.lowIDLimit ? "\(ipString(clientID)):\(port)" : "L\(clientID)"
    }

    var stateText: String {
        switch state {
        case .queued: return queueRank > 0 ? "On queue (rank \(queueRank))" : "On queue"
        default: return state.rawValue
        }
    }
}

private struct PartMeta: Codable {
    var name: String
    var size: UInt64
    var hash: String
    var done: String          // base64 bitmap of finished blocks
    var partHashes: [String]?
    var paused: Bool
    var sources: [String]?
    var added: Date?
}

/// A file being downloaded: block bookkeeping, part verification and storage.
final class Download: ObservableObject, Identifiable {
    enum Status: String { case downloading = "Downloading", paused = "Paused", completed = "Completed", failed = "Error" }

    let hash: [UInt8]
    let size: UInt64
    @Published var name: String
    @Published var status: Status = .downloading
    @Published private(set) var completedBytes: UInt64 = 0
    @Published private(set) var rate: Double = 0
    @Published var message = ""
    @Published private(set) var completedURL: URL?

    var id: String { hash.hex }
    let partCount: Int
    let added: Date
    private(set) var partHashes: [[UInt8]]?
    private var blockDone: [Bool]
    private(set) var verifiedParts: Set<Int> = []
    /// Blocks currently requested from some peer → number of peers asked.
    private var requested: [Int: Int] = [:]
    var sources: [String: Source] = [:]
    var lastSourceRequest: Date?
    var lastKadSourceRequest: Date?
    private var handle: FileHandle?
    let dataURL: URL
    let metaURL: URL
    private var bytesThisTick: UInt64 = 0
    private var rateWindow: [UInt64] = []
    private var dirty = false
    private var lastSave = Date.distantPast

    var progress: Double { size == 0 ? 0 : Double(completedBytes) / Double(size) }
    var needsHashset: Bool { ED2K.ed2kPartCount(size) > 1 && partHashes == nil }
    var isActive: Bool { status == .downloading }
    var ed2kLink: String {
        let n = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "|"))) ?? name
        return "ed2k://|file|\(n)|\(size)|\(hash.hex)|/"
    }

    init(hash: [UInt8], name: String, size: UInt64, tempDir: URL) throws {
        self.hash = hash
        self.name = name
        self.size = size
        partCount = ED2K.partCount(size)
        added = Date()
        blockDone = [Bool](repeating: false, count: partCount * ED2K.blocksPerPart)
        dataURL = tempDir.appendingPathComponent("\(hash.hex).part")
        metaURL = tempDir.appendingPathComponent("\(hash.hex).part.json")
        markNonexistentBlocks()
        try openFile()
        save(force: true)
    }

    /// Restores a download from its sidecar metadata file.
    init(metaURL: URL) throws {
        let meta = try JSONDecoder().decode(PartMeta.self, from: Data(contentsOf: metaURL))
        guard let h = [UInt8](hex: meta.hash), h.count == 16 else { throw ParseError.invalid("bad hash") }
        hash = h
        name = meta.name
        size = meta.size
        partCount = ED2K.partCount(size)
        added = meta.added ?? Date()
        self.metaURL = metaURL
        dataURL = metaURL.deletingPathExtension()
        blockDone = [Bool](repeating: false, count: partCount * ED2K.blocksPerPart)
        if let bitmap = Data(base64Encoded: meta.done) {
            for i in 0..<blockDone.count where i / 8 < bitmap.count {
                blockDone[i] = bitmap[i / 8] & (1 << UInt8(i % 8)) != 0
            }
        }
        markNonexistentBlocks()
        if let ph = meta.partHashes {
            let parsed = ph.compactMap { [UInt8](hex: $0) }
            if parsed.count == ph.count { partHashes = parsed }
        }
        status = meta.paused ? .paused : .downloading
        for key in meta.sources ?? [] {
            let parts = key.split(separator: ":")
            if parts.count == 2, let ip = ipValue(String(parts[0])), let port = UInt16(parts[1]) {
                addSource(clientID: ip, port: port)
            }
        }
        try openFile()
        // Recount and re-verify finished parts (cheap compared to re-downloading).
        completedBytes = 0
        for p in 0..<partCount {
            let blocks = blockIndices(part: p)
            let doneBytes = blocks.filter { blockDone[$0] }.reduce(UInt64(0)) { $0 + UInt64(blockRange($1).count) }
            completedBytes += doneBytes
            if doneBytes == UInt64(partRange(p).count) { verifyPart(p, log: false) }
        }
        checkFinished()
    }

    private func openFile() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dataURL.path) {
            guard fm.createFile(atPath: dataURL.path, contents: nil) else {
                throw ParseError.invalid("cannot create \(dataURL.path)")
            }
        }
        let h = try FileHandle(forUpdating: dataURL)
        if try h.seekToEnd() != size { try h.truncate(atOffset: size) }
        handle = h
    }

    // MARK: geometry

    func partRange(_ p: Int) -> Range<UInt64> {
        let start = UInt64(p) * ED2K.partSize
        return start..<min(size, start + ED2K.partSize)
    }

    func blockRange(_ i: Int) -> Range<UInt64> {
        let p = i / ED2K.blocksPerPart, b = i % ED2K.blocksPerPart
        let pr = partRange(p)
        let start = pr.lowerBound + UInt64(b) * ED2K.blockSize
        guard start < pr.upperBound else { return pr.upperBound..<pr.upperBound }
        return start..<min(pr.upperBound, start + ED2K.blockSize)
    }

    func blockIndices(part p: Int) -> [Int] {
        let n = Int((UInt64(partRange(p).count) + ED2K.blockSize - 1) / ED2K.blockSize)
        return (0..<n).map { p * ED2K.blocksPerPart + $0 }
    }

    private func markNonexistentBlocks() {
        for i in 0..<blockDone.count where blockRange(i).isEmpty { blockDone[i] = true }
    }

    func isPartComplete(_ p: Int) -> Bool { blockIndices(part: p).allSatisfy { blockDone[$0] } }

    /// Fraction done for each part (for the progress bar).
    var partProgress: [Double] {
        (0..<partCount).map { p in
            if verifiedParts.contains(p) { return 1 }
            let blocks = blockIndices(part: p)
            return Double(blocks.filter { blockDone[$0] }.count) / Double(max(1, blocks.count))
        }
    }

    // MARK: sources

    @discardableResult
    func addSource(clientID: UInt32, port: UInt16) -> Source? {
        guard clientID != 0, port != 0 else { return nil }
        let s = Source(clientID: clientID, port: port)
        if let existing = sources[s.key] {
            // A fresh server report revives sources that failed earlier.
            if existing.state == .failed && existing.session == nil {
                existing.state = .idle; existing.failures = 0; existing.nextTry = Date()
            }
            return nil
        }
        sources[s.key] = s
        return s
    }

    func peerHasNeededParts(_ parts: [Bool]) -> Bool {
        (0..<partCount).contains { p in p < parts.count && parts[p] && !verifiedParts.contains(p) && !isPartComplete(p) }
    }

    // MARK: blocks

    /// Picks up to `count` blocks to request from a peer with the given part map.
    func pickBlocks(peerParts: [Bool]?, count: Int, exclude: Set<Int>) -> [Int] {
        guard count > 0 else { return [] }
        // Availability of each part among known part maps, for rarest-first.
        var availability = [Int](repeating: 0, count: partCount)
        for s in sources.values {
            guard let ps = s.partStatus else { continue }
            for p in 0..<min(partCount, ps.count) where ps[p] { availability[p] += 1 }
        }
        let candidates = (0..<partCount).filter { p in
            !verifiedParts.contains(p) && (peerParts == nil || (p < peerParts!.count && peerParts![p]))
        }
        func inProgress(_ p: Int) -> Bool { blockIndices(part: p).contains { blockDone[$0] || requested[$0] != nil } }
        let ordered = candidates.sorted { a, b in
            let ia = inProgress(a), ib = inProgress(b)
            if ia != ib { return ia }
            if availability[a] != availability[b] { return availability[a] < availability[b] }
            return a < b
        }
        var picked: [Int] = []
        for p in ordered {
            for i in blockIndices(part: p) where !blockDone[i] && requested[i] == nil && !exclude.contains(i) {
                picked.append(i)
                if picked.count == count { break }
            }
            if picked.count == count { break }
        }
        // End game: when every missing block is already in flight, double up on the slow ones.
        if picked.isEmpty {
            for p in ordered {
                for i in blockIndices(part: p) where !blockDone[i] && !exclude.contains(i) && (requested[i] ?? 0) < 2 {
                    picked.append(i)
                    if picked.count == count { break }
                }
                if picked.count == count { break }
            }
        }
        for i in picked { requested[i, default: 0] += 1 }
        return picked
    }

    func releaseBlocks(_ blocks: [Int]) {
        for i in blocks {
            if let n = requested[i] { requested[i] = n > 1 ? n - 1 : nil }
        }
    }

    func isBlockDone(_ i: Int) -> Bool { blockDone[i] }

    func write(offset: UInt64, data: [UInt8]) {
        guard status == .downloading, let h = handle, offset + UInt64(data.count) <= size else { return }
        do {
            try h.seek(toOffset: offset)
            try h.write(contentsOf: Data(data))
            bytesThisTick += UInt64(data.count)
        } catch {
            fail("Write error: \(error.localizedDescription)")
        }
    }

    func blockCompleted(_ i: Int) {
        releaseBlocks([i])
        guard !blockDone[i] else { return }
        blockDone[i] = true
        completedBytes += UInt64(blockRange(i).count)
        dirty = true
        let p = i / ED2K.blocksPerPart
        if isPartComplete(p) { verifyPart(p, log: true) }
        checkFinished()
    }

    func setHashset(_ hashes: [[UInt8]]) -> Bool {
        guard needsHashset, hashes.count == ED2K.ed2kPartCount(size) || hashes.count == partCount,
              ed2kRootHash(hashes) == hash else { return false }
        partHashes = hashes
        dirty = true
        for p in 0..<partCount where isPartComplete(p) && !verifiedParts.contains(p) { verifyPart(p, log: true) }
        checkFinished()
        return true
    }

    private func verifyPart(_ p: Int, log: Bool) {
        let expected: [UInt8]
        if ED2K.ed2kPartCount(size) == 1 {
            expected = hash
        } else if let ph = partHashes, p < ph.count {
            expected = ph[p]
        } else {
            return // verify once the hashset arrives
        }
        guard let h = handle else { return }
        let r = partRange(p)
        do {
            try h.seek(toOffset: r.lowerBound)
            let data = try h.read(upToCount: Int(r.count)) ?? Data()
            let digest = data.withUnsafeBytes { md4($0) }
            if digest == expected && data.count == r.count {
                verifiedParts.insert(p)
            } else {
                for i in blockIndices(part: p) where blockDone[i] {
                    blockDone[i] = false
                    completedBytes -= UInt64(blockRange(i).count)
                }
                dirty = true
                if log { message = "Part \(p + 1) was corrupted; downloading it again" }
            }
        } catch {
            fail("Read error: \(error.localizedDescription)")
        }
    }

    // MARK: lifecycle

    private var finishTarget: URL?
    func configureCompletedDir(_ dir: URL) { finishTarget = dir }

    private func checkFinished() {
        guard status != .completed, verifiedParts.count == partCount, let dir = finishTarget else { return }
        do {
            try handle?.synchronize()
            try handle?.close()
            handle = nil
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let safeName = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            var target = dir.appendingPathComponent(safeName)
            var n = 1
            let base = (safeName as NSString).deletingPathExtension, ext = (safeName as NSString).pathExtension
            while FileManager.default.fileExists(atPath: target.path) {
                target = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
                n += 1
            }
            try FileManager.default.moveItem(at: dataURL, to: target)
            try? FileManager.default.removeItem(at: metaURL)
            completedURL = target
            status = .completed
            completedBytes = size
            message = "Saved to \(target.path)"
            closeSessions()
        } catch {
            fail("Could not move finished file: \(error.localizedDescription)")
        }
    }

    /// Call after restoring, once the completed directory is known.
    func finishIfComplete() { checkFinished() }

    private func fail(_ msg: String) {
        status = .failed
        message = msg
        closeSessions()
    }

    func closeSessions() {
        for s in sources.values { s.session?.close() }
    }

    func pause() {
        guard status == .downloading else { return }
        status = .paused
        closeSessions()
        save(force: true)
    }

    func resume() {
        guard status == .paused || status == .failed else { return }
        if handle == nil { try? openFile() }
        status = .downloading
        message = ""
        for s in sources.values where s.state != .noFile {
            s.state = .idle; s.nextTry = Date(); s.failures = 0
        }
        save(force: true)
    }

    func cancel() {
        status = .paused
        closeSessions()
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: dataURL)
        try? FileManager.default.removeItem(at: metaURL)
    }

    func tick() {
        rateWindow.append(bytesThisTick)
        if rateWindow.count > 5 { rateWindow.removeFirst() }
        bytesThisTick = 0
        rate = Double(rateWindow.reduce(0, +)) / Double(max(1, rateWindow.count))
        for s in sources.values {
            s.rate = s.rate * 0.6 + Double(s.bytesThisTick) * 0.4
            s.bytesThisTick = 0
        }
        if dirty && Date().timeIntervalSince(lastSave) > 5 { save(force: false) }
        objectWillChange.send()
    }

    func save(force: Bool) {
        guard status != .completed, force || dirty else { return }
        var bitmap = [UInt8](repeating: 0, count: (blockDone.count + 7) / 8)
        for i in 0..<blockDone.count where blockDone[i] { bitmap[i / 8] |= 1 << UInt8(i % 8) }
        let goodSources = sources.values.filter { !$0.isLowID && $0.state != .noFile && $0.state != .failed }.map { $0.key }
        let meta = PartMeta(name: name, size: size, hash: hash.hex, done: Data(bitmap).base64EncodedString(),
                            partHashes: partHashes?.map { $0.hex }, paused: status == .paused,
                            sources: Array(goodSources.prefix(200)), added: added)
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: metaURL, options: .atomic)
            dirty = false
            lastSave = Date()
        }
    }

    // MARK: stats for UI

    var sourceList: [Source] {
        sources.values.sorted { a, b in
            func rank(_ s: Source) -> Int {
                switch s.state {
                case .downloading: return 0
                case .queued: return 1
                case .handshaking, .connecting, .waitingCallback: return 2
                case .idle: return 3
                default: return 4
                }
            }
            return rank(a) != rank(b) ? rank(a) < rank(b) : a.key < b.key
        }
    }
    var activeSources: Int { sources.values.filter { $0.state == .downloading }.count }
    var queuedSources: Int { sources.values.filter { $0.state == .queued }.count }
}

/// Parses `ed2k://|file|name|size|hash|/` links, including optional `|sources,ip:port,...|`.
func parseED2KLink(_ link: String) -> (name: String, size: UInt64, hash: [UInt8], sources: [(UInt32, UInt16)])? {
    let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("ed2k://") else { return nil }
    let fields = trimmed.dropFirst(7).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
    guard fields.count >= 5, fields[1].lowercased() == "file",
          let size = UInt64(fields[3]), let hash = [UInt8](hex: fields[4]), hash.count == 16 else { return nil }
    let name = fields[2].removingPercentEncoding ?? fields[2]
    var srcs: [(UInt32, UInt16)] = []
    for f in fields where f.lowercased().hasPrefix("sources,") {
        for item in f.split(separator: ",").dropFirst() {
            let hp = item.split(separator: ":")
            if hp.count == 2, let ip = ipValue(String(hp[0])), let port = UInt16(hp[1]) { srcs.append((ip, port)) }
        }
    }
    return (name, size, hash, srcs)
}
