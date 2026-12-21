import SwiftUI

// Work in hundredths to keep steps exact. Only Apply writes to a display.
struct CalibrationPlan {
    enum Step: Int, CaseIterable {
        case vertical, verticalFine, horizontal, horizontalFine, review
        var horizontalAxis: Bool { self == .horizontal || self == .horizontalFine }
        var fine: Bool { self == .verticalFine || self == .horizontalFine }
        var title: String {
            switch self {
            case .vertical: return "Compare vertical shifts"
            case .verticalFine: return "Fine-tune the vertical shift"
            case .horizontal: return "Compare horizontal shifts"
            case .horizontalFine: return "Fine-tune the horizontal shift"
            case .review: return "Review your correction"
            }
        }
    }
    struct Shift: Hashable {
        var x = 0
        var y = 0
        var horizontal: Double { Double(x) / 100 }
        var vertical: Double { Double(y) / 100 }
    }

    static let shiftRange = -35...35

    private(set) var step = Step.vertical
    private(set) var selection = Shift()
    private var coarse = Shift()
    var current: Int { step.horizontalAxis ? selection.x : selection.y }

    var candidates: [Shift] {
        if step == .review { return [] }
        let center = step.horizontalAxis ? coarse.x : coarse.y
        let values = step.fine ? [-6, -3, 0, 3, 6].map { center + $0 } : [-28, -14, 0, 14, 28]
        return values.map { step.horizontalAxis ? Shift(x: $0, y: selection.y) : Shift(y: $0) }
    }

    mutating func choose(_ value: Int) {
        guard step != .review else { return }
        let range = Self.shiftRange
        let clamped = min(range.upperBound, max(range.lowerBound, value))
        if step.horizontalAxis {
            selection.x = clamped
        } else {
            selection.y = clamped
        }
    }

    mutating func next() {
        guard let next = Step(rawValue: step.rawValue + 1) else { return }
        if step == .vertical { coarse.y = selection.y }
        if step == .horizontal { coarse.x = selection.x }
        step = next
    }

    mutating func back() {
        guard let prior = Step(rawValue: step.rawValue - 1) else { return }
        step = prior
        if step == .vertical { selection.y = coarse.y }
        if step == .horizontal { selection.x = coarse.x }
        if !step.horizontalAxis { selection.x = 0 }
    }
}

struct CalibrationWizard: View {
    @ObservedObject var session: Session
    let target: Target

    @ViewState private var plan = CalibrationPlan()
    @ViewState private var images = [CalibrationPlan.Shift: NSImage]()
    @ViewState private var failed = false
    @ViewState private var attempt = 0

    private var active: Bool { session.target == target && session.calibrationTarget == target }
    private var review: Bool { plan.step == .review }

    private struct PreviewRequest: Equatable {
        let shifts: [CalibrationPlan.Shift]
        let attempt: Int
    }

    private var previewRequest: PreviewRequest {
        let remaining = plan.candidates.filter { $0 != plan.selection }
        return PreviewRequest(shifts: [plan.selection] + remaining, attempt: attempt)
    }

    private func image(for shift: CalibrationPlan.Shift) -> NSImage? {
        shift == .init() ? session.original : images[shift]
    }

    private func render(_ request: PreviewRequest) async {
        guard active, !Task.isCancelled, request == previewRequest else { return }
        images = images.filter { request.shifts.contains($0.key) }
        failed = false
        for shift in request.shifts where image(for: shift) == nil {
            let result = await session.calibrationPreview(horizontal: shift.horizontal, vertical: shift.vertical)
            guard active, !Task.isCancelled, request == previewRequest else { return }
            if let result {
                images[shift] = result
            } else {
                failed = true
            }
        }
    }

    private func finish() {
        guard active, image(for: plan.selection) != nil else { return }
        if review {
            session.applyCalibration(horizontal: plan.selection.horizontal, vertical: plan.selection.vertical)
            session.calibrationTarget = nil
        } else {
            plan.next()
        }
    }

