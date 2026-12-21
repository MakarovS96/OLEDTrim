import SwiftUI

// The popover supplies one continuous system material behind the controls.
struct StatusControls: View {
    @ObservedObject var session: Session
    let login: LoginItem
    let showWindow: () -> Void
    let quit: () -> Void

    @ViewState private var isExpanded = true
    @ViewState private var showsPreview = false

    private var correctionEnabled: Binding<Bool> {
        Binding(
            get: { session.isOn },
            set: { enabled in
                if enabled != session.isOn { session.toggle() }
            }
        )
    }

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
            header
            displayList
            if !optionsAboveActions {
                Divider().padding(.horizontal, 14).padding(.top, 5)
            }
            actions
        }
    }

    private var optionsAboveActions: Bool {
        isExpanded && session.target != nil && session.displays.last?.id == session.selectedDisplayID
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                Text("OLEDTrim").font(.headline)
                Spacer()
                if session.paused {
                    Button(session.toggleTitle, action: session.cancelResume).buttonStyle(.borderless)
                } else {
                    Text(session.shortStatus)
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Live correction", isOn: correctionEnabled)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                        .disabled(!session.canToggle)
                        .help(session.canToggle ? session.toggleTitle : session.displayHint)
                }
            }
            ShiftControl(session: session, axis: .vertical, compact: true)
            SessionMessages(session: session)
            Divider()
        }.padding(.horizontal, 14).padding(.top, 12)
    }

    @ViewBuilder
    private var displayList: some View {
        heading("Displays")
        if session.target == nil {
            Text(session.displayHint).font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.bottom, 8)
        }
        ForEach(session.displays) { screen in
            let selected = session.selectedDisplayID == screen.id
            displayRow(screen, selected: selected)
            if selected && isExpanded { options }
        }
        if session.target == nil {
            LoginToggle(login: login).padding(.horizontal, 14).padding(.vertical, 7)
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

    private func displayRow(_ screen: Target, selected: Bool) -> some View {
        Button {
            if selected { isExpanded.toggle() }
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
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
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
                presetRow(preset)
            }
            Divider().padding(.horizontal, 6).padding(.vertical, 7)
            VStack(spacing: 8) {
                ShiftControl(session: session, axis: .horizontal, compact: true)
                HStack {
                    Text("Right half only")
                    Spacer()
                    Toggle("Right half only", isOn: $session.split)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                LoginToggle(login: login)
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
