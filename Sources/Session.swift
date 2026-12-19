import AppKit

@MainActor protocol CaptureJob: AnyObject {
    var target: Target { get }
    var ready: Bool { get }
    func start(_ callback: @escaping @MainActor (Error?) -> Void) async throws
    func update(_ value: Options)
    func stop() -> StopDisposition
}

extension Live: CaptureJob {}

// A user preference and a live capture are different things. In particular,
// shutting down the app releases the capture but leaves the preference alone.
@MainActor final class Session: ObservableObject {
    typealias Factory = @MainActor (Target, Renderer, Options) -> any CaptureJob
    typealias PreviewSample = @Sendable (Renderer, [UInt8], Options) throws -> [UInt8]
    private let renderer: Renderer
    private let strip: TestStrip
    private let previewSample: PreviewSample
    private let previewQueue = DispatchQueue(label: "OLEDTrim.preview", qos: .userInitiated)
    private var previewRevision: UInt64 = 0
    private(set) var previewBusy = false
    private let preferences: UserDefaults
    private let locate: @MainActor () -> Target?
    private let connected: @MainActor () -> Bool
    private let permission: @MainActor (Bool) -> Bool
    private let makeJob: Factory
    let original: NSImage
    @Published private(set) var preview: NSImage
    @Published private(set) var previewError = ""
    @Published private(set) var target: Target?
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var notice = ""
    @Published private(set) var permissionMissing = false
    @Published var strength: Double { didSet { refresh() } }
    @Published var reverse: Bool { didSet { refresh() } }
    @Published var split = false {
        didSet {
            preferences.set(split, forKey: "split")
            live?.update(liveOptions)
            statusChanged?()
        }
    }
    var statusChanged: (() -> Void)?
    private var live: (any CaptureJob)?
    @Published private var suspended = false
    private var timeout: Task<Void, Never>?
    @Published private var desired: Bool {
        didSet { preferences.set(desired, forKey: "enabled") }
    }
    var engaged: Bool { running || busy }
    var paused: Bool { desired && !engaged }
    var isOn: Bool { engaged || desired }
    var canToggle: Bool { isOn || (!suspended && target != nil) }
    var message: String { notice.isEmpty ? previewError : notice }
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
         previewSample: @escaping PreviewSample = { gpu, bytes, options in
             try gpu.sample(bytes, TestStrip.w, TestStrip.h, options)
         },
         makeJob: @escaping Factory = { Live($0, $1, $2) }) {
        renderer = gpu
        self.previewSample = previewSample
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
        desired = preferences.bool(forKey: "enabled")
        let saved = preferences.object(forKey: "offset") as? Double ?? 0.14
        let offset = abs(saved) <= 0.35 ? saved : 0.14
        strength = abs(offset)
        // Older builds encoded the direction only in the sign of the offset.
        reverse = preferences.object(forKey: "reverse") as? Bool ?? (offset < 0)
        refresh()
    }

    private func refresh() {
        live?.update(liveOptions)
        preferences.set(reverse, forKey: "reverse")
        preferences.set(reverse ? -strength : strength, forKey: "offset")
        previewRevision &+= 1
        if !previewBusy { renderPreview() }
    }

    // Coalesce changes while the GPU is busy. The worker sees only the input
    // bytes and an immutable snapshot. All AppKit work stays on the main actor.
    private func renderPreview() {
        previewBusy = true
        let revision = previewRevision
        let options = Options(offset: signed)
        let input = strip.original
        previewQueue.async { [weak self, renderer, previewSample] in
            let result = Result { try previewSample(renderer, input, options) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard revision == self.previewRevision else {
                    self.renderPreview()
                    return
                }
                self.previewBusy = false
                switch result {
                case .success(let bytes):
                    self.preview = self.strip.image(bytes)
                    self.previewError = ""
                case .failure(let error):
                    self.previewError = "Образец недоступен. " + error.localizedDescription
                }
            }
        }
    }

    func restore() {
        suspended = false
        checkDisplay()
        if desired && !engaged { start(interactive: false) }
        statusChanged?()
    }

    func checkDisplay() {
        guard !suspended else { return }
        let now = locate()
        let changed = now != target
        if changed {
            target = now
            notice = ""
        }
        if let live, now != live.target { releaseCapture() }
        if now == nil {
            if desired && !connected() {
                desired = false
                notice = "TYPEC отключён. Коррекция выключена."
                statusChanged?()
            } else if desired {
                notice = "Для продолжения выбери 2048 × 1280 без зеркалирования."
            }
        } else if changed && desired {
            start(interactive: false)
        }
        if changed { statusChanged?() }
    }

    func toggle() {
        if isOn {
            turnOff()
            return
        }
        checkDisplay()
        start(interactive: true)
    }

    private func turnOff(message: String = "") {
        desired = false
        releaseCapture()
        notice = message
        permissionMissing = false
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
                    if let failure { self.captureFailed(failure); return }
                    self.timeout?.cancel()
                    self.timeout = nil
                    self.desired = true
                    self.busy = false
                    self.running = true
                    self.statusChanged?()
                }
            } catch {
                if self.live === job { self.captureFailed(error) }
            }
        }
    }

    private func captureFailed(_ error: Error) {
        switch StopDisposition(error) {
        case .unconfirmed:
            // Without a reason, we cannot rule out a user-initiated stop.
            turnOff(message: error.localizedDescription)
        case .userStopped:
            // The system's Stop Sharing command has the same intent as OFF.
            turnOff()
        case .allowResume:
            fail(error.localizedDescription)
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
        // A stop frame or delegate error can precede sleep or a mode change
        // while its main-actor callback is still pending. Honor that stop now.
        let reason = previous?.stop() ?? .allowResume
        if desired && reason != .allowResume {
            desired = false
            notice = reason == .unconfirmed ? UnconfirmedStop().localizedDescription : ""
        }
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
