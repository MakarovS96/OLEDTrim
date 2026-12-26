import SwiftUI

// Use the State property wrapper explicitly. Some Command Line Tools SDKs
// expose the @State macro without its SwiftUIMacros plugin.
typealias ViewState<Value> = SwiftUI.State<Value>

enum Palette {
    static let panel = Color.primary.opacity(0.055)
    static let background = Color(nsColor: .windowBackgroundColor)
}

extension Session {
    var settingsScreen: NSScreen? {
        target.flatMap { Target.screen(for: $0.id) } ?? NSScreen.main
    }

    var statusSymbol: String {
        if runningCount > 0 {
            return capturesInSplitView ? "circle.righthalf.filled" : "circle.inset.filled"
        }
        if activeCount > 0 { return "ellipsis.circle" }
        if !waitingProfiles.isEmpty || displays.contains(where: isOn) { return "pause.circle" }
        return "circle.dotted"
    }

    var statusSummary: String {
        if activeCount > runningCount { return "Starting…" }
        if displays.isEmpty { return "No active displays" }
        if displays.count == 1, let screen = displays.first { return stateTitle(screen) }
        return "\(runningCount) of \(displays.count) on"
    }

    var statusText: String {
        if waitingForDisplay { return "Waiting for display" }
        if paused { return "Correction paused" }
        if target == nil { return displays.isEmpty ? "No active display" : "Select a display" }
        if busy { return "Starting correction…" }
        return running ? "Correction on" : "Correction off"
    }

    var toggleTitle: String {
        if paused { return "Cancel Auto-Resume" }
        return engaged ? "Stop Correction" : "Enable Correction"
    }

    var displayHint: String {
        if waitingForDisplay { return "Waiting for " + (selectedDisplayName ?? "your display") }
        if !displays.isEmpty { return "Select a Display" }
        return "Connect an external display"
    }

    var zeroShift: Bool { target != nil && horizontalShift == 0 && verticalShift == 0 && trims == ChannelTrims() }

    func displayDetails(_ screen: Target) -> String {
        let scale = String(format: "%g×", Double(screen.scale))
        return "\(Int(screen.frame.width))×\(Int(screen.frame.height)) · \(scale) · \(screen.refresh) Hz"
    }
}

// The switch operates on this row's display, without moving the editor.
struct DisplayRow: View {
    @ObservedObject var session: Session
    let screen: Target
    var expanded: Bool? = nil
    let select: () -> Void

    private var selected: Bool { session.selectedDisplayID == screen.id }

    private var enabled: Binding<Bool> {
        Binding(get: { session.isOn(screen) }, set: { value in
            if value != session.isOn(screen) { session.toggle(screen) }
        })
    }

