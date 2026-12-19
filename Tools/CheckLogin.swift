// Standalone model tests. Both the login service and the Settings action are fakes.
import AppKit
import ServiceManagement
import SwiftUI

private final class StubLoginService: LoginItemService {
    struct Refused: Error {}
    var status: SMAppService.Status = .notRegistered
    var registrationStatus: SMAppService.Status = .enabled
    var failRegistration = false
    var failRemoval = false
    private(set) var calls: [String] = []

    func register() throws {
        calls.append("register")
        if failRegistration { throw Refused() }
        status = registrationStatus
    }

    func unregister() throws {
        calls.append("unregister")
        if failRemoval { throw Refused() }
        status = .notRegistered
    }
}

private func check(_ condition: Bool, _ reason: String, line: Int = #line) {
    if !condition {
        print("FAIL CheckLogin.swift:\(line) — \(reason)")
        exit(1)
    }
}

@main @MainActor struct CheckLogin {
    // Exercise the actual LoginToggle shared by both panels. The mouse events
    // are local to this test process and the panel is transparent and inert.
    static func pressCancelRegistration(_ login: LoginItem) {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        let host = NSHostingView(rootView: LoginToggle(login: login).frame(width: 332))
        let frame = NSRect(x: 0, y: 0, width: 332, height: host.fittingSize.height)
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        // Bottom, leading-aligned action. Queue both events before dispatch
        // so the control can track mouse-up during its mouse-down handler.
        for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: kind, location: NSPoint(x: 56, y: 7),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            NSApp.postEvent(event, atStart: false)
        }
        let deadline = Date(timeIntervalSinceNow: 1)
        while login.needsApproval && Date() < deadline {
            if let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            NSApp.updateWindows()
        }
    }

    static func checkLaunchEvents() {
        func event(_ id: AEEventID, reason: OSType? = nil) -> NSAppleEventDescriptor {
            let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: id,
                                               targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            if let reason {
                event.setParam(NSAppleEventDescriptor(enumCode: reason), forKeyword: keyAEPropData)
            }
            return event
        }
        check(!LoginItem.isLoginLaunch(nil), "Missing event")
        check(!LoginItem.isLoginLaunch(event(kAEOpenApplication)), "Normal launch")
        check(!LoginItem.isLoginLaunch(event(kAEOpenApplication, reason: 0)), "Unrelated launch reason")
        let login = event(kAEOpenApplication, reason: keyAELaunchedAsLogInItem)
        check(LoginItem.isLoginLaunch(login), "Launch at login")
        let reopen = event(kAEReopenApplication, reason: keyAELaunchedAsLogInItem)
        check(!LoginItem.isLoginLaunch(reopen), "Reopen should show the window")
        print("PASS synthetic launch events")
    }

    static func main() {
        checkLaunchEvents()
        let service = StubLoginService()
        var settingsRequests = 0
        let login = LoginItem(service: service, openSettings: { settingsRequests += 1 })
        check(!login.enabled && !login.needsApproval && service.calls.isEmpty, "Initial state")
        login.setEnabled(true)
        check(login.enabled && service.calls == ["register"], "Enable")
        login.setEnabled(true)
        login.setEnabled(false)
        login.setEnabled(false)
        check(!login.enabled && service.calls == ["register", "unregister"], "Disable")
        check(settingsRequests == 0, "Normal toggles opened Settings")
        print("PASS enable and disable")

        service.registrationStatus = .requiresApproval
        login.setEnabled(true)
        check(!login.enabled && login.needsApproval && settingsRequests == 0, "Approval pending")
        let previousCalls = service.calls
        login.setEnabled(true)
        check(settingsRequests == 1 && service.calls == previousCalls, "Pending item needs Settings")
        login.manage()
        check(settingsRequests == 2, "Manage action")
        service.status = .enabled
        login.refresh()
        check(login.enabled && !login.needsApproval, "External approval")
        service.status = .requiresApproval
        login.refresh()
        check(!login.enabled && login.needsApproval, "External revocation")
        service.status = .notRegistered
        login.refresh()
        check(!login.enabled && !login.needsApproval, "External removal")
        check(service.calls == previousCalls && settingsRequests == 2, "Refresh had side effects")
        service.status = .requiresApproval
        login.refresh()
        service.failRemoval = true
        login.setEnabled(false)
        check(login.needsApproval && !login.message.isEmpty, "Pending removal failure hidden")
        service.failRemoval = false
        let beforeCancel = service.calls
        pressCancelRegistration(login)
        check(service.status == .notRegistered && !login.needsApproval && login.message.isEmpty, "Cancel button")
        check(service.calls == beforeCancel + ["unregister"] && settingsRequests == 2, "Unexpected cancel action")
        print("PASS pending registration cancellation through LoginToggle")
        print("PASS pending approval and external changes")

        service.registrationStatus = .enabled
        service.failRegistration = true
        login.setEnabled(true)
        check(!login.enabled && !login.message.isEmpty, "Registration exception")
        service.failRegistration = false
        login.setEnabled(true)
        check(login.enabled, "Registration retry")
        service.failRemoval = true
        login.setEnabled(false)
        check(login.enabled && !login.message.isEmpty, "Removal exception")
        service.failRemoval = false
        login.setEnabled(false)
        check(!login.enabled, "Removal retry")
        service.registrationStatus = .notFound
        login.setEnabled(true)
        check(!login.enabled && !login.needsApproval && !login.message.isEmpty, "Missing login item")
        service.status = .enabled
        login.refresh()
        check(login.enabled && login.message.isEmpty, "External change should clear stale error")
        print("PASS service errors and retries")
    }
}
