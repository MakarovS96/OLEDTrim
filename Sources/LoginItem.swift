import AppKit
import ServiceManagement
import SwiftUI

protocol LoginItemService: AnyObject {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

// Service Management is authoritative. Do not cache a separate preference
// that could diverge when the user changes Login Items in System Settings.
@MainActor final class LoginItem: ObservableObject {
    private let service: LoginItemService
    private let openSettings: () -> Void
    @Published private var status: SMAppService.Status
    @Published private(set) var message = ""
    var enabled: Bool { status == .enabled }
    var needsApproval: Bool { status == .requiresApproval }

    init(service: LoginItemService = SMAppService.mainApp,
         openSettings: @escaping () -> Void = { SMAppService.openSystemSettingsLoginItems() }) {
        self.service = service
        self.openSettings = openSettings
        status = service.status
    }

    func refresh() {
        let value = service.status
        if status != value {
            status = value
            message = ""
        }
    }

    func setEnabled(_ value: Bool) {
        refresh()
        message = ""
        if value && needsApproval {
            openSettings()
            return
        }
        guard value != enabled || (!value && needsApproval) else { return }
        do {
            if value { try service.register() }
            else { try service.unregister() }
            refresh()
            if value != (enabled || needsApproval) {
                message = "macOS did not confirm the login item change."
            }
        } catch {
            refresh()
            if enabled != value || needsApproval {
                message = "Could not update the login item. " + error.localizedDescription
            }
        }
    }

    func manage() { openSettings() }

    static func isLoginLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == kAEOpenApplication else { return false }
        let reason = event.paramDescriptor(forKeyword: keyAEPropData)
        return reason?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}

struct LoginToggle: View {
    @ObservedObject var login: LoginItem

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Open at Login")
                Spacer()
                Toggle("Open at Login", isOn: Binding(
                    get: { login.enabled },
                    set: { login.setEnabled($0) }
                )).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .accessibilityLabel("Open at Login")
            }.help("Start OLEDTrim in the menu bar with the calibration window closed")
            if login.needsApproval || !login.message.isEmpty {
                Text(login.message.isEmpty ? "Approve OLEDTrim in Login Items to open it at login." : login.message)
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .lineLimit(3)
                VStack(alignment: .leading, spacing: 5) {
                    Button("Open Login Items") { login.manage() }
                    if login.needsApproval {
                        Button("Remove Login Item") { login.setEnabled(false) }
                    }
                }.font(.caption).buttonStyle(.borderless)
            }
        }.onAppear { login.refresh() }
    }
}