    var body: some View {
        let request = previewRequest
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(plan.step.title).font(.title.bold())
                    Text(instruction).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    SamplePair(original: session.original, corrected: image(for: plan.selection),
                               title: review ? "Calibrated" : "Selected")
                    if failed {
                        HStack {
                            Text("Couldn’t render the sample.").foregroundStyle(.orange)
                            Button("Try Again") { attempt += 1 }
                        }
                    }
                    if review {
                        result
                    } else {
                        choices
                    }
                }.frame(width: 620, alignment: .leading).padding(.vertical, 18)
            }
            Divider()
            navigation
        }
        .task(id: request) { await render(request) }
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
            Button("Back") { plan.back() }.disabled(plan.step == .vertical)
            Button(review ? "Apply" : "Continue", action: finish)
                .keyboardShortcut(.defaultAction).disabled(!active || image(for: plan.selection) == nil)
        }.controlSize(.large).padding(.horizontal, 26).padding(.vertical, 14)
    }

    private var instruction: String {
        if review { return "Check both backgrounds at your usual reading distance. Apply saves these settings for the selected display without changing the correction switch." }
        if plan.step.fine { return "Pick the clearest sample, then use the stepper to adjust by 0.01 pt. Choose zero if the original looks better." }
        if plan.step.horizontalAxis { return "Look at the sides of letters. Each sample keeps your vertical setting. Leave horizontal at zero if the edges look clean." }
        return "View this window on the selected display. Pick the sample with the least color above and below the letters. Leave the shift at zero if the original looks best."
    }

    private var choices: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                ForEach(plan.candidates, id: \.self) { shift in
                    choice(shift)
                }
            }
            HStack {
                Text(plan.step.horizontalAxis ? "Horizontal shift" : "Vertical shift")
                Text(formatted(plan.current)).monospacedDigit().fontWeight(.semibold)
                if plan.step.fine {
                    let shift = Binding(get: { plan.current }, set: { plan.choose($0) })
                    Stepper("Shift", value: shift, in: CalibrationPlan.shiftRange).labelsHidden()
                }
                Spacer()
                Button("Use Zero") { plan.choose(0) }
            }
        }
    }

    private func choice(_ shift: CalibrationPlan.Shift) -> some View {
        let value = plan.step.horizontalAxis ? shift.x : shift.y
        let selected = shift == plan.selection
        let sample = image(for: shift)
        let shape = RoundedRectangle(cornerRadius: 10)
        return Button {
            plan.choose(value)
        } label: {
            VStack(spacing: 8) {
                if let sample {
                    Image(nsImage: sample).interpolation(.none)
                        .offset(x: -142, y: -34)
                        .frame(width: 96, height: 32, alignment: .topLeading).clipped()
                        .frame(width: 116).background(Color(white: 0.055))
                } else {
                    ProgressView().controlSize(.small).frame(width: 116, height: 32)
                }
                Text(formatted(value)).monospacedDigit().padding(.bottom, 8)
            }
            .background(selected ? Color.blue.opacity(0.25) : Palette.panel)
            .clipShape(shape)
            .overlay(shape.strokeBorder(selected ? Color.blue : Color.clear, lineWidth: 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(sample == nil)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func formatted(_ value: Int) -> String {
        shiftText(Double(value) / 100)
    }

    private var result: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Vertical", systemImage: "arrow.up.and.down")
                Text(formatted(plan.selection.y)).fontWeight(.semibold)
                Spacer()
                Label("Horizontal", systemImage: "arrow.left.and.right")
                Text(formatted(plan.selection.x)).fontWeight(.semibold)
            }.monospacedDigit()
            Text(session.temporaryDisplay ? "This temporary profile lasts until the display disconnects." :
                 "To adjust these values later, open the display’s Custom preset.")
                .foregroundStyle(.secondary)
        }.padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
    }
}