    var body: some View {
        let name = session.displayTitle(screen)
        let state = session.stateTitle(screen)
        HStack(spacing: 10) {
            Button(action: select) {
                HStack(spacing: 9) {
                    Image(systemName: "display")
                        .font(.system(size: 14))
                        .foregroundStyle(selected ? Color.white : .secondary)
                        .frame(width: 28, height: 28)
                        .background(selected ? Color.blue : Color.primary.opacity(0.10), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).fontWeight(selected ? .semibold : .regular)
                            .lineLimit(1).truncationMode(.middle)
                        Text(state + " · " + session.displayDetails(screen))
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    if let expanded {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 36).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Adjust " + name)
            .accessibilityAddTraits(selected ? .isSelected : [])

            Toggle("Correction for " + name, isOn: enabled)
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(!session.canToggle(screen))
                .help((enabled.wrappedValue ? "Stop correction on " : "Enable correction on ") + name)
        }
    }
}

struct PendingDisplays: View {
    @ObservedObject var session: Session

    var body: some View {
        ForEach(session.waitingProfiles, id: \.key) { entry in
            HStack(spacing: 8) {
                Image(systemName: "pause.circle").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                    Text("Waiting to resume").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("Cancel") { session.cancelResume(for: entry.key) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cancel auto-resume for " + entry.name)
            }.padding(.vertical, 4)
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

struct SessionMessages: View {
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

func shiftText(_ points: Double, signZero: Bool = false) -> String {
    let format = points == 0 && !signZero ? "%.2f pt" : "%+.2f pt"
    return String(format: format, points)
}

struct ShiftControl: View {
    @ObservedObject var session: Session
    let axis: Axis
    var compact = false

    private var label: String { axis == .vertical ? "Vertical" : "Horizontal" }
    private var icon: String { axis == .vertical ? "arrow.up.and.down" : "arrow.left.and.right" }
    private var shift: Binding<Double> {
        axis == .vertical ? $session.verticalShift : $session.horizontalShift
    }

    private var slider: some View {
        Slider(value: shift, in: DisplayProfile.shiftRange, step: DisplayProfile.shiftStep)
            .accessibilityLabel(label + " shift")
    }

    var body: some View {
        if compact {
            HStack(spacing: 8) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary)
                slider
                Text(shiftText(shift.wrappedValue, signZero: true))
                    .monospacedDigit().font(.callout).foregroundStyle(.secondary)
                    .frame(width: 58, alignment: .trailing)
            }
            .disabled(session.target == nil)
            .help(label + " shift")
        } else {
            fullControl
        }
    }

    private var fullControl: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 14)
                Text(label)
            }.frame(width: 108, alignment: .leading)
            slider
            Text(shiftText(shift.wrappedValue))
                .monospacedDigit().foregroundStyle(shift.wrappedValue == 0 ? Color.secondary : Color.blue)
                .frame(width: 64, alignment: .trailing)
            Stepper(label + " shift", value: shift, in: DisplayProfile.shiftRange, step: DisplayProfile.shiftStep)
                .labelsHidden().controlSize(.small)
        }
    }
}

struct ModePicker: View {
    @ObservedObject var session: Session

    var body: some View {
        Picker("Correction mode", selection: $session.adaptive) {
            Text("Classic").tag(false)
            Text("Adaptive").tag(true)
        }.pickerStyle(.segmented).labelsHidden()
            .help("Adaptive shifts green less to preserve the brightness of text edges.")
    }
}

private struct ChannelEditor: View {
    @ObservedObject var session: Session

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Channel offsets").fontWeight(.medium)
                Spacer()
                Menu("Starting points") {
                    Button("QD-OLED · Red left, blue right") {
                        session.trims = ChannelTrims(red: [-0.04, 0], blue: [0.04, 0])
                    }
                    Button("WOLED · RWBG") {
                        session.trims = ChannelTrims(red: [-0.06, 0], green: [0.06, 0], blue: [0.02, 0])
                    }
                    Button("WOLED · RGWB") {
                        session.trims = ChannelTrims(red: [-0.06, 0], green: [-0.02, 0], blue: [0.06, 0])
                    }
                }.fixedSize()
                Button("Clear Offsets") { session.trims = ChannelTrims() }
                    .disabled(session.trims == ChannelTrims())
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 5) {
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    Text("Horizontal").foregroundStyle(.secondary)
                    Text("Vertical").foregroundStyle(.secondary)
                }
                row("Red", .red, \.red)
                row("Green", .green, \.green)
                row("Blue", .blue, \.blue)
            }
            Text("Experimental offsets add to the main shifts. Positive values sample farther right or down. The filter cannot control white subpixels separately.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(.top, 6)
    }

    private func row(_ label: String, _ color: Color, _ key: WritableKeyPath<ChannelTrims, SIMD2<Double>>) -> some View {
        GridRow {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(label)
            }.frame(width: 82, alignment: .leading)
            ForEach(0..<2, id: \.self) { index in
                let value = Binding<Double>(
                    get: { session.trims[keyPath: key][index] },
                    set: { session.trims[keyPath: key][index] = DisplayProfile.limited($0) }
                )
                HStack(spacing: 6) {
                    Slider(value: value, in: DisplayProfile.shiftRange, step: DisplayProfile.shiftStep)
                        .accessibilityLabel(label + (index == 0 ? " horizontal offset" : " vertical offset"))
                    Text(shiftText(value.wrappedValue)).monospacedDigit()
                        .frame(width: 64, alignment: .trailing)
                    Stepper(label + (index == 0 ? " horizontal offset" : " vertical offset"),
                            value: value, in: DisplayProfile.shiftRange, step: DisplayProfile.shiftStep)
                        .labelsHidden()
                }.controlSize(.small)
            }
        }
    }
}

