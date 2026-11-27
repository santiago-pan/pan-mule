import SwiftUI
import AppKit

struct SearchView: View {
    @EnvironmentObject var engine: Engine
    var showTransfers: () -> Void

    @State private var type: FileType = .any
    @State private var showFilters = false
    @State private var minMB = ""
    @State private var maxMB = ""
    @State private var ext = ""
    @State private var minSources = ""
    @State private var selection = Set<SearchResult.ID>()
    @State private var sortOrder = [KeyPathComparator(\SearchResult.sources, order: .reverse)]
    @State private var filterText = ""

    private var rows: [SearchResult] {
        let f = filterText.trimmingCharacters(in: .whitespaces).lowercased()
        let base = f.isEmpty ? engine.results : engine.results.filter { $0.name.lowercased().contains(f) }
        return base.sorted(using: sortOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            if showFilters { filterBar }
            Divider()
            resultsTable
            Divider()
            footer
        }
        .navigationTitle("Search")
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            TextField("Search the ed2k network", text: $engine.searchText)
                .textFieldStyle(.roundedBorder)
                .onSubmit(runSearch)
            Picker("Network", selection: $engine.searchNetwork) {
                ForEach(SearchNetwork.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 120)
            .help("Kad searches the serverless network and works behind VPNs. Server asks the connected ed2k server.")
            Picker("Type", selection: $type) {
                ForEach(FileType.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .frame(width: 120)
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showFilters.toggle() }
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle" + (hasFilters ? ".fill" : ""))
            }
            .buttonStyle(.borderless)
            .help("Size, extension and availability filters")
            Button("Search", action: runSearch)
                .keyboardShortcut(.defaultAction)
                .disabled(!engine.canSearch || engine.searchText.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(10)
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            LabeledContent("Min size") {
                TextField("MB", text: $minMB).frame(width: 70)
            }
            LabeledContent("Max size") {
                TextField("MB", text: $maxMB).frame(width: 70)
            }
            LabeledContent("Extension") {
                TextField("e.g. pdf", text: $ext).frame(width: 80)
            }
            LabeledContent("Min sources") {
                TextField("", text: $minSources).frame(width: 50)
            }
            Spacer()
            if hasFilters {
                Button("Clear") { minMB = ""; maxMB = ""; ext = ""; minSources = "" }
                    .buttonStyle(.borderless)
            }
        }
        .textFieldStyle(.roundedBorder)
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    private var hasFilters: Bool { !(minMB + maxMB + ext + minSources).isEmpty }

    private var resultsTable: some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { r in
                HStack(spacing: 6) {
                    Image(systemName: icon(for: r))
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    Text(r.name).lineLimit(1).help(r.name)
                    if engine.isDownloading(r.hash) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
                            .help("Already in Transfers")
                    }
                }
            }
            .width(min: 260, ideal: 460)
            TableColumn("Size", value: \.size) { r in
                Text(r.sizeText).monospacedDigit()
            }
            .width(min: 70, ideal: 85)
            TableColumn("Sources", value: \.sources) { r in
                AvailabilityView(sources: r.sources)
            }
            .width(min: 70, ideal: 80)
            TableColumn("Complete", value: \.completeSources) { r in
                Text("\(r.completeSources)").monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 70)
            TableColumn("Type", value: \.ext) { r in
                Text(r.ext.uppercased()).foregroundStyle(.secondary)
            }
            .width(min: 40, ideal: 55)
            TableColumn("Length", value: \.length) { r in
                Text(r.lengthText).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 50, ideal: 60)
            TableColumn("Info", value: \.codec) { r in
                Text([r.artist, r.codec, r.bitrate > 0 ? "\(r.bitrate) kbps" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 60, ideal: 140)
        }
        .contextMenu(forSelectionType: SearchResult.ID.self) { ids in
            Button("Download") { download(ids) }
            Button("Copy ed2k Link") { copyLinks(ids) }
        } primaryAction: { ids in
            download(ids)
        }
        .overlay {
            if engine.results.isEmpty {
                emptyState
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if engine.searching {
            ProgressView(engine.searchStatus)
        } else if engine.searchNetwork == .kad && !engine.canSearch {
            ContentUnavailableView {
                Label("Kad has no contacts", systemImage: "point.3.connected.trianglepath.dotted")
            } description: {
                Text("Open the Kad pane and import a nodes.dat file to join the Kad network.")
            }
        } else if engine.searchNetwork == .server && !engine.isConnected {
            ContentUnavailableView {
                Label("Not connected", systemImage: "bolt.horizontal")
            } description: {
                Text(engine.serverState == .disconnected ? "Connect to an ed2k server to search." : "Connecting to the network…")
            } actions: {
                if engine.serverState == .disconnected {
                    Button("Connect") { engine.connectAny() }
                }
            }
        } else if !engine.searchStatus.isEmpty {
            if engine.searchStatus.hasPrefix("The server didn't answer") {
                ContentUnavailableView("No answer from the server", systemImage: "exclamationmark.bubble",
                                       description: Text(engine.searchStatus))
            } else {
                ContentUnavailableView.search
            }
        } else {
            ContentUnavailableView("Search for files", systemImage: "magnifyingglass",
                                   description: Text("Type a few words and press Return. Double-click a result to download it."))
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if engine.searching { ProgressView().controlSize(.small) }
            Text(engine.searchStatus).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if !engine.results.isEmpty {
                TextField("Filter results", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
            }
            if engine.moreAvailable {
                Button("More Results") { engine.searchMore() }
                    .disabled(engine.searching)
            }
            Button("Download") { download(selection) }
                .disabled(selection.isEmpty)
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func runSearch() {
        let mb: (String) -> UInt64? = { s in Double(s.replacingOccurrences(of: ",", with: ".")).map { UInt64($0 * 1_048_576) } }
        var q = SearchQuery(text: engine.searchText, type: type)
        q.minSize = mb(minMB)
        q.maxSize = mb(maxMB)
        q.ext = ext.isEmpty ? nil : ext
        q.minSources = UInt32(minSources)
        selection = []
        filterText = ""
        engine.search(q)
    }

    private func download(_ ids: Set<SearchResult.ID>) {
        let chosen = engine.results.filter { ids.contains($0.id) }
        chosen.forEach { engine.download($0) }
        if !chosen.isEmpty && ids.count == 1 { /* stay here so more files can be picked */ }
    }

    private func copyLinks(_ ids: Set<SearchResult.ID>) {
        let links = engine.results.filter { ids.contains($0.id) }.map { r in
            "ed2k://|file|\(r.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? r.name)|\(r.size)|\(r.hash.hex)|/"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
    }

    private func icon(for r: SearchResult) -> String {
        switch r.type.lowercased() {
        case "audio": return "music.note"
        case "video": return "film"
        case "image": return "photo"
        case "doc": return "doc.text"
        case "pro": return ["zip", "rar", "7z", "gz", "tar"].contains(r.ext) ? "archivebox" : (["iso", "img", "bin", "nrg"].contains(r.ext) ? "opticaldisc" : "app")
        default: return "doc"
        }
    }
}

/// Source count with a small availability meter.
struct AvailabilityView: View {
    let sources: UInt32

    var body: some View {
        HStack(spacing: 5) {
            HStack(spacing: 1.5) {
                ForEach(0..<4) { i in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(i < level ? color : Color.secondary.opacity(0.25))
                        .frame(width: 3, height: 5 + CGFloat(i) * 2)
                }
            }
            .frame(height: 11, alignment: .bottom)
            Text("\(sources)").monospacedDigit()
        }
    }

    private var level: Int { sources >= 50 ? 4 : sources >= 10 ? 3 : sources >= 3 ? 2 : sources >= 1 ? 1 : 0 }
    private var color: Color { level >= 3 ? .green : level == 2 ? .yellow : .orange }
}
