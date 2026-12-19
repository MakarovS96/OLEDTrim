// Standalone model tests. Both the login service and the Settings action are fakes.
import AppKit
import ServiceManagement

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
        login.setEnabled(false)
        check(service.status == .notRegistered && !login.needsApproval, "Cancel pending registration")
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
