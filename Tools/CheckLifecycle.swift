// Build with Tools/check-lifecycle.sh. No desktop capture or real app preferences.
import AppKit
import ScreenCaptureKit

@MainActor private final class StubJob: CaptureJob {
    let target: Target
    var ready = false
    var options: Options
    var stops = 0
    var failAtStart = false
    private var feed: Feed?
    var report: (@MainActor (Error?) -> Void)?

    init(_ target: Target, _ options: Options) {
        self.target = target
        self.options = options
    }

    func start(_ callback: @escaping @MainActor (Error?) -> Void) async throws {
        if failAtStart { throw Failure("start failed") }
        report = callback
    }
    func deliver() { ready = true; report?(nil) }
    func update(_ value: Options) { options = value }
    // Real frame queue and stop handling, without creating an SCStream.
    func attachFeed(_ gpu: Renderer) -> Feed {
        let sink = Feed(gpu, CAMetalLayer(), target, options) { [weak self] error in
            DispatchQueue.main.async { [weak self] in self?.report?(error) }
        }
        feed = sink
        return sink
    }
    func stop() -> StopDisposition {
        stops += 1 // Keep callback to exercise late deliveries.
        defer { feed = nil }
        return feed?.end() ?? .allowResume
    }
}

@MainActor private final class Fixture {
    static let screen = Target(id: 123, frame: CGRect(x: 0, y: 0, width: 2048, height: 1280),
                               scale: 2, refresh: 120, name: "TYPEC", vendor: 1556, model: 802, serial: 0)
    static let otherPort = Target(id: 456, frame: CGRect(x: -2048, y: 100, width: 2048, height: 1280),
                                  scale: 2, refresh: 60, name: "TYPEC", vendor: 1556, model: 802, serial: 0)
    static func monitor(_ id: CGDirectDisplayID, serial: UInt32, vendor: UInt32 = 4321,
                        model: UInt32 = 222, scale: CGFloat = 1, name: String = "OLED") -> Target {
        let size = scale == 1 ? CGSize(width: 3440, height: 1440) : CGSize(width: 1512, height: 982)
        return Target(id: id, frame: CGRect(origin: CGPoint(x: -size.width, y: 90), size: size),
                      scale: scale, refresh: 144, name: name, vendor: vendor, model: model, serial: serial)
    }
    let suite = "local.oledtrim.tests.lifecycle." + UUID().uuidString
    let gpu: Renderer
    var display: Target? = screen
    var others: [Target] = []
    var available: [Target] { [display].compactMap { $0 } + others }
    var connected = true
    var granted = true
    var failAtStart = false
    var prompts: [Bool] = []
    var jobs: [StubJob] = []
    var prefs: UserDefaults { UserDefaults(suiteName: suite)! }
    var enabled: Bool { prefs.bool(forKey: "enabled") }

    init(_ gpu: Renderer) { self.gpu = gpu }
    func clear() { prefs.removePersistentDomain(forName: suite) }

    func unplug() {
        display = nil
        connected = false
    }

    func checkAbsent(_ session: Session, resume: Bool) throws {
        let starts = jobs.count, checks = prompts.count
        for _ in 0..<3 {
            session.checkDisplay()
            try check(session.target == nil && !session.canToggle && !session.isOn && !session.engaged,
                      "Unplugged display should disable the switch and release the stream")
            session.toggle()
            try check(enabled == resume && session.waitingForDisplay == resume,
                      "A disabled switch changed the saved intent")
        }
        try check(jobs.count == starts && prompts.count == checks, "Capture or permission check while absent")
    }

    func resume(_ session: Session, on screen: Target) async throws -> StubJob {
        let starts = jobs.count, checks = prompts
        connected = true
        display = screen
        session.checkDisplay()
        session.checkDisplay()
        let job = try await started(session)
        session.checkDisplay()
        try check(jobs.count == starts + 1 && prompts == checks + [false], "Reconnect did not start once silently")
        try check(job.target == screen && session.target == screen && session.isOn && !session.waitingForDisplay,
                  "Reconnect used stale target or left filter waiting")
        return job
    }

