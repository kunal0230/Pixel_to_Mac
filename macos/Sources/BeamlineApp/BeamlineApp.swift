import SwiftUI
import AppKit

@main
struct BeamlineApp: App {
    @State private var store = BeamlineStore()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Beamline") {
            ContentView(store: store)
                .frame(minWidth: 960, minHeight: 640)
        }
        .defaultSize(width: 1120, height: 740)
        .windowToolbarStyle(.unified)

        MenuBarExtra {
            MenuBarView(store: store)
        } label: {
            if store.activeTransferCount > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "bolt.horizontal.fill")
                    Text(String(format: "%.0f MB/s", store.totalLiveMBps))
                        .monospacedDigit()
                }
            } else {
                Image(systemName: "bolt.horizontal.fill")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
