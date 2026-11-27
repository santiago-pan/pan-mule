import Foundation
import Network

/// Framed ed2k TCP connection. All callbacks run on the main queue.
final class ED2KConnection {
    enum Event {
        case ready
        case closed(String?)
    }

    let conn: NWConnection
    var onPacket: ((Packet) -> Void)?
    var onEvent: ((Event) -> Void)?
    private var decoder: PacketDecoder
    private var closed = false
    private(set) var isReady = false
    private(set) var bytesReceived: UInt64 = 0
    let remoteHost: String
    let remotePort: UInt16

    init(host: String, port: UInt16, packedProto: UInt8, timeout: Int = 15) {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = timeout
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: params)
        decoder = PacketDecoder(packedProto: packedProto)
        remoteHost = host
        remotePort = port
    }

    /// Wraps an accepted incoming connection.
    init(incoming: NWConnection, packedProto: UInt8) {
        conn = incoming
        decoder = PacketDecoder(packedProto: packedProto)
        if case let .hostPort(host, port) = incoming.endpoint {
            var h = "\(host)"
            if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
            if h.hasPrefix("::ffff:") { h = String(h.dropFirst(7)) }
            remoteHost = h
            remotePort = port.rawValue
        } else {
            remoteHost = "?"
            remotePort = 0
        }
    }

    func start(connectTimeout: TimeInterval = 20) {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                guard !self.isReady else { return }
                self.isReady = true
                self.onEvent?(.ready)
            case .failed(let err):
                self.finish("\(err)")
            case .waiting(let err):
                self.finish("\(err)")
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        conn.start(queue: .main)
        receive()
        DispatchQueue.main.asyncAfter(deadline: .now() + connectTimeout) { [weak self] in
            guard let self = self, !self.isReady, !self.closed else { return }
            self.finish("connect timeout")
        }
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.closed else { return }
            if let data = data, !data.isEmpty {
                self.bytesReceived += UInt64(data.count)
                do {
                    let packets = try self.decoder.feed(data)
                    for p in packets {
                        if self.closed { return }
                        self.onPacket?(p)
                    }
                } catch {
                    self.finish("protocol error: \(error)")
                    return
                }
            }
            if isComplete {
                self.finish("closed by remote")
            } else if let error = error {
                self.finish("\(error)")
            } else {
                self.receive()
            }
        }
    }

    func send(_ packet: Packet) {
        guard !closed else { return }
        conn.send(content: packet.encoded, completion: .contentProcessed { [weak self] err in
            if let err = err { self?.finish("send: \(err)") }
        })
    }

    func close() {
        finish(nil)
    }

    private func finish(_ reason: String?) {
        guard !closed else { return }
        closed = true
        conn.stateUpdateHandler = nil
        conn.cancel()
        let handler = onEvent
        onEvent = nil
        onPacket = nil
        handler?(.closed(reason))
    }
}
