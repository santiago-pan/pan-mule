import SwiftUI

enum Pane: String, CaseIterable, Identifiable {
    case search = "Search", transfers = "Transfers", servers = "Servers", kad = "Kad", log = "Log"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .search: return "magnifyingglass"
        case .transfers: return "arrow.down.circle"
        case .servers: return "server.rack"
        case .kad: return "point.3.connected.trianglepath.dotted"
        case .log: return "text.alignleft"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var engine: Engine
    @State private var pane: Pane? = .search

    var body: some View {
        NavigationSplitView {
            List(Pane.allCases, selection: $pane) { p in
                Label(p.rawValue, systemImage: p.icon)
                    .badge(p == .transfers ? engine.downloads.filter { $0.status != .completed }.count : 0)
                    .tag(p)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
        } detail: {
            Group {
                switch pane ?? .search {
                case .search: SearchView(showTransfers: { pane = .transfers })
                case .transfers: TransfersView()
                case .servers: ServersView()
                case .kad: KadView()
                case .log: LogView()
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { StatusBar() }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                switch engine.serverState {
                case .disconnected:
                    Button { engine.connectAny() } label: { Label("Connect", systemImage: "bolt.horizontal") }
                        .help("Connect to the ed2k network")
                case .connecting:
                    Button { engine.disconnect() } label: { Label("Cancel", systemImage: "xmark.circle") }
                        .help("Stop connecting")
                case .connected:
                    Button { engine.disconnect() } label: { Label("Disconnect", systemImage: "bolt.horizontal.fill") }
                        .help("Disconnect from the server")
                }
            }
        }
    }
}

struct StatusBar: View {
    @EnvironmentObject var engine: Engine

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 8, height: 8)
                Text(stateText).lineLimit(1)
            }
            if engine.isConnected {
                Text(engine.isLowID ? "Low ID" : "High ID")
                    .foregroundStyle(engine.isLowID ? .orange : .green)
                    .help(engine.isLowID
                          ? "Other clients can't connect to you. Forward TCP port \(engine.listenPort) on your router, or turn on port forwarding in your VPN, to get a High ID and reach more sources."
                          : "Other clients can connect to you directly.")
                Text("\(engine.serverUsers.formatted()) users · \(engine.serverFiles.formatted()) files")
                    .foregroundStyle(.secondary)
            }
            Divider().frame(height: 12)
            HStack(spacing: 6) {
                Circle().fill(kadColor).frame(width: 8, height: 8)
                Text(kadText).lineLimit(1)
            }
            .help("Kad: the serverless eMule network. It works behind VPNs.")
            Spacer()
            Label(formatRate(engine.totalRate), systemImage: "arrow.down")
                .monospacedDigit()
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var kadColor: Color {
        switch engine.kadState {
        case .connected: return .green
        case .bootstrapping: return .yellow
        default: return .red
        }
    }

    private var kadText: String {
        switch engine.kadState {
        case .connected: return "Kad: \(engine.kadAlive) live contacts"
        case .bootstrapping: return "Kad: connecting…"
        case .noContacts: return "Kad: no contacts"
        case .stopped: return "Kad: off"
        }
    }

    private var dotColor: Color {
        switch engine.serverState {
        case .connected: return .green
        case .connecting: return .yellow
        case .disconnected: return .red
        }
    }

    private var stateText: String {
        switch engine.serverState {
        case .connected(let name): return "Connected to \(name)"
        case .connecting(let name): return "Connecting to \(name)…"
        case .disconnected: return "Not connected"
        }
    }
}

struct LogView: View {
    @EnvironmentObject var engine: Engine

    var body: some View {
        ScrollViewReader { proxy in
            List(engine.logLines) { line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(line.date, format: .dateTime.hour().minute().second())
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text(line.text).textSelection(.enabled)
                }
                .font(.callout)
                .id(line.id)
            }
            .onChange(of: engine.logLines.count) { _ in
                if let last = engine.logLines.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
        .navigationTitle("Log")
    }
}