    func launch() -> Session {
        let session = Session(gpu, preferences: prefs, available: { self.available },
                              connected: { key in
            self.available.contains { $0.profileKey == key } ||
            (self.connected && (key == Fixture.screen.profileKey || key == ProfileStore.unclaimed))
        },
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

    func startTemporary(_ screen: Target) async throws -> (Session, StubJob) {
        display = screen
        let session = launch()
        session.selectDisplay(screen.id)
        try check(session.temporaryDisplay && !session.isOn, "Expected a fresh temporary profile")
        session.applyCalibration(horizontal: -0.18, vertical: 0.12)
        session.split = true
        session.toggle()
        let job = try await started(session)
        return (session, job)
    }

    func started(_ session: Session) async throws -> StubJob {
        guard let job = jobs.last else { throw Failure("No capture job created") }
        try await eventually("Waiting for a fake first frame") { job.report != nil }
        try check(session.busy && !session.running, "Marked running before first frame")
        job.deliver()
        try check(session.running && !session.busy && session.isOn, "First frame did not enable filter")
        if job.target.isLegacyPanel && !session.temporaryDisplay {
            try check(enabled, "First frame did not persist ON for legacy panel")
        }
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

            // MARK: - Display selection and profile identity

            try await test("single external display, presets, calibration preview and reset") { f in
                let screen = Fixture.monitor(10, serial: 90)
                f.display = screen
                let session = f.launch()
                try check(session.target == screen && session.canToggle && !session.isOn && f.prompts.isEmpty,
                          "New external display should be selected but off")
                try check(session.horizontalShift == 0 && session.verticalShift == 0 && !session.split,
                          "New model inherited APT0322 calibration")
                session.setPreset(.qdOLED)
                try check(session.preset == .qdOLED && session.verticalShift == 0.14 && session.horizontalShift == 0,
                          "QD-OLED should adjust Y only")
                session.setPreset(.woled)
                try check(session.preset == .woled && session.verticalShift == 0 && session.horizontalShift == 0.10,
                          "WOLED should adjust X only")
                session.setPreset(.rgb)
                try check(session.preset == .rgb && session.verticalShift == 0 && session.horizontalShift == 0,
                          "RGB should clear both axes")
                session.toggle()
                let job = try await f.started(session)
                try check(job.target.width == 3440 && job.target.height == 1440 && job.options.pixels == 1,
                          "Wrong 1x capture dimensions or shift scale")
                let profile = ProfileStore(f.prefs).current
                let preview = await session.calibrationPreview(horizontal: -0.18, vertical: 0.12)
                try check(preview != nil && preview !== session.original && ProfileStore(f.prefs).current == profile &&
                          job.options.horizontal == 0 && job.options.offset == 0, "Preview applied an unconfirmed choice")
                session.applyCalibration(horizontal: -0.18, vertical: 0.12)
                try check(session.preset == .custom && job.options.horizontal == -0.18 && job.options.offset == 0.12,
                          "Calibration failed to update the live profile")
                session.horizontalShift = 2
                session.verticalShift = -2
                try check(job.options.horizontal == 0.35 && job.options.offset == -0.35, "Unbounded channel shifts")
                session.reset()
                try check(session.running && job.options.horizontal == 0 && job.options.offset == 0, "Generic reset")
                session.toggle()
            }

            try await test("choose between two panels, persist both profiles and restore by serial") { f in
                let a = Fixture.monitor(10, serial: 90), b = Fixture.monitor(11, serial: 91, scale: 2)
                f.display = a
                f.others = [b]
                var session = f.launch()
                session.selectDisplay(999)
                session.toggle()
                try check(session.displays.count == 2 && session.target == nil && !session.canToggle &&
                          f.prompts.isEmpty && f.jobs.isEmpty, "Picked a display without an explicit choice")
                session.selectDisplay(a.id)
                session.applyCalibration(horizontal: -0.09, vertical: 0.21)
                session.split = true
                session.toggle()
                let first = try await f.started(session)
                session.calibrationTarget = a
                session.selectDisplay(b.id)
                try check(first.stops == 1 && session.target == b && session.calibrationTarget == nil && !session.isOn &&
                          !session.split && session.verticalShift == 0 && session.horizontalShift == 0, "Profile bleed into B")
                session.setPreset(.woled)
                session.selectDisplay(a.id)
                let resumed = try await f.started(session)
                try check(resumed.options.horizontal == -0.09 && resumed.options.offset == 0.21 &&
                          resumed.options.split == 1 && f.prompts == [true, false], "Lost A on explicit return")
                session.suspend()
                // The first listed panel and the old display ID now refer to B.
                f.display = Fixture.monitor(10, serial: 91)
                f.others = []
                session = f.launch()
                try check(session.waitingForDisplay && !session.engaged && f.jobs.count == 2, "ID reuse started B")
                let moved = Fixture.monitor(99, serial: 90, scale: 2)
                f.others = [moved]
                session.checkDisplay()
                session.checkDisplay()
                let restored = try await f.started(session)
                try check(restored.target == moved && restored.target.width == 3024 && restored.target.height == 1964 &&
                          restored.options.pixels == 2 && restored.options.horizontal == -0.09 &&
                          restored.options.offset == 0.21 && restored.options.split == 1 && f.jobs.count == 3 &&
                          f.prompts == [true, false, false], "Failed to follow A across port and resolution change")
                session.toggle()
                session.selectDisplay(10)
                try check(session.preset == .woled && session.horizontalShift == 0.10 &&
                          !session.split && !session.isOn, "B lost its independent saved profile")
            }

            try await test("legacy preferences wait for APT0322 and migrate only once") { f in
                f.prefs.set(true, forKey: "enabled")
                f.prefs.set(-0.22, forKey: "offset")
                f.prefs.set(true, forKey: "reverse")
                f.prefs.set(true, forKey: "split")
                f.connected = false
                f.display = Fixture.monitor(10, serial: 90)
                var session = f.launch()
                try check(session.waitingForDisplay && f.jobs.isEmpty && f.prompts.isEmpty,
                          "Legacy capture started on an unrelated screen")
                f.others = [Fixture.screen]
                session.checkDisplay()
                let job = try await f.started(session)
                try check(job.target == Fixture.screen && job.options.offset == -0.22 && job.options.split == 1 &&
                          session.reverse && f.prompts == [false], "APT0322 did not claim legacy settings")
                session.toggle()
                session.applyCalibration(horizontal: 0.11, vertical: -0.24)
                session.suspend()
                f.prefs.set(true, forKey: "enabled")
                f.prefs.set(0.30, forKey: "offset")
                session = f.launch()
                try check(!session.isOn && session.horizontalShift == 0.11 && session.verticalShift == -0.24 &&
                          session.split && f.jobs.count == 1, "Legacy defaults applied a second time")
                let another = Fixture.monitor(52, serial: 91, vendor: 1556, model: 802)
                f.others.append(another)
                session.selectDisplay(another.id)
                try check(!session.isOn && !session.split && session.verticalShift == 0.14 &&
                          session.horizontalShift == 0, "A second APT0322 inherited the first panel's settings")
            }

            try await test("legacy auto-start blocked by an online but ineligible second APT0322") { f in
                f.prefs.set(true, forKey: "enabled")
                var visible = Fixture.screen
                visible.legacyConflict = true
                f.display = visible
                let session = f.launch()
                try check(!session.isOn && !session.canToggle && !f.enabled, "Ambiguous legacy migration enabled capture")
                f.display = Fixture.screen
                session.checkDisplay()
                session.selectDisplay(Fixture.screen.id)
                try check(session.target == Fixture.screen && !session.isOn && f.prompts.isEmpty && f.jobs.isEmpty,
                          "Legacy ON revived when a conflicting panel disappeared")
            }

            try await test("unknown and duplicate identities are manual and temporary") { f in
                let a = Fixture.monitor(10, serial: 0)
                let twin = Fixture.monitor(11, serial: 0)
                var conflict = a
                conflict.identityConflict = true // An online but ineligible twin is not in the list.
                try check(a.profileKey != nil && a.profileKey == twin.profileKey, "Bad serial-less fallback")
                for screens in [[Fixture.monitor(10, serial: 10, vendor: 0)], [Fixture.monitor(10, serial: 10, model: 0)],
                                [a, twin], [conflict]] {
                    f.clear()
                    f.display = screens[0]
                    f.others = Array(screens.dropFirst())
                    let count = f.jobs.count
                    var session = f.launch()
                    try check(session.target == nil && !session.canToggle, "Unidentified display auto-selected")
                    session.selectDisplay(10)
                    try check(session.temporaryDisplay && !session.isOn, "Unidentified screen used persistent settings")
                    session.setPreset(.qdOLED)
                    session.toggle()
                    let job = try await f.started(session)
                    f.unplug()
                    f.others = []
                    session.checkDisplay()
                    try check(job.stops == 1 && !session.engaged && !session.waitingForDisplay, "Temporary filter persisted")
                    f.display = screens[0]
                    session.checkDisplay()
                    session = f.launch()
                    try check(!session.isOn && f.jobs.count == count + 1 &&
                              ProfileStore(f.prefs).current == nil, "Temporary display silently resumed")
                }
            }

            try await test("temporary profile survives a mode change on the same display") { f in
                let screen = Fixture.monitor(10, serial: 0, vendor: 0)
                let newMode = Fixture.monitor(screen.id, serial: 0, vendor: 0, scale: 2)
                let (session, original) = try await f.startTemporary(screen)

                f.display = newMode
                session.selectDisplay(newMode.id)
                session.checkDisplay()
                let resumed = try await f.started(session)
                try check(original.stops == 1 && f.jobs.count == 2 && f.prompts == [true, false],
                          "Mode change should restart exactly once without requesting permission")
                try check(session.temporaryDisplay && resumed.target == newMode && resumed.options.pixels == 2 &&
                          resumed.options.horizontal == -0.18 && resumed.options.offset == 0.12 && resumed.options.split == 1,
                          "Changing mode lost the temporary correction settings")
                session.toggle()
            }

            let original = Fixture.monitor(10, serial: 90, vendor: 0)
            let renamed = Fixture.monitor(10, serial: 90, vendor: 0, name: "Other OLED")
            let differentSerial = Fixture.monitor(10, serial: 91, vendor: 0)
            var differentKey = Fixture.monitor(10, serial: 90)
            differentKey.identityConflict = true
            for (field, replacement) in [("name", renamed), ("profile key", differentKey),
                                         ("serial without a profile key", differentSerial)] {
                try await test("reused temporary display ID with a different \(field) starts fresh") { f in
                    let (session, job) = try await f.startTemporary(original)

                    // The menu selection can arrive before the next display poll.
                    f.display = replacement
                    session.selectDisplay(replacement.id)
                    try check(job.stops == 1 && session.temporaryDisplay && session.target == replacement,
                              "Did not replace the outgoing temporary display")
                    try check(!session.isOn && !session.engaged && !session.paused &&
                              f.jobs.count == 1 && f.prompts == [true],
                              "Reused ID with a different \(field) inherited ON or started capture")
                    try check(session.horizontalShift == 0 && session.verticalShift == 0 && !session.split,
                              "Reused ID with a different \(field) inherited calibration or split")
                    job.deliver()
                    session.checkDisplay()
                    try check(!session.isOn && f.jobs.count == 1 && ProfileStore(f.prefs).current == nil,
                              "Late frame or polling restored the previous temporary profile")
                }
            }

            try await test("new identity conflict clears ON without erasing calibration") { f in
                let a = Fixture.monitor(10, serial: 0)
                f.display = a
                let session = f.launch()
                session.setPreset(.woled)
                session.toggle()
                let job = try await f.started(session)
                f.others = [Fixture.monitor(11, serial: 0)]
                session.checkDisplay()
                try check(job.stops == 1 && !session.isOn && session.target == nil, "Captured an ambiguous display")
                f.others = []
                session.checkDisplay()
                let relaunched = f.launch()
                relaunched.selectDisplay(a.id)
                try check(!relaunched.isOn && relaunched.preset == .woled && f.jobs.count == 1,
                          "Ambiguity either left silent ON or erased calibration")
            }

            try await test("unconfirmed stop on a still-connected panel before manual switch") { f in
                let a = Fixture.monitor(10, serial: 90), b = Fixture.monitor(11, serial: 91)
                f.display = a
                f.others = [b]
                let session = f.launch()
                session.selectDisplay(a.id)
                session.setPreset(.qdOLED)
                session.toggle()
                let job = try await f.started(session)
                let feed = job.attachFeed(gpu)
                feed.work.sync { feed.stoppedFrame() }
                session.selectDisplay(b.id)
                session.selectDisplay(a.id)
                try check(job.stops == 1 && f.jobs.count == 1 && !session.isOn, "Switching displays lost a stop")
            }

            // MARK: - Launch, saved settings and permissions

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

            // MARK: - Disconnect and resume

            try await test("launch and relaunch without monitor, then reconnect") { f in
                f.prefs.set(true, forKey: "enabled")
                f.unplug()
                var session = f.launch()
                try f.checkAbsent(session, resume: true)
                session.suspend()
                session = f.launch()
                try f.checkAbsent(session, resume: true)
                try check(f.prompts.isEmpty && f.jobs.isEmpty, "Launch tried to capture a missing display")
                _ = try await f.resume(session, on: Fixture.otherPort)
                session.toggle()
            }

            try await test("never enabled or explicitly disabled stays off across reconnect") { f in
                f.unplug()
                let session = f.launch()
                for manualOff in [false, true] {
                    if manualOff {
                        session.toggle()
                        _ = try await f.started(session)
                        session.toggle()
                        f.unplug()
                    }
                    try f.checkAbsent(session, resume: false)
                    f.connected = true
                    f.display = Fixture.screen
                    session.checkDisplay()
                    session.restore()
                    try check(!session.isOn && session.canToggle && f.jobs.count == (manualOff ? 1 : 0)
                              && f.prompts == (manualOff ? [true] : []), "Replug overrode OFF")
                }
            }

            try await test("same port, new port and immediate target replacement") { f in
                let session = f.launch()
                session.split = true
                session.strength = 0.21
                session.reverse = true
                session.toggle()
                var job = try await f.started(session)
                for screen in [Fixture.screen, Fixture.otherPort] {
                    f.unplug()
                    try f.checkAbsent(session, resume: true)
                    try check(job.stops == 1, "Unplug should stop the old job exactly once")
                    let old = job
                    job = try await f.resume(session, on: screen)
                    old.report?(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
                    try check(session.running && f.enabled && job.options.offset == -0.21 && job.options.split == 1,
                              "Lost settings or accepted callback from disconnected screen")
                }
                // macOS may coalesce removal and addition into one notification.
                let feed = job.attachFeed(gpu)
                feed.work.sync { feed.stoppedFrame() }
                let replacement = try await f.resume(session, on: Fixture.screen)
                try check(job.stops == 1, "Target replacement left previous capture alive")
                // The failed stream can also be the first sign of a changed display ID.
                f.display = Fixture.otherPort
                replacement.report?(Failure("old display disappeared"))
                let latest = try await f.started(session)
                try check(replacement.stops == 1 && latest.target == Fixture.otherPort && session.notice.isEmpty,
                          "Error on the previous display interrupted its replacement")
                session.toggle()
            }

            try await test("unplug during first manual startup does not commit an unconfirmed ON") { f in
                let session = f.launch()
                session.toggle()
                try await eventually("Startup never began") { f.jobs.first?.report != nil }
                f.unplug()
                try f.checkAbsent(session, resume: false)
                f.jobs.first?.deliver()
                f.connected = true
                f.display = Fixture.screen
                session.checkDisplay()
                try check(!session.isOn && !f.enabled && f.jobs.count == 1 && f.prompts == [true],
                          "Late first frame armed automatic resume")
            }

            try await test("cancel waiting, including replug before the display notification") { f in
                for replugBeforeClick in [false, true] {
                    f.clear()
                    f.prefs.set(true, forKey: "enabled")
                    f.unplug()
                    let session = f.launch()
                    try f.checkAbsent(session, resume: true)
                    if replugBeforeClick { f.connected = true; f.display = Fixture.otherPort }
                    session.cancelResume()
                    try check(!session.waitingForDisplay && !f.enabled, "Cancel did not persist OFF")
                    f.connected = true
                    f.display = Fixture.otherPort
                    session.checkDisplay()
                    let relaunched = f.launch()
                    try check(!relaunched.isOn && f.jobs.isEmpty && f.prompts.isEmpty, "Cancelled resume restarted")
                }
            }

            try await test("unsupported mode, unplug, unsupported mode, valid target") { f in
                let session = f.launch()
                session.toggle()
                let original = try await f.started(session)
                f.display = nil
                session.checkDisplay()
                try check(session.paused && session.canToggle && original.stops == 1, "Unsupported mode lost intent")
                f.unplug()
                try f.checkAbsent(session, resume: true)
                f.connected = true
                session.checkDisplay()
                try check(session.paused && session.isOn && session.canToggle && !session.waitingForDisplay,
                          "Connected unsupported mode remained in unplugged state")
                try check(f.jobs.count == 1 && f.prompts == [true], "Unsupported mode started capture")
                _ = try await f.resume(session, on: Fixture.otherPort)
                session.toggle()
            }

            try await test("replug startup throws after monitor disappears again") { f in
                f.prefs.set(true, forKey: "enabled")
                f.unplug()
                let session = f.launch()
                f.failAtStart = true
                f.connected = true
                f.display = Fixture.screen
                session.checkDisplay()
                try check(session.busy && f.jobs.count == 1, "Reconnect never started")
                f.unplug() // start() throws before checkDisplay() receives the second disconnect.
                try await eventually("Startup error left stream alive") { !session.engaged }
                try check(f.enabled && f.jobs.first?.stops == 1, "Second disconnect discarded saved intent")
                try f.checkAbsent(session, resume: true)
                f.failAtStart = false
                _ = try await f.resume(session, on: Fixture.otherPort)
                session.toggle()
            }

            // MARK: - Capture failures, cancellation and sleep

            try await test("startup exception and callback failure before first frame") { f in
                f.prefs.set(true, forKey: "enabled")
                f.failAtStart = true
                let session = f.launch()
                try await eventually("Startup exception not handled") { !session.engaged }
                try check(!f.enabled && session.notice == "start failed" && f.jobs.first?.stops == 1, "Startup cleanup")
                f.failAtStart = false
                session.toggle()
                try await eventually("Missing callback") { f.jobs.last?.report != nil }
                f.jobs.last?.report?(Failure("first frame failed"))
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
                old.report?(Failure("stale callback"))
                old.report?(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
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

            try await test("Control Center stop remains off after wake and relaunch") { f in
                let session = f.launch()
                session.toggle()
                let job = try await f.started(session)
                let feed = job.attachFeed(gpu)
                feed.work.sync {
                    feed.stoppedFrame()
                    feed.stoppedWithError(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
                }
                try await eventually("No stop notification from Feed") { !session.engaged }
                job.deliver()
                try check(!f.enabled && !session.isOn && job.stops == 1, "User stop did not turn off capture")
                try check(session.notice.isEmpty, "Lost the user cancellation reason")
                session.suspend()
                session.restore()
                let relaunched = f.launch()
                try check(!relaunched.isOn && f.jobs.count == 1 && f.prompts == [true], "Capture resumed after user stop")
            }

            try await test("terminal frame without a delegate callback eventually closes the overlay") { f in
                let session = f.launch()
                session.toggle()
                let job = try await f.started(session)
                let feed = job.attachFeed(gpu)
                feed.work.sync { feed.stoppedFrame() }
                try await eventually("Terminal frame left session active", timeout: 2) { job.stops == 1 }
                try check(!session.engaged && !session.notice.isEmpty, "Missing fallback notification")
                session.restore()
                try check(!f.enabled && !session.isOn && f.jobs.count == 1, "Unknown stop reason resumed capture")
            }

            try await test("unrelated runtime error with the same numeric code preserves intent") { f in
                let session = f.launch()
                session.toggle()
                let job = try await f.started(session)
                let feed = job.attachFeed(gpu)
                feed.work.sync {
                    feed.stoppedFrame()
                    feed.stoppedWithError(NSError(domain: "local.oledtrim.test", code: SCStreamError.Code.userStopped.rawValue))
                }
                try await eventually("No system failure notification from Feed") { !session.engaged }
                try check(f.enabled && session.paused && !session.engaged, "Runtime failure treated as user stop")
                session.restore()
                _ = try await f.started(session)
                try check(f.prompts == [true, false] && job.stops == 1, "Runtime recovery failed")
                session.toggle()
            }

            for explicitStop in [false, true] {
                let reason = explicitStop ? "user stop" : "terminal frame without reason"
                for suspendFirst in [false, true] {
                    let timing = suspendFirst ? " before suspend and wake" : ""
                    try await test("\(reason) racing a confirmed disconnect\(timing)") { f in
                        let session = f.launch()
                        session.toggle()
                        let job = try await f.started(session)
                        let feed = job.attachFeed(gpu)
                        feed.work.sync {
                            feed.stoppedFrame()
                            if explicitStop {
                                feed.stoppedWithError(NSError(domain: SCStreamErrorDomain,
                                                             code: SCStreamError.Code.userStopped.rawValue))
                            }
                        }
                        // Stop disposition is recorded, but the main-actor callback is still pending.
                        f.unplug()
                        if suspendFirst {
                            // Sleep or quit can reach Session before the display notification.
                            session.suspend()
                            try check(!session.engaged && job.stops == 1 && f.enabled == !explicitStop,
                                      "Suspension saved the wrong intent when unplugged")
                            session.restore()
                        }
                        try f.checkAbsent(session, resume: !explicitStop)
                        try check(job.stops == 1 && f.jobs.count == 1 && f.prompts == [true],
                                  "Disconnect or wake released twice or tried a missing display")
                        if explicitStop {
                            f.connected = true
                            f.display = Fixture.otherPort
                            session.checkDisplay()
                            try check(!session.isOn && f.jobs.count == 1 && f.prompts == [true], "User stop ignored")
                        } else {
                            _ = try await f.resume(session, on: Fixture.otherPort)
                            session.toggle()
                        }
                    }
                }
            }

            try await test("stop fallback arrives before display notification on unplug") { f in
                let session = f.launch()
                session.toggle()
                let job = try await f.started(session)
                let feed = job.attachFeed(gpu)
                f.unplug()
                feed.work.sync { feed.stoppedFrame() }
                try await eventually("Missing unplug fallback", timeout: 2) { job.stops == 1 }
                try check(f.enabled, "Fallback cleared intent despite confirmed unplug")
                try f.checkAbsent(session, resume: true)
                _ = try await f.resume(session, on: Fixture.screen)
                session.toggle()
            }

            try await test("terminal frame immediately before sleep or mode change") { f in
                for sleep in [false, true] {
                    for explicitStop in [false, true] {
                        let session = f.launch()
                        session.toggle()
                        let job = try await f.started(session)
                        let count = f.jobs.count
                        let feed = job.attachFeed(gpu)
                        feed.work.sync {
                            feed.stoppedFrame()
                            if explicitStop {
                                feed.stoppedWithError(NSError(domain: SCStreamErrorDomain,
                                                            code: SCStreamError.Code.userStopped.rawValue))
                            }
                        }
                        // Interrupt before either the main-thread callback or the fallback timer.
                        if sleep {
                            session.suspend()
                            session.restore()
                        } else {
                            f.display = nil
                            session.checkDisplay()
                            f.display = Fixture.screen
                            session.checkDisplay()
                        }
                        try check(!session.isOn && !f.enabled && f.jobs.count == count, "Stop lost during transition")
                    }
                }
            }

            try await test("turn off while paused, including if the monitor returns just before the click") { f in
                for restoredBeforeClick in [false, true] {
                    let session = f.launch()
                    session.toggle()
                    let original = try await f.started(session)
                    f.display = nil
                    session.checkDisplay()
                    try check(session.paused && session.isOn && session.canToggle, "Paused filter cannot be stopped")
                    if restoredBeforeClick { f.display = Fixture.screen }
                    let count = f.jobs.count
                    session.toggle()
                    try check(!session.isOn && !f.enabled && original.stops == 1, "Explicit OFF lost during pause")
                    f.display = Fixture.screen
                    session.checkDisplay()
                    let relaunched = f.launch()
                    try check(!relaunched.isOn && f.jobs.count == count, "Mode change or relaunch ignored OFF")
                }
            }

            // MARK: - Regression checks for migration, previews and timeouts

            try await test("legacy signed offsets migrate and direction survives zero") { f in
                for reverse in [false, true] {
                    f.clear()
                    f.prefs.set(reverse ? -0.18 : 0.18, forKey: "offset")
                    var session = f.launch()
                    try check(session.reverse == reverse && session.strength == 0.18, "Legacy direction not restored")
                    session.strength = 0
                    session = f.launch()
                    try check(session.reverse == reverse && session.strength == 0, "Direction lost at zero")
                    session.reverse.toggle()
                    session = f.launch()
                    try check(session.reverse != reverse && session.strength == 0, "Direction change at zero lost")
                }
            }

            try await test("busy preview coalesces changes and ignores stale errors") { f in
                let entered = DispatchSemaphore(value: 0)
                let resume = DispatchSemaphore(value: 0)
                let intermediate = DispatchSemaphore(value: 0)
                let session = Session(gpu, preferences: f.prefs, available: { [Fixture.screen] }, connected: { _ in true },
                                      permission: { _ in false }, previewSample: { _, bytes, options in
                    if options.offset == 0.14 {
                        entered.signal()
                        guard resume.wait(timeout: .now() + 2) == .success else {
                            throw Failure("Main actor blocked by preview")
                        }
                        throw Failure("Stale error")
                    }
                    if options.offset != -0.25 { intermediate.signal() }
                    return bytes
                })
                defer { resume.signal() }
                try await eventually("Preview never started") { entered.wait(timeout: .now()) == .success }
                try check(session.previewBusy && session.previewError.isEmpty, "Synchronous preview blocked the UI")
                for i in 1...25 { session.strength = Double(i) / 100 }
                session.reverse = true
                try check(f.prefs.double(forKey: "offset") == -0.25, "Preview blocked preference updates")
                resume.signal()
                try await eventually("Preview never finished") { !session.previewBusy }
                func renderedIntermediate() -> Bool { intermediate.wait(timeout: .now()) == .success }
                try check(!renderedIntermediate(), "Rendered intermediate settings")
                try check(session.preview !== session.original && session.previewError.isEmpty, "Stale preview won")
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
