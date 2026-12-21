import SwiftUI

enum Palette {
    static let panel = Color.primary.opacity(0.055)
    static let background = Color(nsColor: .windowBackgroundColor)
}

extension Session {
    var statusText: String {
        if waitingForDisplay { return "Waiting for display" }
        if paused { return "Correction paused" }
        if target == nil { return displays.isEmpty ? "No active display" : "Select a display" }
        if busy { return "Starting correction…" }
        return running ? "Correction on" : "Correction off"
    }

    var toggleTitle: String {
        if waitingForDisplay { return "Enable Correction" }
        if paused { return "Cancel Auto-Resume" }
        return engaged ? "Stop Correction" : "Enable Correction"
    }

    var displayHint: String {
        if waitingForDisplay { return "Waiting for " + (selectedDisplayName ?? "your display") }
        if !displays.isEmpty { return "Select a Display" }
        return "Connect an external display"
    }

    func displayTitle(_ screen: Target) -> String {
        let matches = displays.filter { $0.name == screen.name }
        guard matches.count > 1, let i = matches.firstIndex(where: { $0.id == screen.id }) else {
            return screen.name
        }
        return "\(screen.name) (\(i + 1))"
    }

    var displayDetails: String {
        guard let screen = target else {
            return displays.isEmpty ? "Use an extended desktop" : "Choose an external display"
        }
        let scale = String(format: "%g×", Double(screen.scale))
        return "\(Int(screen.frame.width)) × \(Int(screen.frame.height))  ·  \(scale)  ·  \(screen.refresh) Hz"
    }
}

private struct DisplayMenu: View {
    @ObservedObject var session: Session

    var body: some View {
        let title = session.target.map(session.displayTitle) ?? session.displayHint
        VStack(alignment: .trailing, spacing: 4) {
            Menu(title) {
                ForEach(session.displays, id: \.id) { screen in
                    Button {
                        session.selectDisplay(screen.id)
                    } label: {
                        let detail = session.displayTitle(screen) + "  ·  \(Int(screen.frame.width)) × \(Int(screen.frame.height))"
                        if session.selectedDisplayID == screen.id {
                            Label(detail, systemImage: "checkmark")
                        } else {
                            Text(detail)
                        }
                    }
                }
            }
            .lineLimit(1).truncationMode(.middle)
            .disabled(session.displays.isEmpty)
            .accessibilityLabel("Display").accessibilityValue(title)
            .help(title)
            Text(session.displayDetails).font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

struct SampleImage: View {
    let image: NSImage
    var body: some View {
        Image(nsImage: image).interpolation(.none)
            .frame(width: TestStrip.size.width, height: TestStrip.size.height)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct SamplePair: View {
    let original: NSImage
    let corrected: NSImage?
    var title = "Corrected"

    var body: some View {
        HStack(spacing: 16) {
            sample("Original", original, .secondary)
            sample(title, corrected, Color.blue)
        }
    }

    private func sample(_ label: String, _ image: NSImage?, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).fontWeight(.semibold).foregroundStyle(color)
            if let image {
                SampleImage(image: image)
            } else {
                ProgressView().controlSize(.small)
                    .frame(width: TestStrip.size.width, height: TestStrip.size.height)
                    .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}

private struct Messages: View {
    @ObservedObject var session: Session

    var body: some View {
        if session.temporaryDisplay || !session.message.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if session.temporaryDisplay {
                    Text("Temporary profile. This display has no unique identifier.")
                }
                if !session.message.isEmpty {
                    Text(session.message)
                    if session.permissionMissing {
                        Button("Open Screen Recording Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                        }.buttonStyle(.borderless)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ShiftControl: View {
    let label: String
    let icon: String
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 14)
                Text(label)
            }.frame(width: 108, alignment: .leading)
            Slider(value: $value, in: -0.35...0.35, step: 0.01)
                .accessibilityLabel(label + " shift")
            Text(String(format: value == 0 ? "%.2f pt" : "%+.2f pt", value))
                .monospacedDigit().foregroundStyle(value == 0 ? Color.secondary : Color.blue)
                .frame(width: 64, alignment: .trailing)
            Stepper(label + " shift", value: $value, in: -0.35...0.35, step: 0.01)
                .labelsHidden().controlSize(.small)
        }
    }
}

private struct Tuning: View {
    @ObservedObject var session: Session
    let login: LoginItem

    private var hint: String {
        switch session.preset {
        case .qdOLED: return "Vertical correction for pink or green edges."
        case .woled: return "Experimental horizontal correction. Check against the original."
        case .rgb: return "Zero shift. Adjust either slider to create a custom profile."
        case .custom: return "Positive shifts move pink down or right and green the other way."
        }
    }

    private var presetPicker: some View {
        Picker("Panel preset", selection: Binding(get: { session.preset }, set: { session.setPreset($0) })) {
            ForEach(PanelPreset.allCases, id: \.self) { preset in
                Text(preset.title).tag(preset)
            }
        }.labelsHidden().accessibilityLabel("Panel preset")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Panel preset").fontWeight(.medium)
                    Spacer()
                    presetPicker.pickerStyle(.segmented).frame(width: 410)
                }
                Text(hint).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ShiftControl(label: "Vertical", icon: "arrow.up.and.down", value: $session.verticalShift)
                ShiftControl(label: "Horizontal", icon: "arrow.left.and.right", value: $session.horizontalShift)
                Divider()
                HStack {
                    Toggle("Right half only", isOn: $session.split)
                        .toggleStyle(.switch).controlSize(.small)
                        .help("Compare live correction on the right with the unchanged left half")
                    Spacer()
                    Button("Reset") { session.reset() }.buttonStyle(.borderless)
                        .help("Reset this display’s correction settings")
                }
            }.disabled(session.target == nil)
            Divider()
            LoginToggle(login: login)
        }.padding(16)
    }
}

private struct CorrectionStatus: View {
    @ObservedObject var session: Session

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(session.paused ? Color.orange : session.engaged ? Color.blue : .secondary)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 4) {
                Text(session.statusText).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button(session.paused ? "Cancel Auto-Resume" : session.toggleTitle) {
                if session.paused { session.cancelResume() } else { session.toggle() }
            }.buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!session.canToggle && !session.paused)
        }
    }

