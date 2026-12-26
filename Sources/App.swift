import AppKit
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private(set) var window: NSWindow!
    private(set) var status: NSStatusItem!
    let popover = NSPopover()
    let shortcuts = NSMenu()
    private var resumeTask: Task<Void, Never>?
    private var quitting = false
    private var session: Session!
    private let login = LoginItem()
    private var displayTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let fromLogin = LoginItem.isLoginLaunch(NSAppleEventManager.shared().currentAppleEvent)
        do {
            session = try Session(Renderer())
        } catch {
            ProfileStore(.standard).disableAfterStartupFailure()
            NSAlert(error: error).runModal()
            NSApp.terminate(nil)
            return
        }
        configureSettingsWindow()
        configureMainMenu()
        configureMenuBar()
        observeSession()
        observeSystemEvents()

        if fromLogin {
            // At login a USB-C monitor may take as long to appear as after sleep.
            session.suspend()
            resume()
        } else {
            show()
            session.restore()
        }
    }

    private func configureSettingsWindow() {
        let view = NSHostingView(rootView: Controls(session: session, login: login))
        window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                          styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.delegate = self
        window.title = "OLEDTrim"
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .windowBackgroundColor
        window.contentView = view
        // Let AppKit hide settings on focus loss without closing the wizard.
        window.hidesOnDeactivate = true
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.setContentSize(view.fittingSize)
    }

    private func configureMainMenu() {
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "OLEDTrim", action: nil, keyEquivalent: "")
        let appMenu = NSMenu()
        item.submenu = appMenu
        appMenu.addItem(withTitle: "Show OLEDTrim", action: #selector(show), keyEquivalent: "0").target = self
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit OLEDTrim", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
    }

    private func configureMenuBar() {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let content = StatusControls(session: session, login: login,
            showWindow: { [weak self] in self?.show() },
            quit: { NSApp.terminate(nil) })
        let controller = NSHostingController(rootView: content)
        controller.sizingOptions = [.preferredContentSize]
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false

        shortcuts.autoenablesItems = false

        // Keeping status.menu set would take over both mouse buttons.
        if let button = status.button {
            button.target = self
            button.action = #selector(statusClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("OLEDTrim")
        }
    }

    private func observeSession() {
        session.statusChanged = { [weak self] in self?.syncStatus() }
        session.displayChanged = { [weak self] in
            guard let self, self.window.isVisible else { return }
            self.positionWindow()
        }
        syncStatus()
    }

    private func observeSystemEvents() {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(reopenRequested(_:)), name: SingleInstance.reopen, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)

        let workspace = NSWorkspace.shared.notificationCenter
        let sleepEvents = [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification,
                           NSWorkspace.sessionDidResignActiveNotification]
        let wakeEvents = [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification,
                          NSWorkspace.sessionDidBecomeActiveNotification]
        for name in sleepEvents {
            workspace.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        for name in wakeEvents {
            workspace.addObserver(self, selector: #selector(resume), name: name, object: nil)
        }

        displayTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenChanged() }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        login.refresh()
    }

    @objc func statusClicked(_ sender: NSStatusBarButton) {
        handleStatusClick(sender, secondary: NSApp.currentEvent?.type == .rightMouseUp)
    }

    func handleStatusClick(_ sender: NSStatusBarButton, secondary: Bool) {
        login.refresh()
        if secondary {
            popover.close()
            rebuildShortcuts()
            shortcuts.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 4), in: sender)
        } else if popover.isShown {
            popover.close()
        } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window, !quitting else { return }
        session.cancelTrial()
        session.calibrationTarget = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.quitting, !self.window.isVisible else { return }
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc func show() {
        popover.close()
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        positionWindow()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func positionWindow() {
        guard let screen = session.settingsScreen else { return }
        let frame = screen.visibleFrame
        let x = (frame.midX - window.frame.width / 2).rounded()
        let y = (frame.midY - window.frame.height / 2).rounded()
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func syncStatus() {
        // Capture excludes our own windows. Keep settings above Glass only
        // while starting or running so it cannot paint over the preview.
        let level: NSWindow.Level = session.activeCount > 0 ? .floating : .normal
        if window.level != level { window.level = level }

        status.button?.image = NSImage(systemSymbolName: session.statusSymbol, accessibilityDescription: "OLEDTrim")
        let rows = session.displays.map { session.displayTitle($0) + " · " + session.stateTitle($0) }
        status.button?.toolTip = (["OLEDTrim"] + (rows.isEmpty ? [session.displayHint] : rows)).joined(separator: "\n")
    }

    private func rebuildShortcuts() {
        session.checkDisplay()
        shortcuts.removeAllItems()
        shortcuts.addItem(withTitle: "Show OLEDTrim", action: #selector(show), keyEquivalent: "").target = self
        for screen in session.displays {
            let verb = session.isOn(screen) ? "Stop Correction" : "Enable Correction"
            let title = verb + " · " + session.displayTitle(screen)
            let item = shortcuts.addItem(withTitle: title, action: #selector(toggleDisplay(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = screen
            item.isEnabled = session.canToggle(screen)
        }
        for entry in session.waitingProfiles {
            let item = shortcuts.addItem(withTitle: "Cancel Auto-Resume · " + entry.name,
                                         action: #selector(cancelResume(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = entry.key
        }
        shortcuts.addItem(.separator())
        shortcuts.addItem(withTitle: "Quit OLEDTrim", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func cancelResume(_ sender: NSMenuItem) {
        if let key = sender.representedObject as? String { session.cancelResume(for: key) }
    }

    @objc private func toggleDisplay(_ sender: NSMenuItem) {
        guard let screen = sender.representedObject as? Target else { return }
        session.toggle(screen)
        if session.permissionMissing(for: screen) {
            session.selectDisplay(screen.id)
            show()
        }
    }

    @objc func screenChanged() {
        session.checkDisplay()
    }

    @objc func suspend(_ notification: Notification) {
        resumeTask?.cancel()
        let sleeping = notification.name == NSWorkspace.screensDidSleepNotification
                    || notification.name == NSWorkspace.willSleepNotification
        session.suspend(forSleep: sleeping)
    }

    @objc func resume() {
        resumeTask?.cancel()
        resumeTask = Task { [weak self] in
            // Allow a USB-C monitor time to reappear after wake.
            for _ in 0..<20 {
                if !Target.available().isEmpty { break }
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            }
            guard !Task.isCancelled, let self, !self.quitting else { return }
            self.session.restore()
        }
    }

    @objc private func reopenRequested(_ notification: Notification) {
        if !quitting { show() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        quitting = true
        DistributedNotificationCenter.default().removeObserver(self, name: SingleInstance.reopen, object: nil)
        displayTimer?.invalidate()
        resumeTask?.cancel()
        session?.suspend()
    }
}

@main @MainActor struct OLEDTrim {
    static func main() {
        let arguments = CommandLine.arguments
        #if LIVE_COMPARISON
        guard arguments.count > 1 else { return }
        LiveProbe.run(arguments)
        #else
        if arguments.contains("--self-test") { return runCheck(runTests) }
        if arguments.contains("--panel-test") { return runCheck(testPanel) }

        let instance: SingleInstance
        do {
            guard let owner = try SingleInstance.acquire() else { return }
            instance = owner
        } catch {
            _ = NSApplication.shared
            NSAlert(error: error).runModal()
            exit(1)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime((instance, delegate)) { app.run() }
        #endif
    }

    private static func runCheck(_ check: () throws -> Void) {
        _ = NSApplication.shared
        do {
            try check()
        } catch {
            print("FAIL:", error.localizedDescription)
            exit(1)
        }
    }
}
