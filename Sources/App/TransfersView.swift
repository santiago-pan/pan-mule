import SwiftUI
import AppKit

struct TransfersView: View {
    @EnvironmentObject var engine: Engine
    @State private var selection = Set<Download.ID>()
    @State private var linkText = ""
    @State private var linkMessage = ""
    @State private var confirmDelete: [Download] = []

    private var selected: [Download] { engine.downloads.filter { selection.contains($0.id) } }

    var body: some View {
        VSplitView {
            VStack(spacing: 0) {
                addLinkBar
                Divider()
                table
            }
            .frame(minHeight: 200)
            details
                .frame(minHeight: 150)
        }
        .navigationTitle("Transfers")
        .toolbar {
            ToolbarItemGroup {
                Button { selected.forEach { engine.resume($0) } } label: { Label("Resume", systemImage: "play.fill") }
                    .disabled(!selected.contains { $0.status == .paused || $0.status == .failed })
                Button { selected.forEach { engine.pause($0) } } label: { Label("Pause", systemImage: "pause.fill") }
                    .disabled(!selected.contains { $0.status == .downloading })
                Button { confirmDelete = selected } label: { Label("Remove", systemImage: "trash") }
                    .disabled(selected.isEmpty)
            }
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !confirmDelete.isEmpty }, set: { if !$0 { confirmDelete = [] } })) {
            let unfinished = confirmDelete.contains { $0.status != .completed }
            if unfinished {
                Button("Cancel Download and Delete Data", role: .destructive) {
                    confirmDelete.forEach { engine.remove($0, deleteData: true) }
                    selection = []
                }
            }
            Button(unfinished ? "Remove from List, Keep Data" : "Remove from List") {
                confirmDelete.forEach { engine.remove($0, deleteData: false) }
                selection = []
            }
        } message: {
            Text("Partially downloaded data is deleted permanently if you cancel. Finished files in your download folder are never touched.")
        }
    }

    private var deleteTitle: String {
        confirmDelete.count == 1 ? "Remove “\(confirmDelete[0].name)”?" : "Remove \(confirmDelete.count) transfers?"
    }

    private var addLinkBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "link").foregroundStyle(.secondary)
            TextField("Paste ed2k:// links here", text: $linkText)
                .textFieldStyle(.roundedBorder)
                .onSubmit(addLinks)
            Button("Add", action: addLinks)
                .disabled(linkText.isEmpty)
            if !linkMessage.isEmpty {
                Text(linkMessage).font(.callout).foregroundStyle(.secondary)
            }
            if engine.downloads.contains(where: { $0.status == .completed }) {
                Button("Clear Completed") { engine.clearCompleted() }
            }
        }
        .padding(10)
    }

    private func addLinks() {
        let n = engine.addLinks(linkText)
        linkMessage = n == 0 ? "No ed2k file links found" : "Added \(n)"
        if n > 0 { linkText = "" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { linkMessage = "" }
    }

    private var table: some View {
        Table(engine.downloads, selection: $selection) {
            TableColumn("Name") { d in DownloadNameCell(download: d) }
                .width(min: 220, ideal: 360)
            TableColumn("Size") { d in Text(formatBytes(d.size)).monospacedDigit() }
                .width(min: 70, ideal: 80)
            TableColumn("Progress") { d in DownloadProgressCell(download: d) }
                .width(min: 140, ideal: 220)
            TableColumn("Speed") { d in DownloadSpeedCell(download: d) }
                .width(min: 70, ideal: 85)
            TableColumn("Sources") { d in DownloadSourcesCell(download: d) }
                .width(min: 70, ideal: 90)
            TableColumn("Status") { d in DownloadStatusCell(download: d) }
                .width(min: 90, ideal: 130)
        }
        .contextMenu(forSelectionType: Download.ID.self) { ids in
            let ds = engine.downloads.filter { ids.contains($0.id) }
            if ds.contains(where: { $0.status == .paused || $0.status == .failed }) {
                Button("Resume") { ds.forEach { engine.resume($0) } }
            }
            if ds.contains(where: { $0.status == .downloading }) {
                Button("Pause") { ds.forEach { engine.pause($0) } }
            }
            if let done = ds.first(where: { $0.completedURL != nil }), let url = done.completedURL {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            Button("Copy ed2k Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ds.map(\.ed2kLink).joined(separator: "\n"), forType: .string)
            }
            Divider()
            Button("Remove…") { confirmDelete = ds }
        } primaryAction: { ids in
            if let d = engine.downloads.first(where: { ids.contains($0.id) }), let url = d.completedURL {
                NSWorkspace.shared.open(url)
            }
        }
        .overlay {
            if engine.downloads.isEmpty {
                ContentUnavailableView("No transfers", systemImage: "arrow.down.circle",
                                       description: Text("Double-click a search result, or paste an ed2k link above."))
            }
        }
    }

    @ViewBuilder private var details: some View {
        if selected.count == 1, let d = selected.first {
            DownloadDetail(download: d)
        } else {
            Text(selected.isEmpty ? "Select a transfer to see its sources" : "\(selected.count) transfers selected")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Cells (each observes its download so rows refresh live)

struct DownloadNameCell: View {
    @ObservedObject var download: Download
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: download.status == .completed ? "checkmark.circle.fill" : "doc")
                .foregroundStyle(download.status == .completed ? .green : .secondary)
            Text(download.name).lineLimit(1).help(download.name)
        }
    }
}

struct DownloadProgressCell: View {
    @ObservedObject var download: Download
    var body: some View {
        HStack(spacing: 6) {
            PartBar(parts: download.partProgress, completed: download.status == .completed)
                .frame(height: 10)
            Text(String(format: "%.1f%%", download.progress * 100))
                .monospacedDigit()
                .font(.callout)
                .frame(width: 48, alignment: .trailing)
        }
    }
}

struct DownloadSpeedCell: View {
    @ObservedObject var download: Download
    var body: some View {
        Text(download.status == .downloading ? formatRate(download.rate) : "").monospacedDigit()
    }
}

struct DownloadSourcesCell: View {
    @ObservedObject var download: Download
    var body: some View {
        Text("\(download.activeSources)/\(download.queuedSources)/\(download.sources.count)")
            .monospacedDigit()
            .help("Downloading / on queue / known sources")
    }
}

struct DownloadStatusCell: View {
    @ObservedObject var download: Download
    var body: some View {
        Text(statusText)
            .foregroundStyle(download.status == .failed ? .red : download.status == .completed ? .green : .primary)
            .lineLimit(1)
            .help(download.message)
    }

    private var statusText: String {
        switch download.status {
        case .downloading:
            if download.activeSources > 0 {
                let left = Double(download.size - download.completedBytes)
                if download.rate > 100 {
                    let secs = Int(left / download.rate)
                    return secs > 86400 ? "\(secs / 86400)d left" : secs > 3600 ? "\(secs / 3600)h \((secs / 60) % 60)m left" : "\(secs / 60)m \(secs % 60)s left"
                }
                return "Downloading"
            }
            if download.queuedSources > 0 { return "Waiting in queue" }
            return download.sources.isEmpty ? "Looking for sources" : "Connecting"
        default:
            return download.status.rawValue
        }
    }
}

/// eMule-style part map: grey = missing, blue = in progress, green = verified.
struct PartBar: View {
    let parts: [Double]
    let completed: Bool

    var body: some View {
        Canvas { ctx, size in
            let rect = CGRect(origin: .zero, size: size)
            ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(.secondary.opacity(0.2)))
            guard !parts.isEmpty else { return }
            ctx.clip(to: Path(roundedRect: rect, cornerRadius: 3))
            let w = size.width / CGFloat(parts.count)
            for (i, p) in parts.enumerated() where p > 0 || completed {
                let x = CGFloat(i) * w
                if p >= 1 || completed {
                    ctx.fill(Path(CGRect(x: x, y: 0, width: w + 0.5, height: size.height)), with: .color(.green))
                } else {
                    ctx.fill(Path(CGRect(x: x, y: 0, width: w + 0.5, height: size.height)), with: .color(.blue.opacity(0.25)))
                    ctx.fill(Path(CGRect(x: x, y: size.height * (1 - p), width: w + 0.5, height: size.height * p)), with: .color(.blue))
                }
            }
        }
    }
}