struct TrialBar: View {
    @ObservedObject var session: Session

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.adaptive ? "Trying Adaptive" : "Trying Classic").fontWeight(.semibold)
                Text("Reverts in \(session.trialSeconds)s").font(.caption).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Revert") { session.cancelTrial() }
            Button("Keep") { session.keepTrial() }.buttonStyle(.borderedProminent)
        }
    }
}

private struct Tuning: View {
    @ObservedObject var session: Session
    let login: LoginItem

    private var hint: String {
        if session.target == nil { return "Select a connected display to adjust its settings." }
        if session.zeroShift { return "Both shifts are zero. Choose a preset, adjust a slider or calibrate this display." }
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
                    Text("Mode").fontWeight(.medium)
                    Spacer()
                    ModePicker(session: session).frame(width: 220)
                    if session.running && session.trialSeconds == 0 {
                        Button(session.adaptive ? "Try Classic for 15s" : "Try Adaptive for 15s") {
                            session.tryOtherMode()
                        }.disabled(session.verticalShift == 0 && session.horizontalShift == 0)
                    }
                }
                HStack {
                    Text("Panel preset").fontWeight(.medium)
                    Spacer()
                    presetPicker.pickerStyle(.segmented).frame(width: 410)
                }
                Text(hint).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ShiftControl(session: session, axis: .vertical)
                ShiftControl(session: session, axis: .horizontal)
                Divider()
                DisclosureGroup("Advanced") { ChannelEditor(session: session) }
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

    private var indicatorColor: Color {
        if session.paused { return .orange }
        return session.engaged ? .blue : .secondary
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(indicatorColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 4) {
                Text(session.target.map { session.displayTitle($0) + " · " + session.statusText } ?? session.statusText)
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if session.canRetry {
                Button("Retry") { session.retry() }.controlSize(.large)
            }
            Button(session.toggleTitle) { session.paused ? session.cancelResume() : session.toggle() }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!session.canToggle && !session.paused)
        }
    }

    private var detail: String {
        if session.waitingForDisplay { return "Correction resumes when the display reconnects." }
        if session.paused { return "Cancel auto-resume to keep correction off." }
        if session.target == nil { return session.displays.isEmpty ? session.displayHint : "Click a display name to edit its settings." }
        if session.engaged { return "Frames stay on this Mac. Moving content is skipped." }
        return "Only live correction requires Screen Recording access."
    }
}

struct Controls: View {
    @ObservedObject var session: Session
    let login: LoginItem

    var body: some View {
        let availableHeight = session.settingsScreen?.visibleFrame.height ?? 800
        Group {
            if let start = session.calibrationTarget, session.target == start {
                CalibrationWizard(session: session, target: start).id(start.id)
            } else {
                dashboard
            }
        }
        .frame(width: 672, height: min(750, max(380, availableHeight - 56)))
        .background(Palette.background).tint(Color.blue)
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            HStack {
                Label("OLEDTrim", systemImage: "display")
                    .font(.system(size: 20, weight: .semibold))
                Spacer()
                Text(session.statusSummary).foregroundStyle(.secondary)
            }.padding(.horizontal, 26).padding(.vertical, 16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !session.displays.isEmpty {
                        let columns: GridItem.Size = session.displays.count == 1 ? .flexible() : .adaptive(minimum: 284)
                        LazyVGrid(columns: [GridItem(columns, spacing: 10)], spacing: 8) {
                            ForEach(session.displays) { screen in
                                DisplayRow(session: session, screen: screen) {
                                    session.selectDisplay(screen.id)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(session.selectedDisplayID == screen.id ? Color.blue.opacity(0.12) : Palette.panel,
                                            in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }
                    PendingDisplays(session: session)
                    SessionMessages(session: session)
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
                }.frame(width: 620).padding(.vertical, 12)
            }
            Divider()
            Group {
                if session.trialSeconds > 0 { TrialBar(session: session) }
                else { CorrectionStatus(session: session) }
            }.padding(.horizontal, 26).padding(.vertical, 16)
        }
    }
}
