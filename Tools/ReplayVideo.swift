import Foundation

// Frozen build 46 policy, including feedback from the last predicted wake.
// The candidate below always calls the production VideoScanWindow.
private func previousWake(start: DispatchTime, refresh: Int, at now: DispatchTime,
                          scheduled: DispatchTime?, periodUS: Int?) -> DispatchTime? {
    let limit = start + .milliseconds(48)
    let interval = 1_000_000 / min(refresh, 120)
    let opening = max(start + .milliseconds(32), limit - .microseconds(interval))
    guard now < opening else { return nil }
    var wake = min(scheduled ?? limit, limit)
    if let periodUS, opening < wake {
        let predicted = now + .microseconds(periodUS)
        if predicted >= opening {
            wake = min(wake, predicted + .microseconds(min(2_000, periodUS / 6)))
        }
    }
    return now < wake ? wake : nil
}

// A virtual clock isolates scheduling from capture and GPU cost. Each input
// is eligible video. Drain the pending frame even if playback stops there.
private struct Replay {
    let refresh: Int
    let policy: Int
    let latenessUS: Int
    var retained: [UInt64] = []
    var pending: [UInt64] = []
    var fallbackCount = 0

    mutating func play(_ times: [DispatchTime]) {
        var cadence = CaptureCadence()
        var start: DispatchTime?
        var first: DispatchTime?
        var latest: DispatchTime?
        var wake: DispatchTime?

        func scan(at time: DispatchTime) {
            guard let firstTime = first, let arrival = latest else {
                preconditionFailure("Scan without a pending frame")
            }
            retained.append((time.uptimeNanoseconds - arrival.uptimeNanoseconds) / 1_000)
            pending.append((time.uptimeNanoseconds - firstTime.uptimeNanoseconds) / 1_000)
            if wake != nil { fallbackCount += 1 }
            start = time
            first = nil
            latest = nil
            wake = nil
        }
        for now in times {
            if let due = wake, due + .microseconds(latenessUS) <= now {
                scan(at: due + .microseconds(latenessUS))
            }
            cadence.arrived(at: now.uptimeNanoseconds / 1_000)
            if first == nil { first = now }
            latest = now
            if let start {
                if policy == 46 {
                    wake = previousWake(start: start, refresh: refresh, at: now,
                                        scheduled: wake, periodUS: cadence.periodUS)
                } else {
                    let window = VideoScanWindow(start: start, refresh: refresh, hasTextDeadline: false)
                    wake = window.deferredUntil(at: now, nextRelease: nil, periodUS: cadence.periodUS)
                    if policy == 51, wake != nil,
                       window.acceptsUncertainFrame(at: now, nextRelease: nil, periodUS: cadence.periodUS) {
                        wake = nil
                    }
                }
                if let wake { precondition(wake > now && wake <= start + .milliseconds(48)) }
            }
            if wake == nil { scan(at: now) }
        }
        if let due = wake { scan(at: due + .microseconds(latenessUS)) }
        precondition(first == nil && latest == nil && wake == nil)
    }

    func report(_ name: String, inputs: Int) {
        func percentile(_ samples: [UInt64], _ p: Int) -> UInt64 {
            samples.sorted()[(p * samples.count - 1) / 100]
        }
        print(name, refresh, latenessUS, policy, inputs, retained.count,
              fallbackCount, retained.filter { $0 > 4_000 }.count, percentile(retained, 95), percentile(pending, 95), percentile(retained, 99), separator: ",")
    }
}

@main enum ReplayVideo {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count >= 3, let refresh = Int(args[1]), (1...1_000).contains(refresh) else {
            fputs("Usage: replay-video.sh REFRESH_HZ FILE.csv [...]\n", stderr)
            exit(2)
        }
        print("input,refresh_hz,timer_lateness_us,policy,arrivals,scans,timer_scans,wait_over_4ms,retained_p95_us,pending_p95_us,retained_p99_us")
        for path in args.dropFirst(2) {
            let url = URL(fileURLWithPath: path)
            let lines = try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
            guard let index = lines.first?.split(separator: ",").firstIndex(of: "arrival_ns"),
                  lines.count > 1 else { throw CocoaError(.fileReadCorruptFile) }
            var segments: [[DispatchTime]] = [[]]
            var previous: UInt64 = 0
            for line in lines.dropFirst() {
                let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                guard index < fields.count, let arrival = UInt64(fields[index]), arrival > previous else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if previous > 0 && arrival - previous > 100_000_000 { segments.append([]) }
                segments[segments.count - 1].append(DispatchTime(uptimeNanoseconds: arrival))
                previous = arrival
            }
            for jitter in [0, 650, 1_500] {
                for policy in [46, 50, 51] {
                    var replay = Replay(refresh: refresh, policy: policy, latenessUS: jitter)
                    for segment in segments { replay.play(segment) }
                    replay.report(url.lastPathComponent, inputs: lines.count - 1)
                }
            }
        }
    }
}
