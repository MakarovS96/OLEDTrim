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
    // Hold each retry until the test releases it, even after cancellation.
    var delays: [UInt64] = []
    var waiting: [CheckedContinuation<Void, Never>] = []
    var delaysFinished = 0
    var prefs: UserDefaults { UserDefaults(suiteName: suite)! }
    var enabled: Bool { prefs.bool(forKey: "enabled") }

    init(_ gpu: Renderer) { self.gpu = gpu }
    func clear() {
        for delay in waiting { delay.resume() }
        waiting.removeAll()
        prefs.removePersistentDomain(forName: suite)
    }

    func expectDelay(_ seconds: UInt64) async throws {
        try await eventually("No retry scheduled") { !self.waiting.isEmpty }
        try check(waiting.count == 1 && delays.last == seconds, "Unexpected delay or duplicate retry")
    }

    func fireRetry() async throws {
        try check(waiting.count == 1, "Missing or duplicate retry")
        let before = delaysFinished
        waiting.removeFirst().resume()
        try await eventually("Retry did not return") { self.delaysFinished == before + 1 }
    }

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
                              retryWait: { seconds in
            self.delays.append(seconds)
            await withCheckedContinuation { self.waiting.append($0) }
            self.delaysFinished += 1
        },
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

    // Job creation order can differ from selection and first-frame delivery order.
    func pending(on screen: Target) async throws -> StubJob {
        let live = jobs.filter { $0.target.id == screen.id && $0.stops == 0 }
        guard live.count == 1, let job = live.first, job.target == screen else {
            throw Failure("Expected one active job on display \(screen.id), found \(live.count)")
        }
        try await eventually("Missing callback for display \(screen.id)") { job.report != nil }
        try check(!job.ready, "Expected an undelivered first frame on display \(screen.id)")
        return job
    }

    func started(_ session: Session, on screen: Target? = nil) async throws -> StubJob {
        guard let target = screen ?? session.target else { throw Failure("No capture target") }
        let job = try await pending(on: target)
        let selected = target == session.target
        try check(session.isOn(target) && !session.isRunning(target), "Incorrect state before first frame")
        if selected { try check(session.busy && !session.running, "Marked running before first frame") }
        job.deliver()
        try check(session.isRunning(target) && session.isOn(target), "First frame did not enable filter")
        if selected { try check(session.running && !session.busy && session.isOn, "Selected status did not update") }
        if selected && job.target.isLegacyPanel && !session.temporaryDisplay {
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

            try await test("channel trims, mode, live settings and calibration survive a port change") { f in
                let session = f.launch()
                try check(!session.adaptive && session.trims == ChannelTrims(), "An untouched profile changed")
                session.toggle()
                let job = try await f.started(session)
                let trims = ChannelTrims(red: [-0.04, 0.03], green: [0.01, 0], blue: [0.04, -0.02])
                session.trims = trims
                session.adaptive = true
                session.split = true
                let sample = await session.calibrationPreview(horizontal: 0, vertical: 0)
                try check(sample != nil && sample !== session.original, "Zero base ignored channel adjustments")
                session.applyCalibration(horizontal: 0.01, vertical: 0.14)
                try check(job.options.adaptive == 1 && job.options.red == SIMD2<Float>(trims.red) &&
                          job.options.green == SIMD2<Float>(trims.green) && job.options.blue == SIMD2<Float>(trims.blue) &&
                          job.options.split == 1 && job.options.offset == 0.14, "Live options lost a calibration setting")
                session.suspend()
                f.display = Fixture.otherPort
                let reopened = f.launch()
                let restored = try await f.started(reopened)
                try check(reopened.adaptive && reopened.trims == trims && restored.options.red == job.options.red,
                          "Relaunch on another port lost channel settings")
                let other = Fixture.monitor(777, serial: 987)
                f.others = [other]
                reopened.selectDisplay(other.id)
                try check(!reopened.adaptive && reopened.trims == ChannelTrims() && !reopened.isOn,
                          "A new monitor inherited advanced settings")
                reopened.selectDisplay(Fixture.otherPort.id)
                reopened.reset()
                try check(reopened.running && !reopened.adaptive && reopened.trims == ChannelTrims() &&
                          restored.options.red == .zero && restored.options.offset == 0, "Reset retained a channel offset")
            }

            try await test("no trial writes before Keep, cancellation on changes of display, sleep and stop") { f in
                let session = f.launch()
                session.setPreset(.qdOLED)
                session.tryOtherMode()
                try check(session.trialSeconds == 0 && !session.isOn, "A trial started screen capture")
                session.toggle()
                let job = try await f.started(session)
                let old = ProfileStore(f.prefs).current
                session.tryOtherMode()
                session.trims.red.x = 0.07
                session.split = true
                try check(session.stateTitle(Fixture.screen) == "Right half" && session.capturesInSplitView,
                          "Trial split not reflected by the menu and status icon")
                try check(job.options.adaptive == 1 && job.options.red.x == 0.07 && job.options.split == 1 &&
                          ProfileStore(f.prefs).current == old, "Draft was saved or missing from the display")
                session.cancelTrial()
                try check(session.stateTitle(Fixture.screen) == "On" && !session.capturesInSplitView,
                          "Reverted trial left stale split indicators")
                try check(job.options.adaptive == 0 && job.options.red == .zero && !session.split &&
                          session.trialSeconds == 0, "Revert did not restore the original display")
                session.tryOtherMode()
                let second = Fixture.monitor(770, serial: 70)
                f.others = [second]
                session.selectDisplay(second.id)
                try check(job.options.adaptive == 0 && session.trialSeconds == 0, "Trial leaked to another screen")
                session.selectDisplay(Fixture.screen.id)
                session.tryOtherMode()
                session.suspend(forSleep: true)
                try check(ProfileStore(f.prefs).current == old && session.trialSeconds == 0, "Sleep committed a trial")
                session.restore()
                let resumed = try await f.started(session)
                session.tryOtherMode()
                session.split = true
                session.keepTrial()
                try check(session.capturesInSplitView && session.stateTitle(Fixture.screen) == "Right half",
                          "Kept trial lost its split indicators")
                try check(ProfileStore(f.prefs).current?.adaptive == true && resumed.options.adaptive == 1 &&
                          session.trialSeconds == 0, "Keep failed to save a trial")
                session.tryOtherMode()
                session.split = false
                try check(!session.capturesInSplitView && session.stateTitle(Fixture.screen) == "On",
                          "Full-screen trial still shows saved split mode")
                session.cancelTrial()
                try check(session.capturesInSplitView && session.stateTitle(Fixture.screen) == "Right half",
                          "Cancelling the full-screen trial did not restore split mode")
                session.tryOtherMode()
                session.toggle()
                try check(!f.enabled && session.trialSeconds == 0 && ProfileStore(f.prefs).current?.adaptive == true,
                          "Stopping a display saved trial values or restarted correction")
            }

            try await test("15-second trial expires without saving any edits") { f in
                let session = f.launch()
                session.verticalShift = 0.14
                session.toggle()
                let job = try await f.started(session)
                session.tryOtherMode()
                session.horizontalShift = -0.09
                session.split = true
                try check(session.trialSeconds == 15 && job.options.adaptive == 1, "No 15-second trial")
                try await Task.sleep(nanoseconds: 15_600_000_000)
                try check(!session.capturesInSplitView && session.stateTitle(Fixture.screen) == "On",
                          "Expired trial did not restore the menu")
                try check(session.trialSeconds == 0 && job.options.adaptive == 0 && job.options.horizontal == 0 &&
                          session.running && ProfileStore(f.prefs).current?.horizontal == 0, "Trial did not expire")
            }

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
                try check(first.stops == 0 && session.isRunning(a) && session.target == b &&
                          session.calibrationTarget == nil && !session.isOn &&
                          !session.split && session.verticalShift == 0 && session.horizontalShift == 0, "Profile bleed into B")
                session.setPreset(.woled)
                session.selectDisplay(a.id)
                try check(session.running && first.stops == 0 && f.jobs.count == 1 && f.prompts == [true] &&
                          first.options.horizontal == -0.09 && first.options.offset == 0.21 &&
                          first.options.split == 1, "Selecting B interrupted A or changed its settings")
                session.suspend()
                try check(first.stops == 1 && session.activeCount == 0, "Suspension left A running")
                // The first listed panel and the old display ID now refer to B.
                f.display = Fixture.monitor(10, serial: 91)
                f.others = []
                session = f.launch()
                try check(session.waitingForDisplay && !session.engaged && f.jobs.count == 1, "ID reuse started B")
                let moved = Fixture.monitor(99, serial: 90, scale: 2)
                f.others = [moved]
                session.checkDisplay()
                session.checkDisplay()
                let restored = try await f.started(session)
                try check(restored.target == moved && restored.target.width == 3024 && restored.target.height == 1964 &&
                          restored.options.pixels == 2 && restored.options.horizontal == -0.09 &&
                          restored.options.offset == 0.21 && restored.options.split == 1 && f.jobs.count == 2 &&
                          f.prompts == [true, false], "Failed to follow A across port and resolution change")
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
                try check(!session.isOn && !session.split && session.verticalShift == 0 &&
                          session.horizontalShift == 0, "A second APT0322 inherited the first panel's settings")
            }

            try await test("legacy auto-start blocked by an online but ineligible second APT0322") { f in
                f.prefs.set(true, forKey: "enabled")
                f.prefs.set(-0.23, forKey: "offset")
                f.prefs.set(true, forKey: "split")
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
                try check(session.verticalShift == -0.23 && session.split, "Lost calibration after conflict")
            }

            try await test("old placeholder does not swallow an unclaimed calibration") { f in
                f.prefs.set(-0.23, forKey: "offset")
                f.prefs.set(true, forKey: "split")
                let old = ProfileStore(f.prefs)
                old.update(.initial(for: Fixture.screen), for: "1556-802-0")
                let session = f.launch()
                let saved = ProfileStore(f.prefs)
                try check(session.verticalShift == -0.23 && session.split && !session.isOn &&
                          saved.current?.vertical == -0.23 && saved.profile(for: ProfileStore.unclaimed) == nil,
                          "Old default placeholder blocked migration")
            }

            for edit in [false, true] {
                try await test("unchanged legacy target survives conflict, manual edit = \(edit)") { f in
                    f.prefs.set(-0.23, forKey: "offset")
                    f.prefs.set(true, forKey: "enabled")
                    f.others = [Fixture.monitor(23, serial: 5, vendor: 1556, model: 802)]
                    let session = f.launch()
                    session.selectDisplay(Fixture.screen.id)
                    if edit { session.applyCalibration(horizontal: 0.05, vertical: 0.19) }
                    f.others = []
                    session.checkDisplay()
                    let saved = ProfileStore(f.prefs).current
                    try check(saved?.vertical == (edit ? 0.19 : -0.23) && saved?.enabled == false &&
                              !session.isOn && f.jobs.isEmpty, "Incorrect migration to remaining display")
                }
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

            try await test("delayed terminal frame stops only the original display after selection changes") { f in
                let a = Fixture.monitor(10, serial: 90), b = Fixture.monitor(11, serial: 91)
                f.display = a
                f.others = [b]
                let session = f.launch()
                session.selectDisplay(a.id)
                session.toggle(b)
                let other = try await f.started(session, on: b)
                session.setPreset(.qdOLED)
                session.toggle()
                let job = try await f.started(session)
                let feed = job.attachFeed(gpu)
                feed.work.sync { feed.stoppedFrame() }
                session.selectDisplay(b.id)
                try check(job.stops == 0 && session.running && session.activeCount == 2,
                          "Selecting B stopped A before its pending stop was resolved")
                try await eventually("Terminal frame left background capture running", timeout: 2) { job.stops == 1 }
                try check(!session.isOn(a) && session.target == b && session.running && session.notice.isEmpty &&
                          session.activeCount == 1 && other.stops == 0, "A's delayed failure affected B")
                session.selectDisplay(a.id)
                try check(job.stops == 1 && f.jobs.count == 2 && !session.isOn, "Switching displays lost a stop")
                session.toggle(b)
            }

            // MARK: - Concurrent captures

            try await test("per-display controls work without selecting a display") { f in
                let a = Fixture.screen, b = Fixture.monitor(10, serial: 90)
                f.others = [b]
                let session = f.launch()
                session.toggle(a)
                session.toggle(b)
                try check(session.target == nil && !session.canToggle && !session.engaged &&
                          session.activeCount == 2 && session.runningCount == 0 && session.isOn(a) && session.isOn(b),
                          "Starting individual displays changed the selection or lost a pending job")
                let first = try await f.pending(on: a)
                let second = try await f.started(session, on: b)
                try check(!session.isRunning(a) && session.isRunning(b) && session.runningCount == 1 && !f.enabled,
                          "B's first frame confirmed A")
                first.deliver()
                try check(session.isRunning(a) && session.isRunning(b) && f.enabled &&
                          session.runningCount == 2 && session.activeCount == 2 && session.target == nil,
                          "Out-of-order first frames lost a display")
                session.selectDisplay(b.id)
                session.toggle(a)
                first.deliver()
                try check(!session.isOn(a) && !f.enabled && first.stops == 1 && session.running &&
                          session.target == b && session.activeCount == 1 && second.stops == 0, "Stopping A affected B")
                session.toggle()
                try check(session.activeCount == 0 && !session.isOn(b) && second.stops == 1 && f.jobs.count == 2,
                          "Selected toggle failed to release the last stream")
            }

            try await test("live settings, split and scale stay on their own displays") { f in
                let a = Fixture.screen, b = Fixture.monitor(10, serial: 90), c = Fixture.monitor(11, serial: 91)
                f.others = [b]
                let session = f.launch()
                session.selectDisplay(a.id)
                session.applyCalibration(horizontal: 0.07, vertical: -0.19)
                session.split = true
                session.toggle()
                let first = try await f.started(session)
                session.toggle(b)
                let second = try await f.started(session, on: b)
                session.selectDisplay(b.id)
                session.applyCalibration(horizontal: -0.08, vertical: 0.22)
                try check(first.options.pixels == 2 && first.options.horizontal == 0.07 &&
                          first.options.offset == -0.19 && first.options.split == 1 &&
                          second.options.pixels == 1 && second.options.horizontal == -0.08 &&
                          second.options.offset == 0.22 && second.options.split == 0, "Live settings crossed displays")
                f.others.append(c)
                session.checkDisplay()
                session.selectDisplay(c.id)
                try check(!session.isOn && session.capturesInSplitView && session.horizontalShift == 0 && session.verticalShift == 0 &&
                          !session.split && session.activeCount == 2 && f.jobs.count == 2,
                          "A third display inherited an active profile")
                session.setPreset(.qdOLED)
                session.selectDisplay(a.id)
                try check(session.running && session.split && session.reverse && session.horizontalShift == 0.07 &&
                          session.verticalShift == -0.19, "A lost settings when selecting C")
                session.reset()
                try check(!session.capturesInSplitView && first.options.offset == 0 &&
                          first.options.horizontal == 0 && first.options.split == 0 &&
                          second.options.horizontal == -0.08 && second.options.offset == 0.22 &&
                          first.stops == 0 && second.stops == 0, "Reset affected the wrong live stream")
                session.suspend()
            }

            try await test("a background startup failure and late callbacks cannot corrupt the selected stream") { f in
                let a = Fixture.screen, b = Fixture.monitor(10, serial: 90)
                f.others = [b]
                var session = f.launch()
                session.selectDisplay(a.id)
                session.toggle()
                session.toggle(b)
                let selected = try await f.pending(on: a)
                let broken = try await f.pending(on: b)
                broken.report?(Failure("B failed before its first frame"))
                try check(session.busy && !session.running && !session.isOn(b) && session.notice.isEmpty &&
                          session.activeCount == 1 && selected.stops == 0 && broken.stops == 1,
                          "Background failure was attributed to A")
                session.toggle(b)
                let replacement = try await f.started(session, on: b)
                broken.deliver()
                broken.report?(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
                try check(session.busy && !f.enabled && session.isRunning(b) && replacement.stops == 0,
                          "A stale callback stopped the replacement or confirmed another display")
                selected.deliver()
                replacement.report?(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
                try check(session.running && f.enabled && !session.isOn(b) && session.activeCount == 1 &&
                          session.notice.isEmpty && replacement.stops == 1, "System stop on B affected A")
                session.suspend()
                session = f.launch()
                _ = try await f.started(session, on: a)
                try check(session.target == a && !session.isOn(b) && f.jobs.count == 4, "Stopped B was restored")
                session.suspend()
            }

            try await test("unselected display reconnects silently on a different port, even after a restart") { f in
                let a = Fixture.screen, b = Fixture.monitor(10, serial: 90)
                let moved = Fixture.monitor(72, serial: 90, scale: 2)
                f.others = [b]
                var session = f.launch()
                session.selectDisplay(b.id)
                session.applyCalibration(horizontal: -0.13, vertical: 0.08)
                session.split = true
                session.toggle()
                let old = try await f.started(session)
                session.selectDisplay(a.id)
                session.toggle()
                let foreground = try await f.started(session)
                f.others = []
                session.checkDisplay()
                try check(old.stops == 1 && session.activeCount == 1 && session.running &&
                          foreground.stops == 0 && session.target == a, "Unplugging B interrupted A")
                session.suspend()
                session = f.launch()
                let current = try await f.started(session)
                let checks = f.prompts
                f.others = [moved]
                for _ in 0..<3 { session.checkDisplay() }
                let returned = try await f.started(session, on: moved)
                old.report?(Failure("late error on previous port"))
                try check(session.target == a && session.running && session.activeCount == 2 &&
                          current.stops == 0 && f.jobs.count == 4 && f.prompts == checks + [false],
                          "Background reconnect changed selection, prompted or duplicated a job")
                try check(returned.options.pixels == 2 && returned.options.horizontal == -0.13 &&
                          returned.options.offset == 0.08 && returned.options.split == 1,
                          "Background reconnect lost calibration or reused the old display scale")
                f.others = [b]
                session.checkDisplay()
                let back = try await f.started(session, on: b)
                returned.report?(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
                try check(returned.stops == 1 && back.options.pixels == 1 && session.isRunning(b) &&
                          session.target == a && current.stops == 0 && f.jobs.count == 5,
                          "A coalesced port change or stale stop lost the unselected stream")
                session.suspend()
            }

            for explicitStop in [false, true] {
                let reason = explicitStop ? "a system stop" : "a terminal frame"
                try await test("two displays swap IDs while \(reason) is pending on A") { f in
                    let a = Fixture.monitor(10, serial: 90), b = Fixture.monitor(11, serial: 91, scale: 2)
                    let movedA = Fixture.monitor(b.id, serial: 90), movedB = Fixture.monitor(a.id, serial: 91, scale: 2)
                    f.display = a
                    f.others = [b]
                    let session = f.launch()
                    session.selectDisplay(a.id)
                    session.applyCalibration(horizontal: 0.03, vertical: -0.18)
                    session.split = true
                    session.toggle()
                    let first = try await f.started(session)
                    session.selectDisplay(b.id)
                    session.setPreset(.woled)
                    session.toggle()
                    let second = try await f.started(session)
                    let feed = first.attachFeed(gpu)
                    feed.work.sync {
                        feed.stoppedFrame()
                        if explicitStop {
                            feed.stoppedWithError(NSError(domain: SCStreamErrorDomain,
                                                         code: SCStreamError.Code.userStopped.rawValue))
                        }
                    }
                    // Both keys are still present. Neither old display ID is vacant.
                    f.display = movedB
                    f.others = [movedA]
                    session.checkDisplay()
                    let newB = try await f.started(session, on: movedB)
                    try check(first.stops == 1 && second.stops == 1 && session.target == movedB &&
                              newB.options.pixels == 2 && newB.options.horizontal == 0.10 &&
                              newB.options.offset == 0 && newB.options.split == 0, "ID swap changed B's profile")
                    if !explicitStop {
                        let newA = try await f.started(session, on: movedA)
                        try check(newA.options.pixels == 1 && newA.options.horizontal == 0.03 &&
                                  newA.options.offset == -0.18 && newA.options.split == 1,
                                  "ID swap changed A's live calibration")
                    }
                    session.selectDisplay(movedA.id)
                    try check(session.isOn == !explicitStop && session.isRunning(movedB) &&
                              session.horizontalShift == 0.03 && session.verticalShift == -0.18 && session.split &&
                              f.jobs.count == (explicitStop ? 3 : 4), "System stop applied to the wrong profile")
                    session.suspend()
                }
            }

            try await test("restart restores both enabled displays, only the background one, then neither") { f in
                let a = Fixture.screen, b = Fixture.monitor(10, serial: 90)
                f.others = [b]
                var session = f.launch()
                session.selectDisplay(a.id)
                session.toggle(a)
                session.toggle(b)
                let first = try await f.started(session, on: a)
                let second = try await f.started(session, on: b)
                session.suspend()
                session.suspend()
                try check(first.stops == 1 && second.stops == 1 && session.activeCount == 0,
                          "Suspending two displays released a job twice or leaked one")
                f.display = b
                f.others = [a]
                session = f.launch()
                session.restore()
                session.checkDisplay()
                _ = try await f.started(session, on: b)
                _ = try await f.started(session, on: a)
                try check(session.target == a && session.activeCount == 2 && f.jobs.count == 4 &&
                          f.prompts == [true, true, false, false], "Relaunch did not restore both displays exactly once")
                session.toggle()
                session.suspend()
                session = f.launch()
                _ = try await f.started(session, on: b)
                try check(session.target == a && !session.isOn && session.activeCount == 1 &&
                          !f.enabled && f.jobs.count == 5, "Selected OFF suppressed background ON")
                session.toggle(b)
                session.suspend()
                session = f.launch()
                try check(session.target == a && !session.isOn(b) && session.activeCount == 0 &&
                          f.jobs.count == 5 && f.prompts.count == 5, "A manually disabled display restarted")
            }

            try await test("a missing selection waits while another display keeps running") { f in
                let a = Fixture.screen, b = Fixture.monitor(10, serial: 90)
                f.others = [b]
                let session = f.launch()
                session.selectDisplay(a.id)
                session.toggle(a)
                session.toggle(b)
                let first = try await f.started(session, on: a)
                let second = try await f.started(session, on: b)
                f.unplug()
                try f.checkAbsent(session, resume: true)
                try check(session.activeCount == 1 && session.isRunning(b) && first.stops == 1 && second.stops == 0,
                          "Losing the selected display stopped its neighbor")
                session.selectDisplay(b.id)
                try check(session.target == b && session.running && !session.waitingForDisplay && f.enabled,
                          "Selecting B cancelled the missing display's resume")
                f.connected = true
                f.display = Fixture.otherPort
                session.checkDisplay()
                _ = try await f.started(session, on: Fixture.otherPort)
                try check(session.target == b && session.running && session.activeCount == 2 &&
                          second.stops == 0 && f.jobs.count == 3, "Returning A took selection or restarted B")
                session.suspend()
            }

            try await test("cancel only the missing background display and ignore stale menu actions") { f in
                let a = Fixture.screen, b = Fixture.monitor(10, serial: 90)
                let replacement = Fixture.monitor(b.id, serial: 91)
                f.others = [b]
                let session = f.launch()
                session.selectDisplay(a.id)
                session.toggle(a)
                let first = try await f.started(session)
                session.toggle(b)
                let other = try await f.started(session, on: b)
                f.others = [replacement]
                session.checkDisplay()
                guard let key = b.profileKey else { throw Failure("Fixture B requires a stable key") }
                try check(other.stops == 1 && !session.canToggle(b) && session.canToggle(replacement) &&
                          session.waitingProfiles.map(\.key) == [key], "The wrong display is waiting after ID reuse")
                session.toggle(b)
                try check(!session.isOn(replacement) && f.jobs.count == 2, "Stale menu action toggled a different display")
                session.cancelResume(for: key)
                f.others = [b]
                session.checkDisplay()
                try check(session.waitingProfiles.isEmpty && session.target == a && session.running &&
                          session.activeCount == 1 && first.stops == 0 && f.enabled &&
                          !session.isOn(b) && f.jobs.count == 2, "Cancelling missing B affected A or let B resume")
                session.suspend()
            }

            try await test("same-name display numbers follow serials through waiting and swapped ports") { f in
                let a = Fixture.monitor(10, serial: 91), b = Fixture.monitor(11, serial: 90)
                guard let keyA = a.profileKey, let keyB = b.profileKey, keyA != keyB else {
                    throw Failure("Fixture requires distinct serials")
                }
                f.display = a
                f.others = [b]
                let session = f.launch()
                session.toggle(a)
                session.toggle(b)
                _ = try await f.started(session, on: a)
                _ = try await f.started(session, on: b)
                let titleA = session.displayTitle(a), titleB = session.displayTitle(b)
                try check(Set([titleA, titleB]) == ["OLED (1)", "OLED (2)"], "Same-name displays were not numbered")

                f.others = []
                session.checkDisplay()
                try check(session.displayTitle(a) == titleA && session.waitingProfiles.count == 1 &&
                          session.waitingProfiles.first?.key == keyB && session.waitingProfiles.first?.name == titleB,
                          "Connected and waiting displays lost their distinct names")
                f.unplug()
                session.checkDisplay()
                let waiting = Dictionary(uniqueKeysWithValues: session.waitingProfiles.map { ($0.key, $0.name) })
                try check(waiting == [keyA: titleA, keyB: titleB] && session.activeCount == 0,
                          "Names changed when both displays were waiting")

                let movedA = Fixture.monitor(b.id, serial: a.serial), movedB = Fixture.monitor(a.id, serial: b.serial)
                f.display = movedB
                session.checkDisplay()
                _ = try await f.started(session, on: movedB)
                try check(session.displayTitle(movedB) == titleB && session.waitingProfiles.first?.name == titleA,
                          "The first returning display took its neighbor's name")
                f.others = [movedA]
                session.checkDisplay()
                _ = try await f.started(session, on: movedA)
                try check(session.displayTitle(movedA) == titleA && session.displayTitle(movedB) == titleB &&
                          session.waitingProfiles.isEmpty && session.runningCount == 2 && f.jobs.count == 4,
                          "Names followed the list order or port IDs instead of the saved profiles")
                session.suspend()
            }

            try await test("identical monitors can run simultaneously only with temporary profiles") { f in
                let a = Fixture.monitor(10, serial: 0), b = Fixture.monitor(11, serial: 0)
                f.display = a
                f.others = [b]
                var session = f.launch()
                session.selectDisplay(a.id)
                session.setPreset(.woled)
                session.split = true
                session.toggle()
                let first = try await f.started(session)
                session.selectDisplay(b.id)
                try check(session.temporaryDisplay && !session.isOn && !session.split && session.horizontalShift == 0,
                          "Duplicate display inherited its twin's temporary state")
                session.setPreset(.qdOLED)
                session.toggle()
                let second = try await f.started(session)
                session.selectDisplay(a.id)
                try check(session.temporaryDisplay && session.running && session.split && session.activeCount == 2 &&
                          first.options.horizontal == 0.10 && second.options.offset == 0.14 &&
                          second.options.horizontal == 0 && second.options.split == 0, "Temporary profiles merged")
                session.suspend()
                session = f.launch()
                try check(session.target == nil && session.activeCount == 0 && f.jobs.count == 2 &&
                          ProfileStore(f.prefs).current == nil, "Ambiguous profiles persisted or started silently")
                session.selectDisplay(a.id)
                try check(session.temporaryDisplay && session.horizontalShift == 0 && !session.split && !session.isOn,
                          "Reopened ambiguous display kept a temporary profile")
            }

            // MARK: - Launch, saved settings and permissions

            try await test("a future preset does not erase other displays") { f in
                let key = "displayProfiles.v1"
                let original = Data("""
                {"selected":"1556-802-0","future":7,"profiles":{
                  "1556-802-0":{"name":"TYPEC","preset":"custom","horizontal":0,"vertical":0.14,
                                "reverse":false,"split":true,"enabled":false,"other":9},
                  "4321-222-90":{"name":"OLED","preset":"future","horizontal":0,"vertical":-0.06,
                                 "reverse":true,"split":false,"enabled":true}}}
                """.utf8)
                f.prefs.set(original, forKey: key)
                f.others = [Fixture.monitor(10, serial: 90)]
                let session = f.launch()
                try check(session.verticalShift == 0.14 && session.split, "Valid calibration lost")
                session.verticalShift = 0.17
                let saved = ProfileStore(f.prefs)
                try check(saved.current?.vertical == 0.17 && saved.enabledKeys.isEmpty && f.jobs.isEmpty &&
                          f.prefs.data(forKey: key + ".backup") == original, "Unsafe recovery")
                let root = try JSONSerialization.jsonObject(with: f.prefs.data(forKey: key) ?? Data()) as? [String: Any]
                let records = root?["profiles"] as? [String: [String: Any]]
                try check(records?["4321-222-90"]?["preset"] as? String == "future" &&
                          records?["1556-802-0"]?["other"] as? Int == 9 && root?["future"] as? Int == 7,
                          "Discarded unrecognized settings")
                session.selectDisplay(10)
                try check(!session.isOn && session.verticalShift == 0, "Guessed an unknown preset")
                session.verticalShift = 0.09
                let edited = ProfileStore(f.prefs)
                try check(edited.current?.vertical == 0.09 && edited.current?.enabled == false &&
                          edited.profile(for: "1556-802-0")?.vertical == 0.17 &&
                          f.prefs.data(forKey: key + ".backup") == original,
                          "Manual recovery lost another display or replaced the original backup")
            }

            try await test("broken profile book is backed up before registration") { f in
                let key = "displayProfiles.v1"
                let original = Data("unfinished".utf8)
                f.prefs.set(original, forKey: key)
                f.prefs.set(true, forKey: "enabled")
                let session = f.launch()
                session.verticalShift = 0.11
                try check(f.prefs.data(forKey: key + ".backup") == original &&
                          ProfileStore(f.prefs).current?.vertical == 0.11 && f.jobs.isEmpty,
                          "Malformed book overwrote the backup or revived legacy capture")
            }

            try await test("saved v1 profiles retain calibration and restore an unselected enabled TYPEC") { f in
                // A literal pre-upgrade book exercises compatibility independently of today's encoder.
                let stored = """
                {"selected":"4321-222-90","legacyOwner":"1556-802-0","requireSelection":false,"profiles":{
                  "1556-802-0":{"name":"TYPEC","preset":"custom","horizontal":-0.04,"vertical":0.14,
                                "reverse":false,"split":true,"enabled":true},
                  "4321-222-90":{"name":"OLED","preset":"custom","horizontal":0.19,"vertical":-0.06,
                                 "reverse":true,"split":false,"enabled":false}}}
                """
                f.prefs.set(Data(stored.utf8), forKey: "displayProfiles.v1")
                f.prefs.set(-0.31, forKey: "offset")
                let b = Fixture.monitor(10, serial: 90)
                f.others = [b]
                let session = f.launch()
                let old = try await f.started(session, on: Fixture.screen)
                try check(session.target == b && !session.isOn && session.horizontalShift == 0.19 &&
                          session.verticalShift == -0.06 && session.reverse && !session.split,
                          "The previous selection or its signed calibration was lost during upgrade")
                try check(old.options.offset == 0.14 && old.options.horizontal == -0.04 && old.options.split == 1 &&
                          f.prompts == [false] && f.jobs.count == 1, "Saved TYPEC settings were replaced by defaults")
                session.toggle(Fixture.screen)
            }

            try await test("legacy TYPEC settings migrate even after selecting a different monitor") { f in
                f.prefs.set(true, forKey: "enabled")
                f.prefs.set(-0.17, forKey: "offset")
                let b = Fixture.monitor(10, serial: 90)
                f.unplug()
                f.others = [b]
                let session = f.launch()
                session.selectDisplay(b.id)
                session.setPreset(.woled)
                f.display = Fixture.screen
                f.connected = true
                session.checkDisplay()
                let restored = try await f.started(session, on: Fixture.screen)
                try check(session.target == b && !session.isOn && session.horizontalShift == 0.10 &&
                          restored.options.offset == -0.17 && f.prompts == [false] && f.jobs.count == 1,
                          "An unclaimed TYPEC profile was lost or migrated to the selected screen")
                session.toggle(Fixture.screen)
            }

            try await test("fresh launch, quit on, relaunch on, quit off, relaunch off") { f in
                var session = f.launch()
                try check(!session.engaged && !f.enabled && f.prompts.isEmpty, "First launch should be idle")
                try check(session.horizontalShift == 0 && session.verticalShift == 0 && !session.split,
                          "A new TYPEC display should start with zero shift on both axes")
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
                session.horizontalShift = 0.09
                session.split = true
                session.reverse = true
                try check(active.options.offset == -0.23 && active.options.split == 1, "Live settings not updated")
                session.suspend()
                session = f.launch()
                let restored = try await f.started(session)
                try check(session.split && session.reverse && session.strength == 0.23, "UI preferences lost")
                try check(restored.options.split == 1 && restored.options.offset == -0.23 && restored.options.horizontal == 0.09 &&
                          restored.options.pixels == 2 && restored.options.overlay == 1, "Wrong job options")
                session.reset()
                try check(session.running && restored.options.horizontal == 0 && restored.options.offset == 0 &&
                          restored.options.split == 0, "Reset did not clear both live TYPEC shifts and split")
                session.toggle()
                session = f.launch()
                try check(!session.split && !session.reverse && session.verticalShift == 0 &&
                          session.horizontalShift == 0, "Reset failed to persist")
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

            func streamError(_ code: SCStreamError.Code) -> NSError {
                NSError(domain: SCStreamErrorDomain, code: code.rawValue)
            }

            try await test("wake retries one confirmed monitor without interrupting its neighbor") { f in
                let a = Fixture.screen, b = Fixture.monitor(55, serial: 55)
                f.others = [b]
                let session = f.launch()
                session.selectDisplay(a.id)
                session.verticalShift = 0.14
                session.toggle(a)
                session.toggle(b)
                _ = try await f.started(session, on: a)
                _ = try await f.started(session, on: b)
                session.suspend(forSleep: true)
                session.restore()
                let other = try await f.started(session, on: b)
                let first = try await f.pending(on: a)
                first.report?(CaptureStartupError.firstFrameTimeout)
                try await f.expectDelay(1)
                session.restore()
                session.retry()
                first.deliver()
                try check(f.enabled && !session.canRetry && !session.running && session.activeCount == 1 &&
                          session.stateTitle(a) == "Retrying…" && f.jobs.count == 4 && first.stops == 1,
                          "Duplicate restore or stale frame bypassed backoff")
                session.selectDisplay(b.id)
                try await f.fireRetry()
                let second = try await f.pending(on: a)
                first.report?(streamError(.userStopped))
                second.report?(streamError(.noCaptureSource))
                try await f.expectDelay(2)
                try await f.fireRetry()
                let restored = try await f.started(session, on: a)
                try check(session.target == b && session.runningCount == 2 && other.stops == 0 &&
                          restored.options.offset == 0.14 && f.prompts == [true, true, false, false, false, false],
                          "Retry targeted the selection, changed options or requested permission")
                session.suspend()
            }

            try await test("automatic retries are bounded and manual retry gives a fresh budget") { f in
                f.prefs.set(true, forKey: "enabled")
                let session = f.launch()
                for seconds: UInt64 in [1, 2, 4] {
                    let job = try await f.pending(on: Fixture.screen)
                    job.report?(streamError(.failedToStart))
                    try await f.expectDelay(seconds)
                    session.restore()
                    try await f.fireRetry()
                }
                let last = try await f.pending(on: Fixture.screen)
                last.report?(CaptureStartupError.displayUnavailable)
                session.restore()
                session.checkDisplay()
                try check(f.enabled && session.canRetry && session.paused && !session.notice.isEmpty &&
                          f.jobs.count == 4 && f.delays == [1, 2, 4], "Retry limit lost intent or did not pause")
                session.retry()
                session.retry()
                let manual = try await f.pending(on: Fixture.screen)
                manual.report?(streamError(.noDisplayList))
                try await f.expectDelay(1)
                try await f.fireRetry()
                _ = try await f.started(session)
                try check(f.prompts == [false, false, false, false, true, false] && session.notice.isEmpty,
                          "Manual retry duplicated requests or retained stale warning")
                session.toggle()
            }

            for event in ["off", "sleep", "unplug", "port change", "permission loss"] {
                try await test("pending retry is cancelled on \(event)") { f in
                    f.prefs.set(true, forKey: "enabled")
                    let session = f.launch()
                    let job = try await f.pending(on: Fixture.screen)
                    job.report?(CaptureStartupError.displayUnavailable)
                    try await f.expectDelay(1)
                    switch event {
                    case "off": session.toggle()
                    case "sleep": session.suspend(forSleep: true)
                    case "unplug": f.unplug()
                    case "port change": f.display = Fixture.otherPort
                    default: f.granted = false
                    }
                    try await f.fireRetry()
                    let keep = event != "off" && event != "permission loss"
                    try check(f.enabled == keep && job.stops == 1 && !session.canRetry,
                              "Failed to retire the retry or lost saved state")
                    if event == "port change" {
                        let replacement = try await f.started(session)
                        try check(replacement.target == Fixture.otherPort && f.jobs.count == 2 && f.prompts.count == 2,
                                  "Obsolete retry raced the replacement")
                    } else {
                        try check(f.jobs.count == 1 && !session.engaged &&
                                  session.permissionMissing == (event == "permission loss"), "Obsolete capture started")
                    }
                    session.suspend()
                }
            }

            try await test("only confirmed transient failures retry, and user stops always win") { f in
                let session = f.launch()
                session.toggle()
                let first = try await f.pending(on: Fixture.screen)
                first.report?(streamError(.noCaptureSource))
                try check(!f.enabled && !session.isOn, "Unconfirmed startup was retried")
                let failures: [Error] = [UnconfirmedStop(), streamError(.userStopped), streamError(.userDeclined),
                                         NSError(domain: "unrelated", code: SCStreamError.Code.noCaptureSource.rawValue)]
                for error in failures {
                    session.toggle()
                    _ = try await f.started(session)
                    session.suspend(forSleep: true)
                    session.restore()
                    let waking = try await f.pending(on: Fixture.screen)
                    waking.report?(error)
                    session.restore()
                    try check(!f.enabled && !session.isOn && !session.canRetry && f.delays.isEmpty,
                              "Retried an explicit stop, permission denial or unrelated error")
                }
            }

            for sleep in [false, true] {
                try await test("queued permission denial precedes \(sleep ? "sleep" : "port change")") { f in
                    f.prefs.set(true, forKey: "enabled")
                    let session = f.launch()
                    let job = try await f.started(session)
                    let feed = job.attachFeed(gpu)
                    let denial = streamError(.userDeclined)
                    feed.work.sync { feed.stoppedWithError(denial) }
                    if sleep {
                        session.suspend(forSleep: true)
                    } else {
                        f.display = Fixture.otherPort
                        session.checkDisplay()
                    }
                    session.restore()
                    await Task.yield()
                    try check(!f.enabled && !session.isOn && session.permissionMissing &&
                              f.jobs.count == 1 && f.prompts == [false], "Retried after a queued denial")
                    session.toggle()
                    _ = try await f.started(session)
                    try check(!session.permissionMissing, "Successful manual retry retained denial")
                    session.toggle()
                }
            }

            try await test("capture permission refusal takes priority over a concurrent port change") { f in
                f.prefs.set(true, forKey: "enabled")
                let session = f.launch()
                let job = try await f.pending(on: Fixture.screen)
                f.display = Fixture.otherPort
                job.report?(streamError(.userDeclined))
                session.checkDisplay()
                session.restore()
                try check(!f.enabled && !session.isOn && f.jobs.count == 1 && f.prompts == [false],
                          "A reconnect raced a permission denial")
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
                f.jobs.last?.report?(Failure("first frame failed"))
                try check(!f.enabled && !session.engaged && session.notice == "first frame failed", "Unexpected recovery")
                session.restore()
                try check(f.jobs.count == 2, "Failed startup must not restart itself")
            }

            try await test("sleep, wake, duplicate restore and stale callbacks") { f in
                let session = f.launch()
                session.toggle()
                let old = try await f.started(session)
                session.suspend(forSleep: true)
                session.suspend(forSleep: true)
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

            try await test("TYPEC sends a terminal frame just before display sleep") { f in
                let session = f.launch()
                session.verticalShift = 0.14
                session.toggle()
                let old = try await f.started(session)
                let feed = old.attachFeed(gpu)
                feed.work.sync { feed.stoppedFrame() }
                // The monitor is still online when the sleep notification arrives.
                session.suspend(forSleep: true)
                try check(f.enabled && !session.engaged && old.stops == 1, "Sleep erased TYPEC's confirmed ON")
                session.restore()
                session.restore()
                let resumed = try await f.started(session)
                try check(resumed.options.offset == 0.14 && f.jobs.count == 2 && f.prompts == [true, false],
                          "Wake did not silently restore the calibrated filter exactly once")
                session.toggle()
            }

            try await test("sleep preserves only confirmed filters, including a delayed monitor") { f in
                let stopped = Fixture.monitor(41, serial: 41)
                let starting = Fixture.monitor(42, serial: 42)
                f.others = [stopped, starting]
                let session = f.launch()
                session.selectDisplay(Fixture.screen.id)
                session.toggle(Fixture.screen)
                session.toggle(stopped)
                session.toggle(starting)
                let active = try await f.started(session, on: Fixture.screen)
                let cancelled = try await f.started(session, on: stopped)
                let pending = try await f.pending(on: starting)
                let feed = cancelled.attachFeed(gpu)
                feed.work.sync {
                    feed.stoppedFrame()
                    feed.stoppedWithError(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
                }
                let sleeping = active.attachFeed(gpu)
                sleeping.work.sync { sleeping.stoppedFrame() }
                f.display = nil  // Still online, but already missing from the active list.
                session.suspend(forSleep: true)
                session.suspend(forSleep: true)
                pending.deliver()
                try check(f.enabled && f.jobs.allSatisfy { $0.stops == 1 }, "Sleep lost ON or leaked a stream")
                session.restore()
                try check(session.activeCount == 0 && !session.isOn(stopped) && !session.isOn(starting),
                          "Wake enabled a manually stopped or unconfirmed filter")
                _ = try await f.resume(session, on: Fixture.otherPort)
                try check(session.runningCount == 1 && f.jobs.count == 4, "Wake resumed the wrong filters")
                session.toggle(Fixture.otherPort)
            }

            try await test("unexplained terminal frame before quit or mode change remains off") { f in
                for quit in [false, true] {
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
                        if quit {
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

            try await test("missing legacy offset defaults to zero without losing saved capture and split") { f in
                f.prefs.set(true, forKey: "enabled")
                f.prefs.set(true, forKey: "split")
                let session = f.launch()
                let job = try await f.started(session)
                try check(session.verticalShift == 0 && session.horizontalShift == 0 &&
                          job.options.horizontal == 0 && job.options.offset == 0 && job.options.split == 1,
                          "Migration invented a correction or dropped the saved split setting")
                session.suspend()
            }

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
                f.prefs.set(0.16, forKey: "offset")
                let entered = DispatchSemaphore(value: 0)
                let resume = DispatchSemaphore(value: 0)
                let intermediate = DispatchSemaphore(value: 0)
                let session = Session(gpu, preferences: f.prefs, available: { [Fixture.screen] }, connected: { _ in true },
                                      permission: { _ in false }, previewSample: { _, bytes, options in
                    if options.offset == 0.16 {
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

            try await test("first-frame timeout on a new activation stays off") { f in
                let session = f.launch()
                session.toggle()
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
