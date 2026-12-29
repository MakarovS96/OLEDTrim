import Foundation

// One mode for the entire process. The installed application never links this file.
enum TimerExperiment: String, CaseIterable {
    case control, fused, workers, early, shadow, skip, skipEarly, adaptive

    static let active: Self = {
        let name = ProcessInfo.processInfo.environment["OLEDTRIM_TIMER_EXPERIMENT"] ?? "control"
        guard let mode = Self(rawValue: name) else {
            fatalError("Unknown OLEDTRIM_TIMER_EXPERIMENT: \(name)")
        }
        return mode
    }()

    static func earlyWindow(_ originalUS: Int, refresh: Int) -> Int {
        min(originalUS, 2_000, 250_000 / max(24, refresh))
    }

    // The previous scan is complete. Positive exclusions becoming zero
    // are the only candidates on a repeat with unchanged settings.
    static func releases(_ excluded: UnsafePointer<UInt32>, count: Int,
                         elapsed: UInt32, limit: Int) -> [Int]? {
        var indices: [Int] = []
        for i in 0..<count where excluded[i] > 0 && excluded[i] <= elapsed {
            guard indices.count < limit else { return nil }
            indices.append(i)
        }
        return indices
    }

    static func workerCount(_ count: Int) -> Int {
        switch count {
        case 1...16: return 16
        case 17...32: return 32
        default: return 256
        }
    }
}
