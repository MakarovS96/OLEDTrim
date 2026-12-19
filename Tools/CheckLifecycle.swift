// Build with Tools/check-lifecycle.sh. No desktop capture or real app preferences.
import AppKit

@MainActor private final class StubJob: CaptureJob {
    let target: Target
    var ready = false
    var options: Options
    var stops = 0
    var failAtStart = false
    var report: (@MainActor (String?) -> Void)?

    init(_ target: Target, _ options: Options) {
        self.target = target
        self.options = options
    }

    func start(_ callback: @escaping @MainActor (String?) -> Void) async throws {
        if failAtStart { throw Failure("start failed") }
        report = callback
    }
    func deliver() { ready = true; report?(nil) }
    func update(_ value: Options) { options = value }
    func stop() { stops += 1 } // Keep callback to exercise late deliveries.
}

@MainActor private final class Fixture {
    static let screen = Target(id: 123, frame: CGRect(x: 0, y: 0, width: 2048, height: 1280),
                               scale: 2, refresh: 120)
    let suite = "local.oledtrim.tests.lifecycle." + UUID().uuidString
    let gpu: Renderer
    var display: Target? = screen
    var connected = true
    var granted = true
    var failAtStart = false
    var prompts: [Bool] = []
    var jobs: [StubJob] = []
    var prefs: UserDefaults { UserDefaults(suiteName: suite)! }
    var enabled: Bool { prefs.bool(forKey: "enabled") }

    init(_ gpu: Renderer) { self.gpu = gpu }
    func clear() { prefs.removePersistentDomain(forName: suite) }

    func launch() -> Session {
        let session = Session(gpu, preferences: prefs, locate: { self.display },
                              connected: { self.connected },
                              permission: { self.prompts.append($0); return self.granted },
                              makeJob: { target, _, options in
            let job = StubJob(target, options)
            job.failAtStart = self.failAtStart
            self.jobs.append(job)
            return job
        })
        session.restore()
        return session
    }

    func started(_ session: Session) async throws -> StubJob {
        guard let job = jobs.last else { throw Failure("No capture job created") }
        try await eventually("Waiting for a fake first frame") { job.report != nil }
        try check(session.busy && !session.running, "Marked running before first frame")
        job.deliver()
        try check(session.running && !session.busy && enabled, "First frame did not enable filter")
        return job
    }
}

private func check(_ ok: Bool, _ reason: String, line: Int = #line) throws {
    if !ok { throw Failure("CheckLifecycle.swift:\(line) — \(reason)") }
}

@MainActor private func eventually(_ reason: String, timeout: Double = 1, _ ok: () -> Bool) async throws {
    let until = ProcessInfo.processInfo.systemUptime + timeout
    while !ok() {
        try check(ProcessInfo.processInfo.systemUptime < until, reason)
        try await Task.sleep(nanoseconds: 5_000_000)
    }
}

