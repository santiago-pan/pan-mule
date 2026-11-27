import SwiftUI
import AppKit

struct ServersView: View {
    @EnvironmentObject var engine: Engine
    @State private var selection = Set<ServerEntry.ID>()
    @State private var sortOrder = [KeyPathComparator(\ServerEntry.users, order: .reverse)]
    @State private var newHost = ""
    @State private var newPort = "4661"
    @State private var metURL = ""
    @State private var importMessage = ""

    var body: some View {
        VStack(spacing: 0) {
            Table(engine.servers.sorted(using: sortOrder), selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Name", value: \.name) { s in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(s.id == engine.connectedServerID ? Color.green : Color.clear)
                            .overlay(Circle().stroke(Color.secondary.opacity(s.id == engine.connectedServerID ? 0 : 0.4)))
                            .frame(width: 7, height: 7)
                        Text(s.name).lineLimit(1)
                            .fontWeight(s.id == engine.connectedServerID ? .semibold : .regular)
                    }
                }
                .width(min: 160, ideal: 220)
                TableColumn("Address", value: \.host) { s in Text("\(s.host):\(String(s.port))").monospacedDigit() }
                    .width(min: 120, ideal: 150)
                TableColumn("Users", value: \.users) { s in Text(s.users > 0 ? s.users.formatted() : "").monospacedDigit() }
                    .width(min: 60, ideal: 75)
                TableColumn("Files", value: \.files) { s in Text(s.files > 0 ? s.files.formatted() : "").monospacedDigit() }
                    .width(min: 70, ideal: 95)
                TableColumn("Fails", value: \.failures) { s in
                    Text(s.failures > 0 ? "\(s.failures)" : "").foregroundStyle(.orange)
                }
                .width(min: 35, ideal: 40)
                TableColumn("Description", value: \.desc) { s in Text(s.desc).foregroundStyle(.secondary).lineLimit(1) }
            }
            .contextMenu(forSelectionType: ServerEntry.ID.self) { ids in
                if let id = ids.first, let s = engine.servers.first(where: { $0.id == id }) {
                    Button("Connect") { engine.connect(to: s) }
                }
                Button("Remove") { engine.removeServers(ids) }
            } primaryAction: { ids in
                if let id = ids.first, let s = engine.servers.first(where: { $0.id == id }) { engine.connect(to: s) }
            }
            Divider()
            controls
        }
        .navigationTitle("Servers")
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("Connect") {
                    if let id = selection.first, let s = engine.servers.first(where: { $0.id == id }) { engine.connect(to: s) }
                }
                .disabled(selection.count != 1)
                Button("Connect to Best") { engine.connectAny() }
                Button("Disconnect") { engine.disconnect() }
                    .disabled(engine.serverState == .disconnected)
                Button("Remove") { engine.removeServers(selection); selection = [] }
                    .disabled(selection.isEmpty)
                Spacer()
                Button("Remove Dead Servers") {
                    engine.removeServers(Set(engine.servers.filter { $0.failures >= 3 }.map(\.id)))
                }
                .disabled(!engine.servers.contains { $0.failures >= 3 })
            }
            HStack(spacing: 8) {
                TextField("Server IP or host", text: $newHost).frame(width: 180)
                TextField("Port", text: $newPort).frame(width: 60)
                Button("Add Server") {
                    if let p = UInt16(newPort) { engine.addServer(host: newHost, port: p); newHost = "" }
                }
                .disabled(newHost.isEmpty || UInt16(newPort) == nil)
                Divider().frame(height: 18)
                TextField("server.met URL", text: $metURL)
                Button("Import") {
                    guard let url = URL(string: metURL), url.scheme?.hasPrefix("http") == true else {
                        importMessage = "Enter an http(s) URL"; return
                    }
                    importMessage = "Downloading…"
                    engine.importServerMet(from: url) { importMessage = $0 }
                }
                .disabled(metURL.isEmpty)
                Button("Open File…") { importFile() }
            }
            .textFieldStyle(.roundedBorder)
            if !importMessage.isEmpty {
                Text(importMessage).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(10)
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.message = "Choose an eMule server.met file"
        if panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) {
            let n = engine.importServerMet(data)
            importMessage = n > 0 ? "Added \(n) servers" : "No new servers in that file"
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var engine: Engine
    @State private var portText = ""

    var body: some View {
        Form {
            TextField("Nickname", text: $engine.nick)
            HStack {
                TextField("TCP port", text: $portText)
                    .onSubmit(applyPort)
                    .frame(width: 160)
                Button("Apply", action: applyPort)
                    .disabled(UInt16(portText) == nil || UInt16(portText) == engine.listenPort)
            }
            Text(engine.listenerStatus + ". Forward this TCP port on your router to get a High ID and reach more sources.")
                .font(.caption).foregroundStyle(.secondary)
            LabeledContent("Port forwarding") {
                if let m = engine.portMapping {
                    Text("Public TCP port \(String(m.externalPort)) via \(m.gateway)").foregroundStyle(.green)
                } else {
                    Text("Not available. PanMule asks your router or VPN automatically (NAT-PMP); on ProtonVPN use a P2P server with Port Forwarding turned on.")
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent("Download folder") {
                HStack {
                    Text(engine.downloadDir.path).lineLimit(1).truncationMode(.middle)
                    Button("Choose…", action: chooseFolder)
                    Button("Open") { NSWorkspace.shared.open(engine.downloadDir) }
                }
            }
            LabeledContent("Temporary files") {
                HStack {
                    Text(engine.tempDir.path).lineLimit(1).truncationMode(.middle)
                    Button("Open") { NSWorkspace.shared.open(engine.tempDir) }
                }
            }
            Stepper("Max connections per file: \(engine.maxConnectionsPerFile)", value: $engine.maxConnectionsPerFile, in: 5...100, step: 5)
            LabeledContent("User hash") { Text(engine.userHash.hex).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear { portText = String(engine.listenPort) }
    }

    private func applyPort() {
        if let p = UInt16(portText), p > 0 { engine.listenPort = p }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { engine.downloadDir = url }
    }
}
