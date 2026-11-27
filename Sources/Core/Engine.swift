import Foundation
import Network

enum SearchNetwork: String, CaseIterable, Identifiable {
    case kad = "Kad", server = "Server"
    var id: String { rawValue }
}

struct LogLine: Identifiable {
    let id = UUID()
    let date = Date()
    let text: String
}

/// Central coordinator: server connection, search, downloads and peer sessions. Main thread only.
final class Engine: ObservableObject, ServerSessionDelegate {
    enum ServerState: Equatable {
        case disconnected
        case connecting(String)
        case connected(String)
    }

    // Settings
    @Published var nick: String { didSet { defaults.set(nick, forKey: "nick") } }
    @Published var listenPort: UInt16 { didSet { defaults.set(Int(listenPort), forKey: "port"); restartListener(); portMapper.start(internalPort: listenPort) } }
    @Published var downloadDir: URL { didSet { defaults.set(downloadDir.path, forKey: "downloadDir"); downloads.forEach { $0.configureCompletedDir(downloadDir) } } }
    @Published var maxConnectionsPerFile = 30

    // Servers
    @Published var servers: [ServerEntry] = [] { didSet { saveServers() } }
    @Published private(set) var serverState: ServerState = .disconnected
    @Published private(set) var connectedServerID: String?
    @Published private(set) var clientID: UInt32 = 0
    @Published private(set) var serverUsers: UInt32 = 0
    @Published private(set) var serverFiles: UInt32 = 0
    @Published private(set) var logLines: [LogLine] = []
    @Published private(set) var listenerStatus = ""
    @Published private(set) var portMapping: PortMapper.Mapping?

    // Search
    @Published var searchText = ""
    @Published var searchNetwork: SearchNetwork { didSet { defaults.set(searchNetwork.rawValue, forKey: "searchNetwork") } }

    // Kad
    let kad: KadNode
    @Published private(set) var kadState: KadNode.State = .stopped
    @Published private(set) var kadContacts = 0
    @Published private(set) var kadAlive = 0
    private var currentKadSearch: UUID?
    @Published private(set) var results: [SearchResult] = []
    @Published private(set) var searching = false
    @Published private(set) var moreAvailable = false
    @Published private(set) var searchStatus = ""

    // Downloads
    @Published private(set) var downloads: [Download] = []
    @Published private(set) var totalRate: Double = 0

    var isConnected: Bool { if case .connected = serverState { return true }; return false }
    var isLowID: Bool { clientID < ED2K.lowIDLimit }
    var canSearch: Bool { searchNetwork == .kad ? kadContacts > 0 && kadState != .stopped : isConnected }

    let userHash: [UInt8]
    let tempDir: URL
    private let defaults = UserDefaults.standard
    private var server: ServerSession?
    private var autoConnectQueue: [ServerEntry] = []
    private var autoConnecting = false
    private var listener: NWListener?
    private let portMapper = PortMapper()

    /// The port other clients should use to reach us (the forwarded one, when a mapping exists).
    var advertisedPort: UInt16 { portMapping?.externalPort ?? listenPort }
    /// The local port we actually listen on.
    var localListenPort: UInt16 {
        if let m = portMapping, m.listenOnExternal { return m.externalPort }
        return listenPort
    }
    private var sessions: [ObjectIdentifier: PeerSession] = [:]
    private var timer: Timer?
    private var sourceRequestQueue: [Download] = []
    private var lastSourceRequestSent = Date.distantPast
    private var searchTimeout: DispatchWorkItem?

    var identity: LocalIdentity {
        LocalIdentity(userHash: userHash, nick: nick, port: advertisedPort, clientID: clientID,
                      serverIP: server.flatMap { ipValue($0.entry.host) } ?? 0,
                      serverPort: server?.entry.port ?? 0)
    }

