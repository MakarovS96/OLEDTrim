import AppKit

@MainActor protocol CaptureJob: AnyObject {
    var target: Target { get }
    var ready: Bool { get }
    func start(_ callback: @escaping @MainActor (String?) -> Void) async throws
    func update(_ value: Options)
    func stop()
}

extension Live: CaptureJob {}

// A user preference and a live capture are different things. In particular,
// shutting down the app releases the capture but leaves the preference alone.
@MainActor final class Session: ObservableObject {
    typealias Factory = @MainActor (Target, Renderer, Options) -> any CaptureJob
    private let renderer: Renderer
    private let strip: TestStrip
    private let preferences: UserDefaults
    private let locate: @MainActor () -> Target?
    private let connected: @MainActor () -> Bool
    private let permission: @MainActor (Bool) -> Bool
    private let makeJob: Factory
    let original: NSImage
    @Published private(set) var preview: NSImage
    @Published private(set) var target: Target?
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var notice = ""
    @Published private(set) var permissionMissing = false
    @Published var strength = 0.14 { didSet { refresh() } }
    @Published var reverse = false { didSet { refresh() } }
    @Published var split = false {
        didSet {
            preferences.set(split, forKey: "split")
            live?.update(liveOptions)
            statusChanged?()
        }
    }
    var statusChanged: (() -> Void)?
    private var live: (any CaptureJob)?
    private var suspended = false
    private var timeout: Task<Void, Never>?
    private var desired: Bool {
        get { preferences.bool(forKey: "enabled") }
        set { preferences.set(newValue, forKey: "enabled") }
    }
    var engaged: Bool { running || busy }
    var signed: Float { Float(reverse ? -strength : strength) }
    private var liveOptions: Options {
        Options(offset: signed, pixels: Float(target?.scale ?? 2), overlay: 1, split: split ? 1 : 0)
    }

    init(_ gpu: Renderer, preferences: UserDefaults = .standard,
         locate: @escaping @MainActor () -> Target? = { Target.locate()?.0 },
         connected: @escaping @MainActor () -> Bool = { Target.isConnected() },
         permission: @escaping @MainActor (Bool) -> Bool = { interactive in
             CGPreflightScreenCaptureAccess() || (interactive && CGRequestScreenCaptureAccess())
         },
         makeJob: @escaping Factory = { Live($0, $1, $2) }) {
        renderer = gpu
        self.preferences = preferences
        self.locate = locate
        self.connected = connected
        self.permission = permission
        self.makeJob = makeJob
        strip = TestStrip()
        original = strip.image(strip.original)
        preview = original
        target = locate()
        split = preferences.bool(forKey: "split")
        if let saved = preferences.object(forKey: "offset") as? Double, abs(saved) <= 0.35 {
            reverse = saved < 0
            strength = abs(saved)
        }
        refresh()
    }

    func refresh() {
        do {
            preview = strip.image(try renderer.sample(strip.original, TestStrip.w, TestStrip.h,
                                                     Options(offset: signed)))
            live?.update(liveOptions)
            preferences.set(reverse ? -strength : strength, forKey: "offset")
        } catch { fail(error.localizedDescription) }
    }

    func restore() {
        suspended = false
        checkDisplay()
        if desired && !engaged { start(interactive: false) }
    }

    func checkDisplay() {
        guard !suspended else { return }
        let now = locate()
        let changed = now != target
        if changed { target = now }
        if let live, now != live.target { releaseCapture() }
        if now == nil {
            if desired && !connected() {
                desired = false
                notice = "TYPEC отключён. Коррекция выключена."
            } else if desired {
                notice = "Для продолжения выбери 2048 × 1280 без зеркалирования."
            }
        } else if changed {
            notice = ""
            if desired { start(interactive: false) }
        }
        if changed { statusChanged?() }
    }

    func toggle() {
        if engaged {
            desired = false
            releaseCapture()
            notice = ""
            return
        }
        checkDisplay()
        start(interactive: true)
    }

    private func start(interactive: Bool) {
        guard !suspended, !engaged, let target else { return }
        notice = ""
        permissionMissing = false
        guard permission(interactive) else {
            permissionMissing = true
            fail("Разреши запись экрана для OLEDTrim, затем открой приложение заново.")
            return
        }
        let job = makeJob(target, renderer, liveOptions)
        live = job
        busy = true
        statusChanged?()
        timeout = Task { [weak self, weak job] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            if let self, let job, self.live === job, !job.ready {
                self.fail("Нет первого кадра. Проверь доступ к экрану и повтори.")
            }
        }
        Task { [self, job] in
            guard self.live === job else { return }
            do {
                try await job.start { [weak self, weak job] failure in
                    guard let self, let job, self.live === job else { return }
                    if let failure { self.fail(failure); return }
                    self.timeout?.cancel()
                    self.timeout = nil
                    self.desired = true
                    self.busy = false
                    self.running = true
                    self.statusChanged?()
                }
            } catch {
                if self.live === job { self.fail(error.localizedDescription) }
            }
        }
    }

    private func fail(_ message: String) {
        if !running { desired = false }
        releaseCapture()
        notice = message
    }

    // Used on sleep and quit. A late callback cannot mutate the next session.
    func suspend() {
        suspended = true
        releaseCapture()
    }

    private func releaseCapture() {
        timeout?.cancel()
        timeout = nil
        let previous = live
        live = nil
        previous?.stop()
        busy = false
        running = false
        statusChanged?()
    }

    func reset() {
        strength = 0.14
        reverse = false
        split = false
    }
}
