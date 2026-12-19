import AppKit

@MainActor final class Session: ObservableObject {
    private let renderer: Renderer
    private let strip: TestStrip
    let original: NSImage
    @Published private(set) var preview: NSImage
    @Published private(set) var target: Target?
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var notice = ""
    @Published private(set) var permissionMissing = false
    @Published var strength = 0.14 { didSet { refresh() } }
    @Published var reverse = false { didSet { refresh() } }
    @Published var split = false { didSet { live?.update(liveOptions) } }
    var statusChanged: (() -> Void)?
    private var live: Live?
    var engaged: Bool { running || busy }
    var signed: Float { Float(reverse ? -strength : strength) }
    private var liveOptions: Options {
        Options(offset: signed, pixels: Float(target?.scale ?? 2), overlay: 1, split: split ? 1 : 0)
    }

    init(_ gpu: Renderer) {
        renderer = gpu
        strip = TestStrip()
        original = strip.image(strip.original)
        preview = original
        target = Target.locate()?.0
        if let saved = UserDefaults.standard.object(forKey: "offset") as? Double, abs(saved) <= 0.35 {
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
            UserDefaults.standard.set(reverse ? -strength : strength, forKey: "offset")
        } catch { stop(error.localizedDescription) }
    }

    func checkDisplay() {
        let now = Target.locate()?.0
        if let live, now != live.target { stop("Экран изменился. Коррекция остановлена.") }
        if target != now { target = now }
    }

    func toggle() {
        if engaged { stop(); return }
        checkDisplay()
        guard let target else { return }
        notice = ""
        permissionMissing = false
        if !CGPreflightScreenCaptureAccess() {
            guard CGRequestScreenCaptureAccess() else {
                permissionMissing = true
                notice = "Разреши запись экрана для OLEDTrim, затем открой приложение заново."
                return
            }
        }
        let job = Live(target, renderer, liveOptions)
        live = job
        busy = true
        statusChanged?()
        Task { [weak self, weak job] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if let self, let job, self.live === job, !job.ready {
                self.stop("Нет первого кадра. Проверь доступ к экрану и повтори.")
            }
        }
        Task { [self, job] in
            do {
                try await job.start { [weak self, weak job] failure in
                    guard let self, let job, self.live === job else { return }
                    if let failure { self.stop(failure); return }
                    self.busy = false
                    self.running = true
                    self.statusChanged?()
                }
            } catch {
                if self.live === job { self.stop(error.localizedDescription) }
            }
        }
    }

    func stop(_ message: String = "") {
        let previous = live
        live = nil
        previous?.stop()
        busy = false
        running = false
        notice = message
        statusChanged?()
    }

    func reset() {
        strength = 0.14
        reverse = false
        split = false
    }
}