    init() {
        if let hex = defaults.string(forKey: "userHash"), let h = [UInt8](hex: hex), h.count == 16 {
            userHash = h
        } else {
            userHash = makeUserHash()
            defaults.set(userHash.hex, forKey: "userHash")
        }
        nick = defaults.string(forKey: "nick") ?? "PanMule user"
        let port = defaults.integer(forKey: "port")
        listenPort = port > 0 && port < 65536 ? UInt16(port) : 4662
        let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("PanMule")
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if let home = ProcessInfo.processInfo.environment["PANMULE_HOME"] {
            // Isolated location for headless testing.
            downloadDir = URL(fileURLWithPath: home).appendingPathComponent("Done")
            tempDir = URL(fileURLWithPath: home).appendingPathComponent("Temp")
        } else {
            downloadDir = defaults.string(forKey: "downloadDir").map { URL(fileURLWithPath: $0) } ?? dl
            tempDir = support.appendingPathComponent("PanMule/Temp")
        }
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let kadIDHex = defaults.string(forKey: "kadID")
        let kadID = kadIDHex.flatMap { [UInt8](hex: $0) }.flatMap { $0.count == 16 ? KadID(be: $0) : nil } ?? KadID.random()
        defaults.set(kadID.hex, forKey: "kadID")
        kad = KadNode(selfID: kadID, storeURL: tempDir.deletingLastPathComponent().appendingPathComponent("nodes.dat"))
        searchNetwork = SearchNetwork(rawValue: defaults.string(forKey: "searchNetwork") ?? "") ?? .kad

        loadServers()
        loadDownloads()
        restartListener()
        portMapper.onChange = { [weak self] m in self?.portMappingChanged(m) }
        portMapper.start(internalPort: listenPort)
        kad.onLog = { [weak self] in self?.log($0) }
        kad.onChange = { [weak self] in
            guard let self = self else { return }
            if self.kadState != self.kad.state { self.kadState = self.kad.state }
            let n = self.kad.contacts.count, a = self.kad.aliveCount
            if self.kadContacts != n { self.kadContacts = n }
            if self.kadAlive != a { self.kadAlive = a }
        }
        kad.tcpPort = advertisedPort
        let kadPort = defaults.integer(forKey: "kadPort")
        kad.start(port: kadPort > 0 && kadPort < 65536 ? UInt16(kadPort) : 4672)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    func log(_ text: String) {
        logLines.append(LogLine(text: text))
        if logLines.count > 500 { logLines.removeFirst(logLines.count - 500) }
    }

    // MARK: - Servers

    static let defaultServers: [ServerEntry] = [
        ServerEntry(host: "176.123.5.89", port: 4725, name: "eMule Sunrise"),
        ServerEntry(host: "45.82.80.155", port: 5687, name: "eMule Security"),
        ServerEntry(host: "91.208.184.143", port: 4232, name: "!! Sharing-Devils No.1 !!"),
        ServerEntry(host: "46.105.126.71", port: 4661, name: "GrupoTS Server"),
        ServerEntry(host: "195.154.83.4", port: 7111, name: "PEERATES.NET"),
        ServerEntry(host: "85.239.33.123", port: 4232, name: "Astra-2"),
    ]

    private func loadServers() {
        if let data = defaults.data(forKey: "servers"), let list = try? JSONDecoder().decode([ServerEntry].self, from: data), !list.isEmpty {
            servers = list
        } else {
            servers = Self.defaultServers
        }
    }

    private func saveServers() {
        if let data = try? JSONEncoder().encode(servers) { defaults.set(data, forKey: "servers") }
    }

    func addServer(host: String, port: UInt16, name: String? = nil) {
        let h = host.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty, port > 0, !servers.contains(where: { $0.host == h && $0.port == port }) else { return }
        servers.append(ServerEntry(host: h, port: port, name: name ?? "\(h):\(port)"))
    }

    func removeServers(_ ids: Set<String>) {
        servers.removeAll { ids.contains($0.id) }
    }

    /// Adds servers from an eMule server.met file.
    func importServerMet(_ data: Data) -> Int {
        let list = parseServerMet([UInt8](data))
        var added = 0
        for e in list where !servers.contains(where: { $0.id == e.id }) {
            servers.append(e); added += 1
        }
        return added
    }

    func importServerMet(from url: URL, completion: @escaping (String) -> Void) {
        URLSession.shared.dataTask(with: url) { data, _, error in
            DispatchQueue.main.async {
                if let data = data {
                    let n = self.importServerMet(data)
                    completion(n > 0 ? "Added \(n) servers" : "No new servers found in that file")
                } else {
                    completion("Download failed: \(error?.localizedDescription ?? "unknown error")")
                }
            }
        }.resume()
    }

    /// Connects to the best known server, trying the next one on failure.
    func connectAny() {
        disconnect()
        autoConnectQueue = servers.sorted { a, b in
            a.failures != b.failures ? a.failures < b.failures : a.users > b.users
        }
        autoConnecting = true
        connectNextInQueue()
    }

    func connect(to entry: ServerEntry) {
        disconnect()
        autoConnecting = false
        startSession(entry)
    }

    private func connectNextInQueue() {
        guard autoConnecting, !autoConnectQueue.isEmpty else {
            if autoConnecting { log("Could not connect to any server") }
            autoConnecting = false
            serverState = .disconnected
            return
        }
        startSession(autoConnectQueue.removeFirst())
    }

    private func startSession(_ entry: ServerEntry) {
        log("Connecting to \(entry.name) (\(entry.id))…")
        serverState = .connecting(entry.name)
        let s = ServerSession(entry: entry, userHash: userHash, nick: nick, listenPort: advertisedPort)
        s.delegate = self
        server = s
        s.start()
    }

    func disconnect() {
        autoConnecting = false
        let s = server
        server = nil
        s?.close()
        serverState = .disconnected
        connectedServerID = nil
        clientID = 0
    }

    private func updateServer(_ id: String, _ change: (inout ServerEntry) -> Void) {
        if let i = servers.firstIndex(where: { $0.id == id }) { change(&servers[i]) }
    }

    func serverConnected(_ s: ServerSession) {
        guard s === server else { return }
        autoConnecting = false
        clientID = s.clientID
        connectedServerID = s.entry.id
        serverState = .connected(s.entry.name)
        updateServer(s.entry.id) { $0.failures = 0 }
        log("Connected to \(s.entry.name) — \(s.isLowID ? "Low ID (\(s.clientID)): incoming connections are blocked, so Low-ID peers can't be reached. Forward TCP port \(listenPort) (or turn on port forwarding in your VPN) for a High ID." : "High ID")")
        for d in downloads where d.isActive { queueSourceRequest(d) }
        for d in downloads { for src in d.sources.values where src.state == .lowIDUnreachable && !s.isLowID { src.state = .idle } }
    }

    func serverClosed(_ s: ServerSession, reason: String?) {
        guard s === server else { return }
        let wasConnected = isConnected
        server = nil
        connectedServerID = nil
        clientID = 0
        updateServer(s.entry.id) { $0.failures += 1 }
        log(wasConnected ? "Disconnected from \(s.entry.name)\(reason.map { ": \($0)" } ?? "")"
                         : "Could not log in to \(s.entry.name)\(reason.map { ": \($0)" } ?? "")")
        serverState = .disconnected
        if searching { finishSearch("Server connection lost") }
        if autoConnecting {
            connectNextInQueue()
        } else if wasConnected {
            // Lost an established connection: reconnect automatically after a pause.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self = self, self.server == nil else { return }
                self.connectAny()
            }
        }
    }

    func serverLog(_ s: ServerSession, _ message: String) { log("[\(s.entry.name)] \(message)") }

    func serverStatus(_ s: ServerSession, users: UInt32, files: UInt32) {
        serverUsers = users; serverFiles = files
        updateServer(s.entry.id) { $0.users = users; $0.files = files }
    }

    func serverIdent(_ s: ServerSession, name: String, desc: String) {
        updateServer(s.entry.id) { e in
            if !name.isEmpty { e.name = name }
            if !desc.isEmpty { e.desc = desc }
        }
        if !name.isEmpty { serverState = .connected(name) }
    }

    func serverList(_ s: ServerSession, servers list: [(String, UInt16)]) {
        var added = 0
        for (host, port) in list where !servers.contains(where: { $0.host == host && $0.port == port }) {
            servers.append(ServerEntry(host: host, port: port, name: "\(host):\(port)"))
            added += 1
        }
        if added > 0 { log("Learned \(added) new servers from \(s.entry.name)") }
    }

    // MARK: - Search

    func search(_ q: SearchQuery) {
        if searchNetwork == .kad { searchKad(q); return }
        guard let s = server, isConnected else {
            searchStatus = "Not connected to a server"
            return
        }
        guard !q.text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        results = []
        moreAvailable = false
        searching = true
        searchStatus = "Searching “\(q.text)”…"
        s.search(q)
        armSearchTimeout()
    }

    private func searchKad(_ q: SearchQuery) {
        guard kadContacts > 0, kadState != .stopped else {
            searchStatus = "Kad has no contacts yet. Import a nodes.dat file in the Kad pane."
            return
        }
        let token = UUID()
        currentKadSearch = token
        searchTimeout?.cancel()
        results = []
        moreAvailable = false
        searching = true
        searchStatus = kadState == .connected ? "Searching Kad for “\(q.text)”…" : "Connecting to Kad and searching “\(q.text)”…"
        let started = kad.searchKeyword(q.text, onResults: { [weak self] batch in
            guard let self = self, self.currentKadSearch == token else { return }
            self.mergeResults(batch.filter { self.matches($0, q) })
            self.searchStatus = "Searching Kad… \(self.results.count) results so far"
        }, onFinish: { [weak self] in
            guard let self = self, self.currentKadSearch == token else { return }
            self.finishSearch(self.results.isEmpty
                ? (self.kadState == .connected ? "No results on Kad" : "No results. Kad is still connecting; try again in a minute.")
                : "\(self.results.count) results from Kad")
        })
        if !started { finishSearch("Kad needs at least one word of 3 or more letters") }
    }

    /// Kad only searches one keyword, so the rest of the query is applied here.
    private func matches(_ r: SearchResult, _ q: SearchQuery) -> Bool {
        let name = r.name.lowercased()
        for word in kadKeywords(q.text) where !name.contains(word) { return false }
        let ext = r.ext.lowercased()
        let type = r.type.lowercased()
        func isOneOf(_ t: String, _ exts: [String]) -> Bool { type == t.lowercased() || exts.contains(ext) }
        switch q.type {
        case .any: break
        case .audio: if !isOneOf("Audio", ["mp3", "flac", "ogg", "wav", "m4a", "aac", "wma", "ape", "opus"]) { return false }
        case .video: if !isOneOf("Video", ["avi", "mkv", "mp4", "mov", "wmv", "mpg", "mpeg", "m4v", "flv", "webm", "ogm"]) { return false }
        case .image: if !isOneOf("Image", ["jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp"]) { return false }
        case .document: if !isOneOf("Doc", ["pdf", "epub", "doc", "docx", "txt", "rtf", "odt", "mobi", "djvu", "cbr", "cbz", "chm"]) { return false }
        case .program: if !isOneOf("Pro", ["exe", "msi", "dmg", "pkg", "deb", "rpm", "apk", "jar"]) { return false }
        case .archive: if !["zip", "rar", "7z", "gz", "tar", "bz2", "xz", "tgz"].contains(ext) { return false }
        case .cdImage: if !["iso", "img", "bin", "cue", "nrg", "mdf", "mds"].contains(ext) { return false }
        }
        if let m = q.minSize, m > 0, r.size < m { return false }
        if let m = q.maxSize, m > 0, r.size > m { return false }
        if let e = q.ext?.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased(), !e.isEmpty, ext != e { return false }
        if let s = q.minSources, s > 0, r.sources < s { return false }
        return true
    }

    func importNodesDat(_ data: Data) -> Int { kad.importNodesDat(data) }

    func importNodesDat(from url: URL, completion: @escaping (String) -> Void) {
        URLSession.shared.dataTask(with: url) { data, _, error in
            DispatchQueue.main.async {
                if let data = data {
                    let n = self.importNodesDat(data)
                    completion(n > 0 ? "Added \(n) Kad contacts" : "No new Kad contacts in that file")
                } else {
                    completion("Download failed: \(error?.localizedDescription ?? "unknown error")")
                }
            }
        }.resume()
    }

    func searchMore() {
        guard let s = server, isConnected, moreAvailable else { return }
        searching = true
        searchStatus = "Fetching more results…"
        s.searchMore()
        armSearchTimeout()
    }

    private func armSearchTimeout() {
        searchTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.searching else { return }
            self.finishSearch(self.results.isEmpty
                ? "The server didn't answer. It may be ignoring your IP address (common with VPNs, or after too many searches). Try another server, a different VPN location, or wait a while."
                : "\(self.results.count) results")
        }
        searchTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    private func finishSearch(_ status: String) {
        searchTimeout?.cancel()
        searching = false
        searchStatus = status
    }

    func searchResults(_ s: ServerSession, results new: [SearchResult], moreAvailable more: Bool) {
        // Servers sometimes push an empty result list right after login; only accept answers we asked for.
        guard searching, searchNetwork == .server else { return }
        mergeResults(new)
        moreAvailable = more
        finishSearch(results.isEmpty ? "No results" : "\(results.count) results\(more ? " — more available" : "")")
    }

    private func mergeResults(_ new: [SearchResult]) {
        var byID = Dictionary(results.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        var merged = results
        for r in new {
            if let i = byID[r.id] {
                merged[i].sources = max(merged[i].sources, r.sources)
                merged[i].completeSources = max(merged[i].completeSources, r.completeSources)
            } else {
                byID[r.id] = merged.count
                merged.append(r)
            }
        }
        results = merged
    }

    func isDownloading(_ hash: [UInt8]) -> Bool { downloads.contains { $0.hash == hash } }

    // MARK: - Downloads

    private func loadDownloads() {
        let files = (try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.lastPathComponent.hasSuffix(".part.json") {
            do {
                let d = try Download(metaURL: url)
                d.configureCompletedDir(downloadDir)
                downloads.append(d)
                d.finishIfComplete()
            } catch {
                log("Could not restore \(url.lastPathComponent): \(error)")
            }
        }
        downloads.sort { $0.added < $1.added }
    }

    @discardableResult
    func startDownload(hash: [UInt8], name: String, size: UInt64, sources: [(UInt32, UInt16)] = []) -> Bool {
        guard size > 0 else { log("Cannot download \(name): unknown size"); return false }
        if let existing = downloads.first(where: { $0.hash == hash }) {
            if existing.status == .paused { existing.resume() }
            return false
        }
        do {
            let d = try Download(hash: hash, name: name, size: size, tempDir: tempDir)
            d.configureCompletedDir(downloadDir)
            for (id, port) in sources { d.addSource(clientID: id, port: port) }
            downloads.append(d)
            log("Added download: \(name) (\(formatBytes(size)))")
            queueSourceRequest(d)
            return true
        } catch {
            log("Could not start \(name): \(error)")
            return false
        }
    }

    func download(_ r: SearchResult) {
        let srcs: [(UInt32, UInt16)] = r.clientID >= ED2K.lowIDLimit && r.clientPort != 0 ? [(r.clientID, r.clientPort)] : []
        startDownload(hash: r.hash, name: r.name, size: r.size, sources: srcs)
    }

    /// Adds every ed2k file link found in the text. Returns how many were recognized.
    func addLinks(_ text: String) -> Int {
        var n = 0
        for token in text.components(separatedBy: .whitespacesAndNewlines) where !token.isEmpty {
            if let link = parseED2KLink(token) {
                startDownload(hash: link.hash, name: link.name, size: link.size, sources: link.sources)
                n += 1
            }
        }
        return n
    }

    func pause(_ d: Download) { d.pause() }
    func resume(_ d: Download) { d.resume(); queueSourceRequest(d) }

    func remove(_ d: Download, deleteData: Bool) {
        if deleteData && d.status != .completed { d.cancel() } else { d.closeSessions(); d.save(force: true) }
        if !deleteData && d.status != .completed { d.pause() }
        downloads.removeAll { $0 === d }
        sourceRequestQueue.removeAll { $0 === d }
    }

    func clearCompleted() {
        downloads.removeAll { $0.status == .completed }
    }

    private func queueSourceRequest(_ d: Download) {
        guard !sourceRequestQueue.contains(where: { $0 === d }) else { return }
        sourceRequestQueue.append(d)
    }

    func callbackRequested(_ s: ServerSession, ip: UInt32, port: UInt16) {
        // Usually an uploader that has a slot for us but can't connect because we are Low-ID.
        let ipText = ipString(ip)
        for d in downloads where d.isActive {
            guard let src = d.sources.values.first(where: { $0.ip == ipText }) else { continue }
            guard src.session == nil else { return }
            log("\(ipText) asked us to connect back (\(d.name))")
            let target = d.sources["\(ipText):\(port)"] ?? d.addSource(clientID: ip, port: port) ?? src
            let session = PeerSession(engine: self, download: d, source: target)
            target.session = session
            target.state = .connecting
            sessions[ObjectIdentifier(session)] = session
            session.start()
            return
        }
        log("Ignored callback request from \(ipText):\(port) (not a source of any download)")
    }

    func foundSources(_ s: ServerSession, hash: [UInt8], sources list: [(UInt32, UInt16)]) {
        guard let d = downloads.first(where: { $0.hash == hash }) else { return }
        addSources(list, to: d, origin: "server")
    }

    private func addSources(_ list: [(UInt32, UInt16)], to d: Download, origin: String) {
        var added = 0
        for (id, port) in list where id != clientID {
            if let src = d.addSource(clientID: id, port: port) {
                added += 1
                if src.isLowID && isLowID { src.state = .lowIDUnreachable }
            }
        }
        log("\(d.name): \(origin) sent \(list.count) sources (\(added) new)")
    }

    // MARK: - Peers

    private func restartListener() {
        listener?.cancel()
        listener = nil
        guard let port = NWEndpoint.Port(rawValue: localListenPort) else { return }
        do {
            let l = try NWListener(using: .tcp, on: port)
            l.newConnectionHandler = { [weak self] nw in
                guard let self = self else { nw.cancel(); return }
                let c = ED2KConnection(incoming: nw, packedProto: ED2K.protoEMule)
                let session = PeerSession(engine: self, incoming: c)
                self.sessions[ObjectIdentifier(session)] = session
                session.start()
            }
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.listenerStatus = "Listening on TCP \(port)"
                case .failed(let e):
                    self?.listenerStatus = "Cannot listen on \(port): \(e)"
                    self?.log("Cannot listen on TCP \(port) (\(e)). Another app, such as another eMule client, may be using it; pick a different port in Settings.")
                default: break
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            listenerStatus = "Cannot listen on \(localListenPort): \(error)"
        }
    }

    private func portMappingChanged(_ m: PortMapper.Mapping?) {
        let old = portMapping
        portMapping = m
        if let m = m {
            log("Port forwarding active: public TCP port \(m.externalPort) via \(m.gateway)")
        } else if old != nil {
            log("Port forwarding lost")
        }
        if old?.externalPort != m?.externalPort || old?.listenOnExternal != m?.listenOnExternal {
            restartListener()
            // Log in again so the server sees the new port and can give us a High ID.
            if server != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.connectAny() }
            }
        }
    }

    /// Finds which download/source an incoming peer belongs to.
    func matchIncoming(_ session: PeerSession) -> (Download, Source)? {
        for d in downloads where d.isActive {
            for s in d.sources.values {
                if let h = s.userHash, let ph = session.peerHash, h == ph { return (d, s) }
                if s.isLowID && s.clientID == session.peerID { return (d, s) }
                if s.ip == session.remoteIP && (s.port == session.peerPort || s.state == .queued) { return (d, s) }
            }
        }
        // Unknown peer that offers a file we want: register it as a new source.
        if session.peerID >= ED2K.lowIDLimit, let d = downloads.first(where: { $0.isActive }),
           let s = d.addSource(clientID: session.peerID, port: session.peerPort) {
            return (d, s)
        }
        return nil
    }

    func sessionClosed(_ session: PeerSession, helloDone: Bool, reason: String?) {
        sessions[ObjectIdentifier(session)] = nil
        guard let s = session.source, s.session === session else { return }
        let now = Date()
        switch s.state {
        case .connecting, .handshaking:
            if helloDone {
                s.state = .idle
                s.nextTry = now.addingTimeInterval(10 * 60)
            } else {
                s.failures += 1
                s.state = s.failures >= 3 ? .failed : .idle
                s.nextTry = now.addingTimeInterval(Double(s.failures) * 5 * 60)
            }
        case .queued:
            // Keep our place: re-ask well before eMule's one-hour queue expiry.
            s.nextTry = now.addingTimeInterval(20 * 60)
        case .downloading:
            s.state = .idle
            s.nextTry = now.addingTimeInterval(2 * 60)
        case .noNeededParts:
            s.nextTry = now.addingTimeInterval(15 * 60)
        default:
            break
        }
    }

    // MARK: - Scheduler

    private func tick() {
        var total = 0.0
        for d in downloads {
            d.tick()
            total += d.rate
        }
        totalRate = total
        let now = Date()
        // Ask Kad for sources: one file per tick, each file at most every 30 minutes.
        if kadState == .connected,
           let d = downloads.first(where: { $0.isActive && ($0.lastKadSourceRequest.map { now.timeIntervalSince($0) > 30 * 60 } ?? true) }) {
            d.lastKadSourceRequest = now
            kad.searchSources(hash: d.hash, size: d.size) { [weak self, weak d] list in
                guard let self = self, let d = d else { return }
                self.addSources(list, to: d, origin: "Kad")
            }
        }
        guard let srv = server, isConnected else { scheduleSources(server: nil); return }

        // Ask the server for sources, one file every few seconds, each file at most every 20 minutes.
        for d in downloads where d.isActive {
            if let last = d.lastSourceRequest, now.timeIntervalSince(last) < 20 * 60 { continue }
            queueSourceRequest(d)
        }
        if now.timeIntervalSince(lastSourceRequestSent) > 3, !sourceRequestQueue.isEmpty {
            let d = sourceRequestQueue.removeFirst()
            if d.isActive {
                d.lastSourceRequest = now
                lastSourceRequestSent = now
                srv.getSources(hash: d.hash, size: d.size)
            }
        }
        scheduleSources(server: srv)
    }

    private func scheduleSources(server srv: ServerSession?) {
        let now = Date()
        var connecting = sessions.values.filter { $0.source?.state == .connecting }.count
        let maxConnecting = 12
        for d in downloads where d.isActive {
            var live = d.sources.values.filter { $0.session != nil }.count
            for s in d.sources.values {
                if s.state == .waitingCallback, let deadline = s.callbackDeadline, now > deadline, s.session == nil {
                    s.failures += 1
                    s.state = s.failures >= 3 ? .failed : .idle
                    s.nextTry = now.addingTimeInterval(10 * 60)
                }
            }
            guard live < maxConnectionsPerFile, connecting < maxConnecting else { continue }
            let ready = d.sources.values.filter { s in
                s.session == nil && s.nextTry <= now &&
                    [.idle, .queued, .noNeededParts].contains(s.state)
            }.sorted { a, b in
                // Re-ask queued sources first, then untried ones.
                if (a.state == .queued) != (b.state == .queued) { return a.state == .queued }
                return a.failures < b.failures
            }
            for s in ready {
                guard live < maxConnectionsPerFile, connecting < maxConnecting else { break }
                if s.isLowID {
                    guard let srv = srv, !isLowID else {
                        s.state = .lowIDUnreachable
                        continue
                    }
                    srv.requestCallback(lowID: s.clientID)
                    s.state = .waitingCallback
                    s.callbackDeadline = now.addingTimeInterval(60)
                    continue
                }
                let session = PeerSession(engine: self, download: d, source: s)
                s.session = session
                s.state = .connecting
                sessions[ObjectIdentifier(session)] = session
                session.start()
                live += 1
                connecting += 1
            }
        }
    }

    func shutdown() {
        kad.stop()
        for d in downloads { d.save(force: true) }
        for s in sessions.values { s.close() }
        disconnect()
    }
}
