import SwiftUI

// The popover supplies one continuous system material behind the controls.
struct StatusControls: View {
    @ObservedObject var session: Session
    let login: LoginItem
    let showWindow: () -> Void
    let quit: () -> Void

    @ViewState private var isExpanded = true
    @ViewState private var showsPreview = false

    var body: some View {
        let limit = max(340, (NSScreen.main?.visibleFrame.height ?? 800) - 36)
        ViewThatFits(in: .vertical) {
            panel.fixedSize(horizontal: false, vertical: true)
            ScrollView { panel }.frame(height: limit)
        }
        .frame(width: 308).frame(maxHeight: limit)
        .fixedSize(horizontal: false, vertical: true)
        .tint(.blue)
        .onChange(of: session.selectedDisplayID) { _, _ in isExpanded = true }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("OLEDTrim").font(.headline)
                Spacer()
                Text(session.statusSummary).font(.callout).foregroundStyle(.secondary)
            }.padding(.horizontal, 14).padding(.vertical, 11)
            Divider().padding(.horizontal, 14)
            heading("Displays")
            if session.displays.isEmpty && session.waitingProfiles.isEmpty {
                Text(session.displayHint).font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.bottom, 8)
            }
            ForEach(session.displays) { screen in
                let selected = session.selectedDisplayID == screen.id
                DisplayRow(session: session, screen: screen, expanded: selected && isExpanded) {
                    if selected { isExpanded.toggle() }
                    else { session.selectDisplay(screen.id) }
                }
                .padding(.horizontal, 14).padding(.vertical, 4)
                if selected && isExpanded { options }
            }
            PendingDisplays(session: session).padding(.horizontal, 14)
            if session.target == nil {
                SessionMessages(session: session).padding(.horizontal, 14)
            }
            Divider().padding(.horizontal, 14).padding(.vertical, 7)
            LoginToggle(login: login).padding(.horizontal, 14)
            actions
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 0) {
            action("Calibration…") {
                showWindow()
                session.calibrationTarget = session.target
            }.disabled(session.target == nil)
            action("OLEDTrim Settings…", showWindow)
            action("Quit OLEDTrim", quit)
        }.padding(.horizontal, 14).padding(.vertical, 7)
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

    private var options: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 8) {
                SessionMessages(session: session)
                if session.canRetry { Button("Retry") { session.retry() } }
                if session.trialSeconds > 0 { TrialBar(session: session) }
                ModePicker(session: session)
                ShiftControl(session: session, axis: .vertical, compact: true)
                ShiftControl(session: session, axis: .horizontal, compact: true)
                if session.zeroShift {
                    Text("Choose a preset or adjust a slider to see a change.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.padding(.horizontal, 14).padding(.top, 10)
            heading("Panel preset")
            ForEach(PanelPreset.allCases, id: \.self) { preset in
                presetRow(preset)
            }
            Divider().padding(.horizontal, 6).padding(.vertical, 7)
            VStack(spacing: 8) {
                HStack {
                    Text("Right half only")
                    Spacer()
                    Toggle("Right half only", isOn: $session.split)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                HStack {
                    Button(showsPreview ? "Hide Preview" : "Show Preview") { showsPreview.toggle() }
                    Spacer()
                    Button("Reset") { session.reset() }
                }.buttonStyle(.borderless)
                if showsPreview {
                    VStack(spacing: 1) {
                        sample("A", session.original, "Original")
                        sample("B", session.preview, "Corrected")
                    }.clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }.padding(.horizontal, 14).padding(.bottom, 11)
        }.background(Color.primary.opacity(0.09))
    }

    private func presetRow(_ preset: PanelPreset) -> some View {
        let selected = session.preset == preset
        return Button {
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

    private func presetIcon(_ preset: PanelPreset) -> String {
        switch preset {
        case .qdOLED: return "arrow.up.and.down"
        case .woled: return "arrow.left.and.right"
        case .rgb: return "circle"
        case .custom: return "slider.horizontal.3"
        }
    }

    private func sample(_ title: String, _ image: NSImage, _ label: String) -> some View {
        HStack(spacing: 0) {
            Text(title).fontWeight(.medium).foregroundStyle(.white).frame(width: 24)
            Image(nsImage: image).interpolation(.none)
                .frame(width: 256, height: 62, alignment: .topLeading).clipped()
        }.background(Color(white: 0.055)).accessibilityLabel(label)
    }
}
