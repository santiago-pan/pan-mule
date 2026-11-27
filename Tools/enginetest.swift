import Foundation
import Combine

// Headless driver for the full engine.
//   PANMULE_HOME=/tmp/x enginetest search <words…>
//   PANMULE_HOME=/tmp/x enginetest get '<ed2k link>' [seconds]

setvbuf(stdout, nil, _IOLBF, 0)
print("start")
let args = Array(CommandLine.arguments.dropFirst())
let engine = Engine()
print("engine ready")
var printedLog = 0
var bag: [AnyCancellable] = []

func flushLog() {
    while printedLog < engine.logLines.count {
        print("LOG", engine.logLines[printedLog].text)
        printedLog += 1
    }
}

let mode = args.first ?? "search"
if mode == "kad" {
    engine.searchNetwork = .kad
    if let path = ProcessInfo.processInfo.environment["NODES"], let data = FileManager.default.contents(atPath: path) {
        print("imported Kad contacts:", engine.importNodesDat(data))
    }
    var kadSearchStarted = false
    var waited = 0
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
        flushLog()
        waited += 2
        print("kad state=\(engine.kadState) live=\(engine.kadAlive) known=\(engine.kadContacts)")
        if !kadSearchStarted && (engine.kadState == .connected || waited >= 30) {
            kadSearchStarted = true
            engine.search(SearchQuery(text: args.dropFirst().joined(separator: " ")))
            print("STATUS", engine.searchStatus)
        } else if kadSearchStarted && !engine.searching {
            print("STATUS", engine.searchStatus)
            for r in engine.results.sorted(by: { $0.sources > $1.sources }).prefix(25) {
                print(String(format: "%5d %-10@ %@", r.sources, r.sizeText, r.name), Download.link(r))
            }
            engine.shutdown()
            exit(0)
        }
        if waited > 120 { print("TIMEOUT"); exit(2) }
    }
    RunLoop.main.run()
}
engine.connectAny()
var didStart = false
let started = Date()
let limit = mode == "get" && args.count > 2 ? Double(args[2])! : 60

Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
    flushLog()
    if Date().timeIntervalSince(started) > limit { print("TIME LIMIT"); engine.shutdown(); exit(3) }
    guard engine.isConnected else { return }
    if !didStart {
        didStart = true
        if mode == "search" {
            engine.search(SearchQuery(text: args.dropFirst().joined(separator: " ")))
        } else {
            print("links recognized:", engine.addLinks(args[1]))
        }
        return
    }
    if mode == "search" {
        if !engine.searching {
            print("STATUS", engine.searchStatus)
            for r in engine.results.sorted(by: { $0.sources > $1.sources }).prefix(25) {
                print(String(format: "%5d %-10@ %@", r.sources, r.sizeText, r.name), Download.link(r))
            }
            exit(0)
        }
    } else if let d = engine.downloads.first {
        let states = Dictionary(grouping: d.sources.values, by: { $0.state.rawValue }).mapValues { $0.count }
        print(String(format: "%.1f%% %@ %@ srcs=%d", d.progress * 100, formatRate(d.rate), d.status.rawValue, d.sources.count), states, d.message)
        for s in d.sources.values where s.state == .downloading || s.state == .queued {
            print("   ", s.address, s.software, s.stateText, formatBytes(s.downloaded))
        }
        if d.status == .completed { print("DONE", d.completedURL?.path ?? ""); exit(0) }
    }
}
RunLoop.main.run()

extension Download {
    static func link(_ r: SearchResult) -> String { "ed2k://|file|\(r.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")|\(r.size)|\(r.hash.hex)|/" }
}
