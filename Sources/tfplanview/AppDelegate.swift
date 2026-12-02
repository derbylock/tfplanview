import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let config: PlanRunner.Config
    private let preloaded: LoadState?
    private var appState: AppState?
    private var window: NSWindow?
    private var signalSources: [DispatchSourceSignal] = []

    init(config: PlanRunner.Config, preloaded: LoadState?) {
        self.config = config
        self.preloaded = preloaded
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppearanceManager.shared.apply()
        installSignalCleanup()

        let state = AppState(config: config, preloaded: preloaded)
        appState = state

        let root = ContentView(state: state)
            .frame(minWidth: 780, minHeight: 460)

        let hosting = NSHostingView(rootView: root)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "tfplanview"
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("tfplanview.main")
        window.makeKeyAndOrderFront(nil)
        window.tabbingMode = .disallowed

        self.window = window

        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// A --apply run keeps the saved plan (secrets included) until applied;
    /// remove it when the app quits.
    func applicationWillTerminate(_ notification: Notification) {
        cleanupPlanFile()
    }

    /// `kill` / Ctrl-C do not run applicationWillTerminate — handle the common
    /// termination signals so a retained plan file never outlives the process.
    private func installSignalCleanup() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                self?.cleanupPlanFile()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func cleanupPlanFile() {
        // The plan file lives in a private tfplanview-<uuid> directory;
        // remove the whole directory.
        if let planFile = appState?.loaded?.planFile {
            try? FileManager.default.removeItem(atPath: (planFile as NSString).deletingLastPathComponent)
        }
    }
}