    private var detail: String {
        if session.waitingForDisplay { return "Correction resumes when the display reconnects." }
        if session.paused { return "Cancel auto-resume to keep correction off." }
        if session.target == nil { return session.displayHint }
        if session.engaged { return "Frames stay on this Mac. Moving content is skipped." }
        return "Only live correction requires Screen Recording access."
    }
}

@MainActor private func availableHeight(for target: Target?) -> CGFloat {
    let screen = NSScreen.screens.first {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == target?.id
    } ?? NSScreen.main
    return screen?.visibleFrame.height ?? 800
}

struct Controls: View {
    @ObservedObject var session: Session
    let login: LoginItem

    var body: some View {
        Group {
            if let start = session.calibrationTarget, session.target == start {
                CalibrationWizard(session: session, target: start).id(start.id)
            } else {
                dashboard
            }
        }
        .frame(width: 672, height: min(646, max(380, availableHeight(for: session.target) - 56)))
        .background(Palette.background).tint(Color.blue)
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            HStack {
                Label("OLEDTrim", systemImage: "display")
                    .font(.system(size: 20, weight: .semibold))
                Spacer()
                DisplayMenu(session: session).frame(width: 286)
            }.padding(.horizontal, 26).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Messages(session: session)
                    SamplePair(original: session.original, corrected: session.preview)
                    HStack {
                        Text("Look for colored edges at your normal reading distance.")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            session.calibrationTarget = session.target
                        } label: {
                            Label("Calibrate…", systemImage: "slider.horizontal.3")
                        }.disabled(session.target == nil)
                    }
                    Tuning(session: session, login: login)
                        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 16))
                }.frame(width: 620).padding(.vertical, 16)
            }
            Divider()
            CorrectionStatus(session: session).padding(.horizontal, 26).padding(.vertical, 16)
        }
    }
}

// The popover supplies one continuous system material behind the controls.
struct StatusControls: View {
    @ObservedObject var session: Session
    let login: LoginItem
    let showWindow: () -> Void
    let quit: () -> Void

    private final class Sections: ObservableObject {
        @Published var expanded = true
        @Published var samples = false
    }
    @StateObject private var sections = Sections()

