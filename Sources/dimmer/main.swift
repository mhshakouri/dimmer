import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    let displays = DisplayController()
    var menu: MenuController?
    var keys: BrightnessKeyTap?
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installQuitSignals()
        displays.refresh(forceServices: true)
        displays.observeConfiguration()
        let menu = MenuController(displays: displays)
        menu.install()
        self.menu = menu
        let keys = BrightnessKeyTap(displays: displays)
        keys.start()
        self.keys = keys
        Accessibility.promptIfNeeded()
        DebugLog.line("ready displays \(displays.displays.map(\.name).joined(separator: ", "))")
    }

    func applicationWillTerminate(_ notification: Notification) {
        displays.restoreSoftwareDisabled()
        keys?.stop()
    }

    private func installQuitSignals() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        for sig in [SIGTERM, SIGINT] {
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.run()
