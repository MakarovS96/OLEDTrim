// Keep trials local to the wizard. Back restores the exact order the user saw.
struct CalibrationPlan {
    struct Shift: Hashable {
        var x = 0
        var y = 0
        var horizontal: Double { Double(x) / 100 }
        var vertical: Double { Double(y) / 100 }
    }

    enum Step: Int, CaseIterable {
        case vertical, verticalFine, verticalConfirm, horizontal, horizontalFine, horizontalConfirm, review
        var horizontalAxis: Bool { self == .horizontal || self == .horizontalFine || self == .horizontalConfirm }
        var axis: String { horizontalAxis ? "horizontal" : "vertical" }
        var title: String {
            switch self {
            case .vertical: return "Compare vertical shifts"
            case .horizontal: return "Compare horizontal shifts"
            case .verticalFine, .horizontalFine: return "Fine-tune the \(axis) shift"
            case .verticalConfirm, .horizontalConfirm: return "Confirm your choice"
            case .review: return "Review your correction"
            }
        }
    }

    private struct Round {
        let step: Step
        var samples: [Shift]
        var selected = 0
        var preferred: Shift?
        var retry = false
    }

    static let range = -35...35
    private let starting: Shift
    private var round: Round
    private var history = [Round]()
    var step: Step { round.step }
    var samples: [Shift] { round.samples }
    var selection: Shift { samples[round.selected] }
    var retry: Bool { round.retry }
    var index: Int {
        get { round.selected }
        set { if samples.indices.contains(newValue) { round.selected = newValue } }
    }

    init(horizontal: Double = 0, vertical: Double = 0) {
        func ticks(_ shift: Double) -> Int { Int((100 * DisplayProfile.limited(shift)).rounded()) }
        starting = Shift(x: ticks(horizontal), y: ticks(vertical))
        round = Self.comparison(.vertical, starting)
    }

    private static func comparison(_ step: Step, _ base: Shift) -> Round {
        let axis = step.horizontalAxis ? \Shift.x : \Shift.y
        let value = base[keyPath: axis]
        let distance = max(14, abs(value))
        let center = min(34, max(-34, value))
        let choices = (step == .horizontal || step == .vertical)
            ? [-distance, 0, distance]
            : [center - 1, center, center + 1]
        let samples = choices.shuffled().map { value in
            var sample = base
            sample[keyPath: axis] = value
            return sample
        }
        return Round(step: step, samples: samples)
    }

    mutating func next(keepAxis: Bool = false) {
        guard step != .review else { return }
        let picked = selection
        if keepAxis || round.preferred == picked {
            history.append(round)
            var result = picked
            if keepAxis {
                if step.horizontalAxis { result.x = starting.x } else { result.y = starting.y }
            }
            round = step.horizontalAxis ? Round(step: .review, samples: [result]) : Self.comparison(.horizontal, result)
        } else if step == .vertical || step == .horizontal {
            history.append(round)
            round = Self.comparison(step.horizontalAxis ? .horizontalFine : .verticalFine, picked)
        } else {
            // Rotate a shuffled triple so no letter keeps its previous value.
            // An inconsistent confirmation can be repeated without stacking retries.
            let retry = round.preferred != nil
            if !retry { history.append(round) }
            let split = Int.random(in: 1...2)
            round = Round(step: step.horizontalAxis ? .horizontalConfirm : .verticalConfirm,
                          samples: Array(samples[split...] + samples[..<split]), preferred: picked, retry: retry)
        }
    }

    mutating func back() {
        if let prior = history.popLast() { round = prior }
    }

    mutating func adjust(_ axis: WritableKeyPath<Shift, Int>, to value: Int) {
        guard step == .review else { return }
        round.samples[0][keyPath: axis] = min(Self.range.upperBound, max(Self.range.lowerBound, value))
    }
}
