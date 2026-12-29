import Foundation

// Estimate delivery from capture callbacks, including frames replaced before
// a scan. Scan-to-scan gaps include our own throttling and would feed it back.
struct CaptureCadence {
    private var previous: UInt64?
    private var lastGap: Int?
    private(set) var periodUS: Int?

    mutating func arrived(at us: UInt64) {
        defer { previous = us }
        guard let previous, us > previous, us - previous <= 50_000 else {
            lastGap = nil
            periodUS = nil
            return
        }
        let gap = Int(us - previous)
        defer { lastGap = gap }
        guard let lastGap, gap >= 1_000, abs(gap - lastGap) <= gap / 4 else {
            periodUS = nil
            return
        }
        periodUS = (lastGap + gap) / 2
    }
}

// The hard limit belongs to the original scan. A prediction belongs only
// to the latest capture and must never become the next frame's limit.
struct VideoScanWindow {
    private let deadline: DispatchTime
    private let acceptFrom: DispatchTime
    private let earliest: DispatchTime
    private let uncertainFrom: DispatchTime
    private let marginUS: Int

    init(start: DispatchTime, refresh: Int, hasTextDeadline: Bool) {
        let captureHz = min(120, max(1, refresh))
        let periodUS = 1_000_000 / captureHz
        let text = start + .milliseconds(32)
        deadline = hasTextDeadline ? text : start + .milliseconds(48)
        acceptFrom = max(text, deadline - .microseconds(periodUS))
        marginUS = min(4_000, periodUS / 2)
        earliest = max(text, acceptFrom - .microseconds(marginUS))
        uncertainFrom = max(text, acceptFrom - .microseconds(periodUS))
    }

    // Only reconsider an otherwise deferred frame in the final capture
    // period. Keep the 32 ms floor and never delay an earlier text check.
    func acceptsUncertainFrame(at now: DispatchTime, nextRelease: DispatchTime?, periodUS: Int?) -> Bool {
        let limit = min(deadline, nextRelease ?? deadline)
        guard now >= uncertainFrom, now < acceptFrom, now < limit else { return false }
        guard let periodUS else { return true }
        return now + .microseconds(periodUS + marginUS) >= limit
    }

    func deferredUntil(at now: DispatchTime, nextRelease: DispatchTime?,
                       periodUS: Int? = nil) -> DispatchTime? {
        let limit = min(deadline, nextRelease ?? deadline)
        guard now < acceptFrom, now < limit else { return nil }

        // Near the end of the window prefer a fresh frame to waiting for
        // a replacement that may arrive after the deadline.
        guard let periodUS else { return now >= earliest ? nil : limit }
        let predicted = now + .microseconds(periodUS)
        let fallback = predicted + .microseconds(marginUS)
        if now >= earliest && fallback >= limit { return nil }
        guard predicted >= acceptFrom else { return limit }

        // Give late callbacks room to replace this frame. Always wake on
        // pause even if no further capture or display update arrives.
        let earliestWake = deadline - .microseconds(marginUS / 2)
        return min(limit, max(earliestWake, fallback))
    }
}
