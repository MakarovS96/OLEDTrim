import Foundation
import Metal

// Only the test executables link this file. Record counts and durations,
// never screen contents. GPU and main-thread callbacks can overlap.
// ScreenCaptureKit displayTime is in host ticks. Keep the conversion
// separate from callback time so delayed delivery can be measured.
private let timebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

private func displayNS(_ value: Any?) -> UInt64 {
    guard let ticks = value as? UInt64 else { return 0 }
    return UInt64(Double(ticks) * Double(timebase.numer) / Double(timebase.denom))
}

final class ProbeTiming {
    static let adaptiveSubmit = ProcessInfo.processInfo.environment["OLEDTRIM_ADAPTIVE_SUBMIT"] == "1"
    static let shared = ProbeTiming()
    static let tracing = ProcessInfo.processInfo.environment["OLEDTRIM_TRACE"] != "0"
    static let traceVideo = tracing && ProcessInfo.processInfo.environment["OLEDTRIM_VIDEO_TRACE"] == "1"
    static let advanceWake = ProcessInfo.processInfo.environment["OLEDTRIM_ADVANCE_WAKE"] == "1"
    static let useSource = ProcessInfo.processInfo.environment["OLEDTRIM_SETTLE_TIMER"] != "async"
    static let traceTimers = tracing && ProcessInfo.processInfo.environment["OLEDTRIM_TIMER_TRACE"] == "1"

    private struct TimerEvent {
        let id: Int
        let action: String
        let time, deadline: UInt64
        let pass: Int
    }
    private var skips: [(UInt64, UInt64, UInt64, UInt64, UInt64, Int)] = []

