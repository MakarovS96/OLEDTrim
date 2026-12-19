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
                message = "macOS не подтвердила изменение автозапуска."
            }
        } catch {
            refresh()
            if enabled != value || needsApproval {
                message = "Не удалось изменить автозапуск. " + error.localizedDescription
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
                Text("Запускать при входе в macOS")
                Spacer()
                Toggle("Запускать при входе в macOS", isOn: Binding(
                    get: { login.enabled },
                    set: { login.setEnabled($0) }
                )).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .accessibilityLabel("Запускать при входе в macOS")
            }.help("Запускать OLEDTrim в строке меню без открытия окна")
            if login.needsApproval || !login.message.isEmpty {
                Text(login.message.isEmpty ? "Для запуска нужно разрешение macOS." : login.message)
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .lineLimit(3)
                VStack(alignment: .leading, spacing: 5) {
                    Button("Открыть объекты входа") { login.manage() }
                    if login.needsApproval {
                        Button("Отменить регистрацию") { login.setEnabled(false) }
                    }
                }.font(.caption).buttonStyle(.borderless)
            }
        }.onAppear { login.refresh() }
    }
}
