import SwiftUI

struct CalibrationWizard: View {
    @ObservedObject var session: Session
    let target: Target
    @ViewState private var plan: CalibrationPlan
    @ViewState private var images = [CalibrationPlan.Shift: NSImage]()
    @ViewState private var showOriginal = false
    @ViewState private var failed = false
    @ViewState private var attempt = 0

    init(session: Session, target: Target) {
        self.session = session
        self.target = target
        _plan = ViewState(initialValue: CalibrationPlan(horizontal: session.horizontalShift, vertical: session.verticalShift))
    }

    private var active: Bool { session.target == target && session.calibrationTarget == target }
    private var review: Bool { plan.step == .review }
    private var ready: Bool { active && plan.samples.allSatisfy { images[$0] != nil } }

    private struct PreviewRequest: Equatable {
        let shifts: [CalibrationPlan.Shift]
        let attempt: Int
    }

    private var previewRequest: PreviewRequest {
        PreviewRequest(shifts: plan.samples, attempt: attempt)
    }

    private func render(_ request: PreviewRequest) async {
        guard active, !Task.isCancelled, request == previewRequest else { return }
        images = images.filter { request.shifts.contains($0.key) }
        failed = false
        for shift in request.shifts where images[shift] == nil {
            let result = await session.calibrationPreview(horizontal: shift.horizontal, vertical: shift.vertical)
            guard active, !Task.isCancelled, request == previewRequest else { return }
            guard let result else { failed = true; return }
            images[shift] = result
        }
    }

    var body: some View {
        let request = previewRequest
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(plan.step.title).font(.title.bold())
                    Text(instruction).foregroundStyle(.secondary)
                        .frame(height: 40, alignment: .topLeading)
                    HStack(spacing: 22) {
                        sample
                        VStack(alignment: .leading, spacing: 14) {
                            if review {
                                tuning("Vertical", \.y)
                                tuning("Horizontal", \.x)
                            } else {
                                choices
                            }
                            Divider()
                            Toggle("Show original", isOn: $showOriginal).toggleStyle(.switch)
                        }.frame(maxWidth: .infinity)
                    }.padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 16))
                    if failed {
                        HStack {
                            Text("Couldn’t render the sample.").foregroundStyle(.orange)
                            Button("Try Again") { attempt += 1 }
                        }
                    } else if review {
                        Text(session.temporaryDisplay ? "These settings last until the display disconnects." :
                             "Apply saves both shifts for this display. The correction switch stays as it is.")
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Button("No Difference") { plan.next(keepAxis: true); showOriginal = false }
                                .disabled(!active)
                            Text("Keep your current \(plan.step.axis) shift.").foregroundStyle(.secondary)
                        }
                    }
                }.frame(width: 620, alignment: .leading).padding(.vertical, 24)
            }
            Divider()
            navigation
        }
        .task(id: request) { await render(request) }
    }

    private var sample: some View {
        Group {
            if let image = showOriginal ? session.original : images[plan.selection] {
                // Keep the generated pixels at their native size, just as in Settings.
                Image(nsImage: image).interpolation(.none).accessibilityHidden(true)
            } else if failed {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: TestStrip.size.width, height: TestStrip.size.height)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var header: some View {
        let current = plan.step.rawValue + 1
        let total = CalibrationPlan.Step.allCases.count
        return HStack {
            Label(session.displayTitle(target), systemImage: "display")
                .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("Step \(current) of \(total)").foregroundStyle(.secondary).monospacedDigit()
            ProgressView(value: Double(current), total: Double(total)).frame(width: 108)
        }.padding(.horizontal, 26).padding(.vertical, 18)
    }

    private var navigation: some View {
        HStack {
            Button("Cancel") { session.calibrationTarget = nil }.keyboardShortcut(.cancelAction)
            Spacer()
            Button("Back") { plan.back(); showOriginal = false }.disabled(plan.step == .vertical)
            Button(review ? "Apply" : "Continue") {
                guard ready else { return }
                if review {
                    session.applyCalibration(horizontal: plan.selection.horizontal, vertical: plan.selection.vertical)
                    session.calibrationTarget = nil
                } else {
                    plan.next()
                    showOriginal = false
                }
            }.keyboardShortcut(.defaultAction).disabled(!ready || showOriginal)
        }.controlSize(.large).padding(.horizontal, 26).padding(.vertical, 14)
    }

    private var instruction: String {
        if review { return "Check the text on both backgrounds. Use the arrows to make small adjustments of 0.01 pt." }
        if plan.retry { return "Your choices differed. Try the shuffled samples again, or keep your current shift." }
        switch plan.step {
        case .verticalConfirm, .horizontalConfirm:
            return "The letters have been shuffled. Compare the samples again to confirm your preference."
        case .vertical, .verticalFine:
            return "Look above and below the letters on this display. Pick the sample with the least color along those edges."
        default:
            return "Look at the sides of the letters. Each sample keeps the vertical shift you just selected."
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sample").fontWeight(.semibold)
            Picker("Sample", selection: Binding(get: { plan.index }, set: { plan.index = $0; showOriginal = false })) {
                Text("A").tag(0)
                Text("B").tag(1)
                Text("C").tag(2)
            }.pickerStyle(.segmented).labelsHidden().disabled(!ready)
            Text("Compare all three, then leave your favorite selected.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func tuning(_ title: String, _ axis: WritableKeyPath<CalibrationPlan.Shift, Int>) -> some View {
        let value = Binding(get: { plan.selection[keyPath: axis] }, set: {
            plan.adjust(axis, to: $0)
            showOriginal = false
        })
        return HStack {
            Text(title)
            Spacer()
            Text(shiftText(Double(value.wrappedValue) / 100)).monospacedDigit().fontWeight(.medium)
            Stepper(title, value: value, in: CalibrationPlan.range).labelsHidden()
        }
    }
}