struct DownloadDetail: View {
    @ObservedObject var download: Download

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                Text(download.name).font(.headline).lineLimit(1)
                Spacer()
                Text("\(formatBytes(download.completedBytes)) of \(formatBytes(download.size))")
                    .monospacedDigit().foregroundStyle(.secondary)
                Text("\(download.partCount) parts").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.top, 8)
            if !download.message.isEmpty {
                Text(download.message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.top, 2)
            }
            Table(download.sourceList) {
                TableColumn("Address") { s in Text(s.address).monospacedDigit() }
                    .width(min: 120, ideal: 150)
                TableColumn("Client") { s in Text(s.software).foregroundStyle(.secondary) }
                    .width(min: 80, ideal: 110)
                TableColumn("User") { s in Text(s.nick).lineLimit(1) }
                    .width(min: 80, ideal: 140)
                TableColumn("State") { s in
                    Text(s.stateText).foregroundStyle(s.state == .downloading ? .green : .primary)
                }
                .width(min: 100, ideal: 150)
                TableColumn("Parts") { s in
                    if let ps = s.partStatus {
                        PartBar(parts: ps.map { $0 ? 1 : 0 }, completed: false).frame(height: 8)
                    }
                }
                .width(min: 60, ideal: 120)
                TableColumn("Got") { s in Text(s.downloaded > 0 ? formatBytes(s.downloaded) : "").monospacedDigit() }
                    .width(min: 60, ideal: 70)
                TableColumn("Speed") { s in Text(s.state == .downloading ? formatRate(s.rate) : "").monospacedDigit() }
                    .width(min: 60, ideal: 70)
            }
            .padding(.top, 6)
        }
    }
}
