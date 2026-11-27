import Foundation

// Headless check: log into a server and run one search.
// Usage: servertest <host> <port> <query>

var names: [String: String] = [:]
final class Probe: ServerSessionDelegate {
    let query: String
    init(query: String) { self.query = query }

    func serverConnected(_ s: ServerSession) {
        print("CONNECTED id=\(s.clientID) lowID=\(s.isLowID) flags=0x\(String(s.tcpFlags, radix: 16))")
        s.search(SearchQuery(text: query))
    }
    func serverClosed(_ s: ServerSession, reason: String?) { print("CLOSED \(reason ?? "")"); exit(1) }
    func serverLog(_ s: ServerSession, _ message: String) { print("MSG \(message)") }
    func serverStatus(_ s: ServerSession, users: UInt32, files: UInt32) { print("STATUS users=\(users) files=\(files)") }
    func serverIdent(_ s: ServerSession, name: String, desc: String) { print("IDENT \(name) — \(desc)") }
    func serverList(_ s: ServerSession, servers: [(String, UInt16)]) { print("SERVERLIST \(servers.count): \(servers.prefix(30).map { "\($0.0):\($0.1)" }.joined(separator: " "))") }
    func searchResults(_ s: ServerSession, results: [SearchResult], moreAvailable: Bool) {
        print("RESULTS \(results.count) more=\(moreAvailable)")
        for r in results.prefix(15) {
            print("  \(r.hash.hex) \(r.sizeText.padding(toLength: 10, withPad: " ", startingAt: 0)) src=\(r.sources)/\(r.completeSources) \(r.name)")
        }
        for r in results.sorted(by: { $0.sources > $1.sources }).prefix(8) {
            names[r.hash.hex] = "\(r.sizeText) \(r.name) ed2k://|file|x|\(r.size)|\(r.hash.hex)|/"
            s.getSources(hash: r.hash, size: r.size)
        }
    }
    func callbackRequested(_ s: ServerSession, ip: UInt32, port: UInt16) {}
    func foundSources(_ s: ServerSession, hash: [UInt8], sources: [(UInt32, UInt16)]) {
        let high = sources.filter { $0.0 >= ED2K.lowIDLimit }.count
        print("SOURCES \(sources.count) (\(high) high-ID) \(names[hash.hex] ?? "")")
    }
}

let args = CommandLine.arguments
let probe = Probe(query: args.count > 3 ? args[3] : "linux")
let session = ServerSession(entry: ServerEntry(host: args[1], port: UInt16(args[2])!, name: "test"),
                            userHash: ProcessInfo.processInfo.environment["UHASH"].flatMap { [UInt8](hex: $0) } ?? makeUserHash(), nick: ProcessInfo.processInfo.environment["NICK"] ?? "PanMule", listenPort: UInt16(ProcessInfo.processInfo.environment["LPORT"] ?? "4662")!)
session.delegate = probe
session.start()
DispatchQueue.main.asyncAfter(deadline: .now() + 25) { print("TIMEOUT"); exit(2) }
RunLoop.main.run()
