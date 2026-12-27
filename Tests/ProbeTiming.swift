import Foundation
import Metal

// Only the test executables link this file. Record counts and durations,
// never screen contents. GPU and main-thread callbacks can overlap.
final class ProbeTiming {
    static let shared = ProbeTiming()
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var samples: [String: [Double]] = [:]

    func count(_ key: String) {
        lock.withLock { counts[key, default: 0] += 1 }
    }

    func value(_ key: String) -> Int {
        lock.withLock { counts[key, default: 0] }
    }

    func record(_ key: String, since start: UInt64) {
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        sample(key, Double(elapsed) / 1e6)
    }

    func gpu(_ key: String, _ command: MTLCommandBuffer) {
        let duration = command.gpuEndTime - command.gpuStartTime
        if duration > 0 { sample(key, duration * 1000) }
    }

    private func sample(_ key: String, _ ms: Double) {
        lock.withLock { samples[key, default: []].append(ms) }
    }

    func tile(blocks: Int, occupied: Int) {
        let empty = blocks - occupied
        let bucket = empty == 0 ? "dense" : (2 * empty < blocks ? "belowHalfEmpty" : "atLeastHalfEmpty")
        lock.withLock {
            counts["tiles." + bucket, default: 0] += 1
            counts["blocks.written", default: 0] += blocks
            counts["blocks.empty", default: 0] += empty
        }
    }

    func report() {
        var (totals, times) = lock.withLock { (counts, samples) }
        if totals["captures.received"] != nil {
            for key in ["captures.replaced", "captures.bypassed", "surfaces.allocated", "surfaces.reused"] {
                totals[key, default: 0] += 0
            }
            totals["gpu.scans"] = times["gpuScan"]?.count ?? 0
            totals["gpu.writes"] = times["gpuWrite"]?.count ?? 0
        }
        for (key, value) in totals.sorted(by: { $0.key < $1.key }) { print("\(key)=\(value)") }
        let hits = totals["surfaces.reused", default: 0], made = totals["surfaces.allocated", default: 0]
        if hits + made > 0 {
            print(String(format: "surface reuse %.1f%%", Double(hits) * 100 / Double(hits + made)))
        }
        for (key, values) in times.sorted(by: { $0.key < $1.key }) {
            let sorted = values.sorted()
            print(String(format: "%@ n=%d median=%.3f ms p95=%.3f ms", key, sorted.count,
                         (sorted[(sorted.count-1)/2] + sorted[sorted.count/2]) / 2, sorted[(sorted.count * 95 - 1) / 100]))
        }
    }
}