    func skipped(_ due: DispatchTime, wake: DispatchTime, start: DispatchTime, next: DispatchTime, blocks: Int) {
        let end = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            counts["timer50.skipped", default: 0] += 1
            if skips.count < 32_768 {
                skips.append((due.uptimeNanoseconds, wake.uptimeNanoseconds, start.uptimeNanoseconds,
                              end, next.uptimeNanoseconds, blocks))
            }
        }
    }

    private var timerEvents: [TimerEvent] = []
    private var lostTimerEvents = 0
    private var timerSequence = 0

    func newTimerID() -> Int {
        guard Self.traceTimers else { return 0 }
        return lock.withLock {
            timerSequence += 1
            return timerSequence
        }
    }

    func timer(_ id: Int, _ action: String, _ deadline: DispatchTime?, pass: Int = 0) {
        guard Self.traceTimers else { return }
        let event = TimerEvent(id: id, action: action, time: DispatchTime.now().uptimeNanoseconds,
                               deadline: deadline?.uptimeNanoseconds ?? 0, pass: pass)
        lock.withLock {
            if timerEvents.count < 32_768 { timerEvents.append(event) }
            else { lostTimerEvents += 1 }
        }
    }
    private struct VideoEvent {
        let reason: String
        let time, arrival, replaced, display, target: UInt64
        let periodUS: Int
    }
    private var videoEvents: [VideoEvent] = []
    private var lostVideoEvents = 0

    func video(_ reason: String, arrival: UInt64?, replaced: UInt64? = nil,
               display: UInt64 = 0, target: DispatchTime?, periodUS: Int? = nil) {
        guard Self.traceVideo else { return }
        let event = VideoEvent(reason: reason, time: DispatchTime.now().uptimeNanoseconds,
                               arrival: arrival ?? 0, replaced: replaced ?? 0, display: display,
                               target: target?.uptimeNanoseconds ?? 0, periodUS: periodUS ?? 0)
        lock.withLock {
            if videoEvents.count < 32_768 { videoEvents.append(event) }
            else { lostVideoEvents += 1 }
        }
    }
    static func frameTime(_ value: Any?) -> UInt64 { tracing ? displayNS(value) : 0 }

    private let lock = NSLock()
    private var publications: [(Int, UInt64, UInt64, UInt64)] = []

    func presented(_ pass: Int, queued: UInt64, began: UInt64) {
        guard Self.tracing else { return }
        let committed = DispatchTime.now().uptimeNanoseconds
        lock.withLock { publications.append((pass, queued, began, committed)) }
    }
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

    // Keep trace formatting off the capture queue. A write and its parent
    // scan share a pass number. No screen pixels or coordinates are logged.
    struct Submission {
        var arrival, deadline, wake: UInt64?
        var display: UInt64 = 0
        var submitted: UInt64 = 0
        var scanned = 0
        var ink = 0
    }

    private struct Interval {
        let key: String
        let start, end: Double
        let pass: Int
        let trigger, mode: String
        let timing: Submission
    }

    private var intervals: [Interval] = []
    private var nextPass = 0

    func beginPass() -> Int {
        lock.withLock {
            nextPass += 1
            return nextPass
        }
    }

    func gpu(_ key: String, _ command: MTLCommandBuffer, pass: Int, trigger: String, mode: String,
             timing: Submission) {
        guard Self.tracing else { return }
        let start = command.gpuStartTime
        let end = command.gpuEndTime
        lock.withLock {
            intervals.append(Interval(key: key, start: start, end: end, pass: pass,
                                      trigger: trigger, mode: mode, timing: timing))
            if end > start { samples[key, default: []].append((end - start) * 1000) }
        }
    }

    func scanCount(trigger: String? = nil, mode: String? = nil) -> Int {
        lock.withLock {
            intervals.filter {
                $0.key == "gpuScan" && (trigger == nil || $0.trigger == trigger) && (mode == nil || $0.mode == mode)
            }.count
        }
    }

    static func threadTime() -> UInt64 {
        tracing ? clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) : 0
    }

    func threadCost(_ stage: String, since start: UInt64, until end: UInt64 = ProbeTiming.threadTime()) {
        guard Self.tracing, end >= start else { return }
        let elapsed = end - start
        lock.withLock {
            counts["cpu." + stage + "NS", default: 0] += Int(elapsed)
            samples["cpu." + stage + "MS", default: []].append(Double(elapsed) / 1e6)
        }
    }

    func comparison(bytes: Int, since start: UInt64) {
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        lock.withLock {
            counts["checks.bytes", default: 0] += bytes
            samples["checks.wallMS", default: []].append(Double(elapsed) / 1e6)
        }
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
        var (totals, times, trace) = lock.withLock { (counts, samples, intervals) }
        if Self.traceTimers {
            let (events, lost) = lock.withLock { (timerEvents, lostTimerEvents) }
            print("TIMER_LOST", lost)
            for e in events { print("TIMER", e.id, e.action, e.time, e.deadline, e.pass) }
        }
        if Self.traceVideo {
            let (events, lost) = lock.withLock { (videoEvents, lostVideoEvents) }
            print("VIDEO_LOST", lost)
            for e in events {
                print("VIDEO", e.reason, e.time, e.arrival, e.replaced, e.display, e.target, e.periodUS)
            }
        }
        for (due, wake, start, end, next, blocks) in lock.withLock({ skips }) {
            print("SKIP", due, wake, start, end, next, blocks)
        }
        for (pass, queued, began, committed) in lock.withLock({ publications }) {
            print("PRESENT", pass, queued, began, committed)
        }
        for event in trace where event.key == "gpuScan" { print("FRAME", event.pass, event.timing.display) }
        for event in trace {
            print("INTERVAL", event.key, event.start, event.end)
            print("REASON", event.key, event.start, event.pass, event.trigger, event.mode)
            // Uptime nanoseconds, zero for an inapplicable event.
            // A write carries its parent scan's block counts and pass ID.
            let t = event.timing
            print("SUBMISSION", event.key, event.pass, t.arrival ?? 0, t.deadline ?? 0,
                  t.wake ?? 0, t.submitted, t.scanned, t.ink)
        }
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

// Build 45 control. An earlier callback stays queued if a paint consumes
// its logical deadline or replaces it with a later release.
final class AsyncSettleControl {
    private let queue: DispatchQueue
    private let wake: () -> Void
    private var armed: DispatchTime?
    private var id = 0

    init(queue: DispatchQueue, wake: @escaping () -> Void) {
        self.queue = queue
        self.wake = wake
    }

    func schedule(_ deadline: DispatchTime?) -> Int {
        guard let deadline else { return id }
        if let armed, armed <= deadline {
            ProbeTiming.shared.timer(id, "reuse", deadline)
            return id
        }
        armed = deadline
        id = ProbeTiming.shared.newTimerID()
        ProbeTiming.shared.timer(id, "arm", deadline)
        queue.asyncAfter(deadline: deadline) { [weak self, id] in
            guard let self, self.armed == deadline else {
                ProbeTiming.shared.timer(id, "stale", deadline)
                return
            }
            self.armed = nil
            self.wake()
        }
        return id
    }
}
