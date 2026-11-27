import SwiftUI
import AppKit

struct KadView: View {
    @EnvironmentObject var engine: Engine
    @State private var nodesURL = "https://upd.emule-security.org/nodes.dat"
    @State private var message = ""
    @State private var nodeAddress = ""

    var body: some View {
        Form {
            if engine.kadContacts == 0 { joinSection }
            Section {
                LabeledContent("Status") {
                    Text(statusText).foregroundStyle(engine.kadState == .connected ? .green : .secondary)
                }
                LabeledContent("Contacts") {
                    Text("\(engine.kadAlive) live · \(engine.kadContacts) known").monospacedDigit()
                }
                LabeledContent("UDP port") { Text(String(engine.kad.boundPort)).monospacedDigit() }
                LabeledContent("Kad ID") {
                    Text(engine.kad.selfID.hex).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                }
            } header: {
                Text("Kad network")
            } footer: {
                Text("Kad is eMule's serverless network. PanMule uses it only to search and find sources. It doesn't store or publish anything for other users, so it works fine behind a VPN or a firewall.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if engine.kadContacts > 0 { joinSection }
            Section("Recently seen contacts") {
                let live = Array(engine.kad.liveContacts.prefix(50))
                if live.isEmpty {
                    Text("None yet").foregroundStyle(.secondary)
                }
                ForEach(live) { c in
                    HStack {
                        Text("\(kadIPString(c.ip)):\(String(c.udpPort))").monospacedDigit()
                        Spacer()
                        Text("v\(c.version)").foregroundStyle(.secondary)
                        if let d = c.lastSeen { Text(d, style: .relative).foregroundStyle(.secondary).frame(width: 120, alignment: .trailing) }
                    }
                    .font(.callout)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Kad")
    }

    private var joinSection: some View {
        Section("Join the network") {
            HStack {
                TextField("nodes.dat URL", text: $nodesURL)
                Button("Import from URL") {
                    guard let url = URL(string: nodesURL), url.scheme?.hasPrefix("http") == true else {
                        message = "Enter an http(s) URL"; return
                    }
                    message = "Downloading…"
                    engine.importNodesDat(from: url) { message = $0 }
                }
                Button("Open File…", action: importFile)
            }
            HStack {
                TextField("Or bootstrap from a node, e.g. 1.2.3.4:4672", text: $nodeAddress)
                Button("Bootstrap") {
                    let parts = nodeAddress.split(separator: ":")
                    guard parts.count == 2, let ipv = ipValue(String(parts[0])), let port = UInt16(parts[1]) else {
                        message = "Use the form IP:port"; return
                    }
                    engine.kad.bootstrap(ip: ipv.byteSwapped, port: port)
                    message = "Asked \(nodeAddress) for contacts"
                }
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
        }
    }

    private var statusText: String {
        switch engine.kadState {
        case .connected: return "Connected"
        case .bootstrapping: return "Connecting…"
        case .noContacts: return "No contacts yet. Import a nodes.dat file to join."
        case .stopped: return "Off"
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.message = "Choose an eMule nodes.dat file"
        if panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) {
            let n = engine.importNodesDat(data)
            message = n > 0 ? "Added \(n) Kad contacts" : "No Kad contacts found in that file"
        }
    }
}
