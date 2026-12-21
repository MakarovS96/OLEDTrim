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
        let n = min(35, max(-35, value))
        if step.horizontalAxis { selection.x = n } else { selection.y = n }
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
    private final class Draft: ObservableObject {
        @Published var plan = CalibrationPlan()
        @Published var images = [CalibrationPlan.Shift: NSImage]()
        @Published var failed = false
        @Published var attempt = 0
    }
    @StateObject private var draft = Draft()

    private var active: Bool { session.target == target && session.calibrationTarget == target }
    private var review: Bool { draft.plan.step == .review }
    private var requests: [CalibrationPlan.Shift] { [draft.plan.selection] + draft.plan.candidates }
    private func image(_ shift: CalibrationPlan.Shift) -> NSImage? {
        shift == .init() ? session.original : draft.images[shift]
    }

    private func render() async {
        let wanted = requests
        draft.images = draft.images.filter { wanted.contains($0.key) }
        draft.failed = false
        for shift in wanted where image(shift) == nil {
            guard active, !Task.isCancelled else { return }
            let result = await session.calibrationPreview(horizontal: shift.horizontal, vertical: shift.vertical)
            guard active, !Task.isCancelled, wanted == requests else { return }
            if let result { draft.images[shift] = result } else { draft.failed = true }
        }
    }

    private func finish() {
        guard active, image(draft.plan.selection) != nil else { return }
        if review {
            session.applyCalibration(horizontal: draft.plan.selection.horizontal, vertical: draft.plan.selection.vertical)
            session.calibrationTarget = nil
        } else {
            draft.plan.next()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(session.displayTitle(target), systemImage: "display")
                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("Step \(draft.plan.step.rawValue + 1) of \(CalibrationPlan.Step.allCases.count)")
                    .foregroundStyle(.secondary).monospacedDigit()
                ProgressView(value: Double(draft.plan.step.rawValue + 1), total: Double(CalibrationPlan.Step.allCases.count))
                    .frame(width: 108)
            }.padding(.horizontal, 26).padding(.vertical, 18)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(draft.plan.step.title).font(.title.bold())
                    Text(instruction).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    SamplePair(original: session.original, corrected: image(draft.plan.selection),
                               title: review ? "Calibrated" : "Selected")
                    if draft.failed {
                        HStack {
                            Text("Couldn’t render the sample.").foregroundStyle(.orange)
                            Button("Try Again") { draft.attempt += 1 }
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
            HStack {
                Button("Cancel") { session.calibrationTarget = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Back") { draft.plan.back() }.disabled(draft.plan.step == .vertical)
                Button(review ? "Apply" : "Continue", action: finish)
                    .keyboardShortcut(.defaultAction).disabled(!active || image(draft.plan.selection) == nil)
            }.controlSize(.large).padding(.horizontal, 26).padding(.vertical, 14)
        }
        .task(id: requests) { await render() }
        .id(draft.attempt)
    }

    private var instruction: String {
        if review { return "Check both backgrounds at your usual reading distance. Apply saves these settings for the selected display without changing the correction switch." }
        if draft.plan.step.fine { return "Pick the clearest sample, then use the stepper to adjust by 0.01 pt. Choose zero if the original looks better." }
        if draft.plan.step.horizontalAxis { return "Look at the sides of letters. Each sample keeps your vertical setting. Leave horizontal at zero if the edges look clean." }
        return "View this window on the selected display. Pick the sample with the least color above and below the letters. Leave the shift at zero if the original looks best."
    }

    private var choices: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                ForEach(draft.plan.candidates, id: \.self) { shift in
                    let n = draft.plan.step.horizontalAxis ? shift.x : shift.y
                    Button {
                        draft.plan.choose(n)
                    } label: {
                        VStack(spacing: 8) {
                            if let sample = image(shift) {
                                Image(nsImage: sample).interpolation(.none)
                                    .offset(x: -142, y: -34)
                                    .frame(width: 96, height: 32, alignment: .topLeading).clipped()
                                    .frame(width: 116).background(Color(white: 0.055))
                            } else {
                                ProgressView().controlSize(.small).frame(width: 116, height: 32)
                            }
                            Text(formatted(n)).monospacedDigit().padding(.bottom, 8)
                        }
                        .background(shift == draft.plan.selection ? Color.blue.opacity(0.25) : Palette.panel)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(
                            shift == draft.plan.selection ? Color.blue : Color.clear, lineWidth: 2))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(image(shift) == nil)
                     .accessibilityAddTraits(shift == draft.plan.selection ? .isSelected : [])
                }
            }
            HStack {
                Text(draft.plan.step.horizontalAxis ? "Horizontal shift" : "Vertical shift")
                Text(formatted(draft.plan.current)).monospacedDigit().fontWeight(.semibold)
                if draft.plan.step.fine {
                    Stepper("Shift", value: Binding(get: { draft.plan.current }, set: { draft.plan.choose($0) }), in: -35...35)
                        .labelsHidden()
                }
                Spacer()
                Button("Use Zero") { draft.plan.choose(0) }
            }
        }
    }

    private func formatted(_ value: Int) -> String {
        String(format: value == 0 ? "%.2f pt" : "%+.2f pt", Double(value) / 100)
    }

    private var result: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Vertical", systemImage: "arrow.up.and.down")
                Text(formatted(draft.plan.selection.y)).fontWeight(.semibold)
                Spacer()
                Label("Horizontal", systemImage: "arrow.left.and.right")
                Text(formatted(draft.plan.selection.x)).fontWeight(.semibold)
            }.monospacedDigit()
            Text(session.temporaryDisplay ? "This temporary profile lasts until the display disconnects." :
                 "To adjust these values later, open the display’s Custom preset.")
                .foregroundStyle(.secondary)
        }.padding(16).background(Palette.panel, in: RoundedRectangle(cornerRadius: 14))
    }
}