@main @MainActor struct CheckLifecycle {
    static func main() async {
        do {
            let gpu = try Renderer()
            func test(_ name: String, _ body: @MainActor (Fixture) async throws -> Void) async throws {
                let fixture = Fixture(gpu)
                defer { fixture.clear() }
                try await body(fixture)
                print("PASS \(name)")
            }

            try await test("fresh launch, quit on, relaunch on, quit off, relaunch off") { f in
                var session = f.launch()
                try check(!session.engaged && !f.enabled && f.prompts.isEmpty, "First launch should be idle")
                session.toggle()
                try check(!f.enabled, "Request alone persisted ON")
                let first = try await f.started(session)
                session.suspend()
                try check(f.enabled && first.stops == 1 && !session.engaged, "Quit lost last confirmed state")
                session = f.launch()
                session.restore()
                let second = try await f.started(session)
                try check(f.prompts == [true, false] && f.jobs.count == 2, "Restore should be silent and unique")
                session.toggle()
                session.suspend()
                try check(!f.enabled && second.stops == 1, "Explicit OFF not preserved")
                session = f.launch()
                try check(!session.engaged && f.jobs.count == 2, "Relaunch after OFF started a stream")
            }

            try await test("split and signed shift survive relaunch and reset") { f in
                var session = f.launch()
                session.toggle()
                let active = try await f.started(session)
                session.strength = 0.23
                session.split = true
                session.reverse = true
                try check(active.options.offset == -0.23 && active.options.split == 1, "Live settings not updated")
                session.suspend()
                session = f.launch()
                let restored = try await f.started(session)
                try check(session.split && session.reverse && session.strength == 0.23, "UI preferences lost")
                try check(restored.options.split == 1 && restored.options.offset == -0.23 &&
                          restored.options.pixels == 2 && restored.options.overlay == 1, "Wrong job options")
                session.reset()
                session.toggle()
                session = f.launch()
                try check(!session.split && !session.reverse && session.strength == 0.14, "Reset failed to persist")
            }

            try await test("permission refusal on restore and manual start") { f in
                f.prefs.set(true, forKey: "enabled")
                f.granted = false
                let session = f.launch()
                try check(!f.enabled && session.permissionMissing && !session.engaged, "Permission failure not handled")
                session.toggle()
                session.checkDisplay()
                try check(f.prompts == [false, true] && f.jobs.isEmpty, "Unexpected prompt or capture")
                f.granted = true
                session.toggle()
                _ = try await f.started(session)
                try check(!session.permissionMissing && session.notice.isEmpty, "Permission notice persisted")
                session.toggle()
            }

            try await test("absent monitor on launch, then reconnect") { f in
                f.prefs.set(true, forKey: "enabled")
                f.display = nil
                f.connected = false
                let session = f.launch()
                session.toggle()
                try check(!f.enabled && !session.engaged && !session.notice.isEmpty, "Unavailable screen kept ON")
                f.connected = true
                f.display = Fixture.screen
                session.checkDisplay()
                try check(f.prompts.isEmpty && f.jobs.isEmpty, "Unexpected capture after disconnection")
            }

            try await test("unsupported mode recovers, physical disconnect disables") { f in
                let session = f.launch()
                session.toggle()
                let original = try await f.started(session)
                f.display = nil
                session.checkDisplay()
                try check(f.enabled && original.stops == 1 && !session.engaged, "Unsupported mode lost intent")
                f.display = Fixture.screen
                session.checkDisplay()
                let replacement = try await f.started(session)
                f.display = nil
                f.connected = false
                session.checkDisplay()
                try check(!f.enabled && !session.engaged && replacement.stops == 1, "Disconnect left capture enabled")
            }

            try await test("startup exception and callback failure before first frame") { f in
                f.prefs.set(true, forKey: "enabled")
                f.failAtStart = true
                let session = f.launch()
                try await eventually("Startup exception not handled") { !session.engaged }
                try check(!f.enabled && session.notice == "start failed" && f.jobs.first?.stops == 1, "Startup cleanup")
                f.failAtStart = false
                session.toggle()
                try await eventually("Missing callback") { f.jobs.last?.report != nil }
                f.jobs.last?.report?("first frame failed")
                try check(!f.enabled && !session.engaged && session.notice == "first frame failed", "Unexpected recovery")
                session.restore()
                try check(f.jobs.count == 2, "Failed startup must not restart itself")
            }

            try await test("sleep, wake, duplicate restore and stale callbacks") { f in
                let session = f.launch()
                session.toggle()
                let old = try await f.started(session)
                session.suspend()
                session.suspend()
                f.connected = false
                f.display = nil
                session.checkDisplay()
                try check(f.enabled && !session.engaged && old.stops == 1, "Sleep lost intent")
                f.connected = true
                f.display = Fixture.screen
                session.restore()
                session.restore()
                _ = try await f.started(session)
                old.report?("stale callback")
                try check(f.jobs.count == 2 && session.running && session.notice.isEmpty, "Stale event interrupted new job")
                session.toggle()
                session.suspend()
                session.restore()
                try check(!session.engaged && !f.enabled && f.jobs.count == 2, "Wake reactivated stopped session")
            }

            try await test("cancel pending startup, ignore late first frame") { f in
                let session = f.launch()
                session.toggle()
                try await eventually("Startup never began") { f.jobs.first?.report != nil }
                session.toggle()
                f.jobs.first?.deliver()
                try check(!f.enabled && !session.engaged && f.jobs.first?.stops == 1, "Late frame resurrected stream")
            }

            try await test("first-frame timeout") { f in
                f.prefs.set(true, forKey: "enabled")
                let session = f.launch()
                try check(session.busy, "Timeout test never started")
                try await eventually("First frame did not time out", timeout: 11) { !session.engaged }
                try check(!f.enabled && f.jobs.first?.stops == 1 && !session.notice.isEmpty, "Timeout cleanup failed")
            }
        } catch {
            print("FAIL \(error.localizedDescription)")
            exit(1)
        }
    }
}
