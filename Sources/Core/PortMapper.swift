import Foundation
import Network

/// Requests a TCP port mapping with NAT-PMP (RFC 6886) so peers and servers can reach us.
/// Works with routers that speak NAT-PMP and with VPNs that forward ports this way (e.g. ProtonVPN P2P servers).
final class PortMapper {
    struct Mapping: Equatable {
        let gateway: String
        let externalPort: UInt16
        let internalPort: UInt16
        /// VPN gateways forward the public port to the same port number locally, so we must listen on it.
        let listenOnExternal: Bool
    }

    var onChange: ((Mapping?) -> Void)?
    private(set) var mapping: Mapping?
    private var renewTimer: Timer?
    private var internalPort: UInt16 = 0
    private var conns: [NWConnection] = []

    /// ProtonVPN's WireGuard gateway, then the default route's router.
    private func candidateGateways() -> [(String, Bool)] {
        var list: [(String, Bool)] = [("10.2.0.1", true)]
        if let gw = Self.defaultGateway(), gw != "10.2.0.1" { list.append((gw, false)) }
        return list
    }

    func start(internalPort: UInt16) {
        self.internalPort = internalPort
        renewTimer?.invalidate()
        request()
        // Mappings are short-lived on VPN gateways; renew well before the 60 s lifetime ends.
        renewTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in self?.request() }
    }

    func stop() {
        renewTimer?.invalidate()
        conns.forEach { $0.cancel() }
        conns = []
        if mapping != nil { mapping = nil; onChange?(nil) }
    }

    private func request() {
        let gateways = mapping.map { m in [(m.gateway, m.listenOnExternal)] } ?? candidateGateways()
        var answered = false
        var pending = gateways.count
        for (gw, isVPN) in gateways {
            let suggested = mapping?.externalPort ?? internalPort
            var w = ByteWriter()
            w.u8(0); w.u8(2); w.u16(0)                       // version 0, map TCP, reserved
            w.raw([UInt8(internalPort >> 8), UInt8(internalPort & 0xFF)])
            w.raw([UInt8(suggested >> 8), UInt8(suggested & 0xFF)])
            w.raw([0, 0, 0, 60])                             // lifetime 60 s (big-endian)
            let conn = NWConnection(host: NWEndpoint.Host(gw), port: 5351, using: .udp)
            conns.append(conn)
            let finish: (Mapping?) -> Void = { [weak self] result in
                guard let self = self else { return }
                conn.cancel()
                self.conns.removeAll { $0 === conn }
                pending -= 1
                if let m = result, !answered {
                    answered = true
                    if m != self.mapping { self.mapping = m; self.onChange?(m) }
                } else if pending == 0 && !answered && self.mapping != nil {
                    self.mapping = nil
                    self.onChange?(nil)
                }
            }
            conn.start(queue: .main)
            conn.send(content: Data(w.bytes), completion: .contentProcessed { _ in })
            conn.receiveMessage { data, _, _, _ in
                DispatchQueue.main.async {
                    guard let d = data.map([UInt8].init), d.count >= 16, d[1] == 130,
                          d[2] == 0, d[3] == 0 else { finish(nil); return }
                    let ext = UInt16(d[10]) << 8 | UInt16(d[11])
                    guard ext != 0 else { finish(nil); return }
                    finish(Mapping(gateway: gw, externalPort: ext, internalPort: self.internalPort, listenOnExternal: isVPN))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if self.conns.contains(where: { $0 === conn }) { finish(nil) }
            }
        }
    }

    static func defaultGateway() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/route")
        p.arguments = ["-n", "get", "default"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "gateway", ipValue(parts[1]) != nil { return parts[1] }
        }
        return nil
    }
}
