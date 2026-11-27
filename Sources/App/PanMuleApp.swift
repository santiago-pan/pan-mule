import SwiftUI
import AppKit

let sharedEngine = Engine()

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if sharedEngine.serverState == .disconnected { sharedEngine.connectAny() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        sharedEngine.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { _ = sharedEngine.addLinks(url.absoluteString.removingPercentEncoding ?? url.absoluteString) }
    }
}

@main
struct PanMuleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @ObservedObject var engine = sharedEngine

    var body: some Scene {
        WindowGroup("PanMule") {
            ContentView()
                .environmentObject(engine)
                .frame(minWidth: 900, minHeight: 560)
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Connect to Network") { engine.connectAny() }
                    .keyboardShortcut("k", modifiers: [.command])
                Button("Disconnect") { engine.disconnect() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
            }
        }
        Settings {
            SettingsView().environmentObject(engine)
        }
    }
}
