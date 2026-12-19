import AppKit
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var status: NSStatusItem!
    private let switchItem = NSMenuItem(title: "Включить на TYPEC", action: #selector(toggle), keyEquivalent: "")
    private var session: Session!
    private var watch: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do { session = try Session(Renderer()) }
        catch {
            NSAlert(error: error).runModal()
            NSApp.terminate(nil)
            return
        }
        let view = NSHostingView(rootView: Controls(session: session))
        window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "OLEDTrim"
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(white: 0.087, alpha: 1)
        window.contentView = view
        window.level = .floating
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.setContentSize(view.fittingSize)
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "OLEDTrim", action: nil, keyEquivalent: "")
        let appMenu = NSMenu()
        item.submenu = appMenu
        appMenu.addItem(withTitle: "Показать OLEDTrim", action: #selector(show), keyEquivalent: "0").target = self
        appMenu.addItem(withTitle: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Завершить OLEDTrim", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let shortcuts = NSMenu()
        shortcuts.autoenablesItems = false
        shortcuts.addItem(withTitle: "Показать OLEDTrim", action: #selector(show), keyEquivalent: "").target = self
        switchItem.target = self
        shortcuts.addItem(switchItem)
        shortcuts.addItem(.separator())
        shortcuts.addItem(withTitle: "Завершить OLEDTrim", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = shortcuts
        session.statusChanged = { [weak self] in self?.syncStatus() }
        syncStatus()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        watch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenChanged() }
        }
        show()
    }

    @objc func show() {
        if let screen = Target.locate()?.1 ?? NSScreen.main {
            let r = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: (r.midX-window.frame.width/2).rounded(),
                                          y: (r.midY-window.frame.height/2).rounded()))
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func syncStatus() {
        switchItem.title = session.engaged ? "Остановить коррекцию" : "Включить на TYPEC"
        switchItem.isEnabled = session.engaged || session.target != nil
        status.button?.image = NSImage(systemSymbolName: session.engaged ? "circle.lefthalf.filled" : "circle.dotted",
                                       accessibilityDescription: "OLEDTrim")
        status.button?.toolTip = "OLEDTrim · " + (session.engaged ? "TYPEC" : "Выкл.")
    }

    @objc func toggle() {
        if !session.engaged { show() }
        session.toggle()
    }
    @objc func screenChanged() {
        let old = session.target
        session.checkDisplay()
        if old != session.target { syncStatus() }
    }
    @objc func suspend() { if session.engaged { session.stop("После сна включи коррекцию повторно.") } }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    func applicationWillTerminate(_ notification: Notification) { session?.stop() }
}

@main struct OLEDTrim {
    @MainActor static func main() {
        let app = NSApplication.shared
        if CommandLine.arguments.contains("--self-test") {
            do { try runTests(); return }
            catch { print("FAIL:", error.localizedDescription); exit(1) }
        }
        if CommandLine.arguments.contains("--panel-test") {
            do { try testPanel(); return }
            catch { print("FAIL:", error.localizedDescription); exit(1) }
        }
        let delegate = AppDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