    var body: some View {
        let limit = max(340, availableHeight(for: nil) - 36)
        ViewThatFits(in: .vertical) {
            panel.fixedSize(horizontal: false, vertical: true)
            ScrollView { panel }.frame(height: limit)
        }
        .frame(width: 308).frame(maxHeight: limit)
        .fixedSize(horizontal: false, vertical: true)
        .tint(.blue)
        .onChange(of: session.selectedDisplayID) { _, _ in sections.expanded = true }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 8) {
                HStack {
                    Text("OLEDTrim").font(.headline)
                    Spacer()
                    if session.paused {
                        Button("Cancel Auto-Resume") { session.cancelResume() }.buttonStyle(.borderless)
                    } else {
                        Text(session.busy ? "Starting…" : session.running ? "On" : "Off")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("Live correction", isOn: Binding(get: { session.isOn }, set: {
                            if $0 != session.isOn { session.toggle() }
                        })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .disabled(!session.canToggle)
                            .help(session.canToggle ? session.toggleTitle : session.displayHint)
                    }
                }
                shiftSlider(horizontal: false)
                Messages(session: session)
                Divider()
            }.padding(.horizontal, 14).padding(.top, 12)
            heading("Displays")
            if session.target == nil {
                Text(session.displayHint).font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.bottom, 8)
            }
            ForEach(session.displays, id: \.id) { screen in
                let selected = session.selectedDisplayID == screen.id
                displayRow(screen, selected)
                if selected && sections.expanded { options }
            }
            if session.target == nil {
                LoginToggle(login: login).padding(.horizontal, 14).padding(.vertical, 7)
            }
            if !sections.expanded || session.target == nil || session.displays.last?.id != session.selectedDisplayID {
                Divider().padding(.horizontal, 14).padding(.top, 5)
            }
            VStack(alignment: .leading, spacing: 0) {
                action("Calibration…") {
                    showWindow()
                    session.calibrationTarget = session.target
                }.disabled(session.target == nil)
                action("OLEDTrim Settings…", showWindow)
                action("Quit OLEDTrim", quit)
            }.padding(.horizontal, 14).padding(.vertical, 7)
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.top, 9).padding(.bottom, 5)
    }

    private func action(_ title: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func displayRow(_ screen: Target, _ selected: Bool) -> some View {
        Button {
            if selected { sections.expanded.toggle() }
            else { session.selectDisplay(screen.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "display").font(.system(size: 14))
                    .foregroundStyle(selected ? Color.white : .secondary)
                    .frame(width: 26, height: 26)
                    .background(selected ? Color.blue : Color.primary.opacity(0.13), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.displayTitle(screen)).lineLimit(1).truncationMode(.middle)
                    if selected {
                        Text(session.displayDetails).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: sections.expanded ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.frame(minHeight: 32).padding(.horizontal, 14).padding(.vertical, 3)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Panel preset")
            ForEach(PanelPreset.allCases, id: \.self) { preset in
                let selected = session.preset == preset
                Button {
                    session.setPreset(preset)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "checkmark").opacity(selected ? 1 : 0).frame(width: 14)
                        Image(systemName: presetIcon(preset)).foregroundStyle(.secondary).frame(width: 16)
                        Text(preset.title)
                        if preset == .woled {
                            Text("Experimental").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }.frame(height: 25).padding(.horizontal, 14).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
            Divider().padding(.horizontal, 6).padding(.vertical, 7)
            VStack(spacing: 8) {
                shiftSlider(horizontal: true)
                HStack {
                    Text("Right half only")
                    Spacer()
                    Toggle("Right half only", isOn: $session.split)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                LoginToggle(login: login)
                HStack {
                    Button(sections.samples ? "Hide Preview" : "Show Preview") { sections.samples.toggle() }
                    Spacer()
                    Button("Reset") { session.reset() }
                }.buttonStyle(.borderless)
                if sections.samples {
                    VStack(spacing: 1) {
                        sample("A", session.original, "Original")
                        sample("B", session.preview, "Corrected")
                    }.clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }.padding(.horizontal, 14).padding(.bottom, 11)
        }.background(Color.primary.opacity(0.09))
    }

    private func presetIcon(_ preset: PanelPreset) -> String {
        switch preset {
        case .qdOLED: return "arrow.up.and.down"
        case .woled: return "arrow.left.and.right"
        case .rgb: return "circle"
        case .custom: return "slider.horizontal.3"
        }
    }

    private func shiftSlider(horizontal: Bool) -> some View {
        let value = horizontal ? $session.horizontalShift : $session.verticalShift
        let label = horizontal ? "Horizontal shift" : "Vertical shift"
        return HStack(spacing: 8) {
            Image(systemName: horizontal ? "arrow.left.and.right" : "arrow.up.and.down")
                .frame(width: 18).foregroundStyle(.secondary)
            Slider(value: value, in: -0.35...0.35, step: 0.01).accessibilityLabel(label)
            Text(String(format: "%+.2f pt", value.wrappedValue)).monospacedDigit()
                .font(.callout).foregroundStyle(.secondary).frame(width: 58, alignment: .trailing)
        }.disabled(session.target == nil).help(label)
    }

    private func sample(_ title: String, _ image: NSImage, _ label: String) -> some View {
        HStack(spacing: 0) {
            Text(title).fontWeight(.medium).foregroundStyle(.white).frame(width: 24)
            Image(nsImage: image).interpolation(.none)
                .frame(width: 256, height: 62, alignment: .topLeading).clipped()
        }.background(Color(white: 0.055)).accessibilityLabel(label)
    }
}
