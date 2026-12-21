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
    private var strip: TestStrip
    private let previewSample: PreviewSample
    private let previewQueue = DispatchQueue(label: "OLEDTrim.preview", qos: .userInitiated)
    private var previewRevision: UInt64 = 0
    private(set) var previewBusy = false
    private let store: ProfileStore
    private let available: @MainActor () -> [Target]
    private let connected: @MainActor (String) -> Bool
    private let permission: @MainActor (Bool) -> Bool
    private let makeJob: Factory
    @Published private(set) var original: NSImage
    @Published private(set) var preview: NSImage
    @Published private(set) var previewError = ""
    @Published private(set) var displays: [Target] = []
    @Published private(set) var target: Target?
    @Published private(set) var displayConnected = false
    @Published private(set) var temporaryDisplay = false
    @Published var calibrationTarget: Target?
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var notice = ""
    @Published private(set) var permissionMissing = false
    @Published private var profile: DisplayProfile
    @Published private var suspended = true
    private var live: (any CaptureJob)?
    private var timeout: Task<Void, Never>?
    var statusChanged: (() -> Void)?
    var displayChanged: (() -> Void)?

    var selectedDisplayID: CGDirectDisplayID? { target?.id }
    var selectedDisplayName: String? { target?.name ?? (store.selected == nil ? nil : profile.name) }
    var preset: PanelPreset { profile.preset }
    var verticalShift: Double {
        get { profile.vertical }
        set {
            profile.vertical = DisplayProfile.limited(newValue)
            if profile.vertical != 0 { profile.reverse = profile.vertical < 0 }
            didAdjust()
        }
    }
    var horizontalShift: Double {
        get { profile.horizontal }
        set { profile.horizontal = DisplayProfile.limited(newValue); didAdjust() }
    }
    var strength: Double {
        get { abs(verticalShift) }
        set { verticalShift = reverse ? -abs(newValue) : abs(newValue) }
    }
    var reverse: Bool {
        get { profile.reverse }
        set {
            profile.reverse = newValue
            verticalShift = newValue ? -strength : strength
        }
    }
    var split: Bool {
        get { profile.split }
        set {
            profile.split = newValue
            store.update(profile)
            live?.update(liveOptions)
            statusChanged?()
        }
    }
    private var desired: Bool {
        get { profile.enabled }
        set { profile.enabled = newValue; store.update(profile) }
    }
    var engaged: Bool { running || busy }
    var paused: Bool { desired && !engaged }
    var waitingForDisplay: Bool { paused && !displayConnected }
    var isOn: Bool { engaged || (desired && displayConnected) }
    var canToggle: Bool { isOn || (!suspended && target != nil) }
    var message: String {
        if !notice.isEmpty { return notice }
        if target == nil && displayConnected {
            return "Use an extended display with mirroring and rotation off."
        }
        return previewError
    }
    private var liveOptions: Options {
        Options(offset: Float(verticalShift), pixels: Float(target?.scale ?? 2), overlay: 1,
                split: split ? 1 : 0, horizontal: Float(horizontalShift))
    }

    init(_ gpu: Renderer, preferences: UserDefaults = .standard,
         available: @escaping @MainActor () -> [Target] = { Target.available() },
         connected: @escaping @MainActor (String) -> Bool = { Target.isConnected($0) },
         permission: @escaping @MainActor (Bool) -> Bool = { interactive in
             CGPreflightScreenCaptureAccess() || (interactive && CGRequestScreenCaptureAccess())
         },
         previewSample: @escaping PreviewSample = { gpu, bytes, options in
             try gpu.sample(bytes, Int(TestStrip.size.width * CGFloat(options.pixels)),
                            Int(TestStrip.size.height * CGFloat(options.pixels)), options)
         },
         makeJob: @escaping Factory = { Live($0, $1, $2) }) {
        renderer = gpu
        self.previewSample = previewSample
        self.available = available
        self.connected = connected
        self.permission = permission
        self.makeJob = makeJob
        let profiles = ProfileStore(preferences)
        store = profiles
        profile = profiles.current ?? DisplayProfile(name: "")
        let sample = TestStrip()
        strip = sample
        let image = sample.image(sample.original)
        original = image
        preview = image
        checkDisplay()
        if previewRevision == 0 { refreshPreview() }
    }

    func setPreset(_ preset: PanelPreset) {
        profile.use(preset)
        saveSettings()
    }

    func applyCalibration(horizontal: Double, vertical: Double) {
        guard let current = target else { return }
        checkDisplay()
        guard target == current else { return }
        profile.horizontal = DisplayProfile.limited(horizontal)
        profile.vertical = DisplayProfile.limited(vertical)
        profile.reverse = vertical < 0
        didAdjust()
    }

    private func didAdjust() {
        profile.preset = .custom
        saveSettings()
    }

    private func saveSettings() {
        store.update(profile)
        live?.update(liveOptions)
        refreshPreview()
        statusChanged?()
    }

    func reset() {
        let enabled = desired
        profile = target.map(DisplayProfile.initial) ?? DisplayProfile(name: profile.name)
        profile.enabled = enabled
        saveSettings()
    }

    // Wizard candidates never change the active filter or preferences.
    func calibrationPreview(horizontal: Double, vertical: Double) async -> NSImage? {
        guard let display = target, !Task.isCancelled else { return nil }
        if horizontal == 0 && vertical == 0 { return original }
        let sample = strip
        let options = Options(offset: Float(DisplayProfile.limited(vertical)), pixels: Float(display.scale),
                              horizontal: Float(DisplayProfile.limited(horizontal)))
        let bytes: [UInt8]? = await withCheckedContinuation { continuation in
            previewQueue.async { [renderer, previewSample] in
                continuation.resume(returning: try? previewSample(renderer, sample.original, options))
            }
        }
        guard !Task.isCancelled, display == target, let bytes else { return nil }
        return sample.image(bytes)
    }

    private func refreshPreview() {
        let scale = target?.scale ?? 2
        if strip.pixelWidth != Int(TestStrip.size.width * scale) {
            strip = TestStrip(scale: scale)
            original = strip.image(strip.original)
            preview = original
        }
        previewRevision &+= 1
        if !previewBusy { renderPreview() }
    }

    // Coalesce changes while the GPU is busy. The worker sees only the input
    // bytes and an immutable snapshot. All AppKit work stays on the main actor.
    private func renderPreview() {
        previewBusy = true
        let revision = previewRevision
        let options = Options(offset: Float(verticalShift), pixels: Float(target?.scale ?? 2),
                              horizontal: Float(horizontalShift))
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
                    self.previewError = "Preview unavailable. " + error.localizedDescription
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

    func selectDisplay(_ id: CGDirectDisplayID) {
        reconcile(available(), selectedID: id)
    }

    func checkDisplay() {
        reconcile(available(), selectedID: nil)
    }

    // Resolve the stored identity against the current list every time. The
    // selected display may disappear while an unrelated display stays online.
    private func reconcile(_ list: [Target], selectedID: CGDirectDisplayID?) {
        if displays != list { displays = list }
        let key = store.selected
        var now: Target?
        var temporary = false
        var needsChoice = false
        if let id = selectedID {
            guard let selected = list.first(where: { $0.id == id }) else { return }
            now = selected
            temporary = selected.profileKey == nil || selected.identityConflict ||
                list.filter { $0.profileKey == selected.profileKey }.count != 1
        } else if temporaryDisplay, let target {
            now = list.first { $0.id == target.id && $0.profileKey == target.profileKey && $0.name == target.name }
            temporary = now != nil
        } else if let key {
            let matches = list.filter { key == ProfileStore.unclaimed ? $0.isLegacyPanel : $0.profileKey == key }
            needsChoice = matches.count > 1 || matches.contains {
                $0.identityConflict || (key == ProfileStore.unclaimed && $0.legacyConflict)
            }
            if !needsChoice { now = matches.first }
        } else if !store.requireSelection, list.count == 1, list[0].profileKey != nil, !list[0].identityConflict {
            now = list[0]
        }
        let present = now != nil || (!needsChoice && (key.map { connected($0) } ?? false))
        guard target != now || displayConnected != present || needsChoice || temporary != temporaryDisplay else { return }

        // Release before switching the store: a pending system Stop Sharing
        // must be applied to the outgoing profile, never the incoming one.
        if let live {
            let samePanelMoved = now != nil && now?.profileKey == live.target.profileKey
            let oldStillVisible = list.contains { $0.id == live.target.id }
            let removed = !needsChoice && !oldStillVisible &&
                (samePanelMoved || !(live.target.profileKey.map { connected($0) } ?? false))
            releaseCapture(displayRemoved: removed)
        }
        let prior = target
        let wasTemporary = temporaryDisplay
        calibrationTarget = nil
        target = now
        displayConnected = present
        temporaryDisplay = temporary
        notice = ""
        permissionMissing = false
        if needsChoice {
            store.requireManualSelection(conflicting: key)
            profile = DisplayProfile(name: "")
            notice = "Multiple displays match this profile. Choose a display manually."
        } else if temporary {
            if !wasTemporary || prior?.id != now?.id {
                store.requireManualSelection(conflicting: now?.profileKey)
                if let now { profile = .initial(for: now) }
            }
        } else if let now {
            profile = store.select(now)
        } else if wasTemporary {
            profile = DisplayProfile(name: "")
        }
        refreshPreview()
        if desired && now != nil { start(interactive: false) }
        if now != nil && prior != now { displayChanged?() }
        statusChanged?()
    }

    func toggle() {
        guard canToggle else { return }
        if isOn {
            turnOff()
            return
        }
        checkDisplay()
        start(interactive: true)
    }

    func cancelResume() {
        guard desired else { return }
        turnOff()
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
            fail("Allow Screen Recording for OLEDTrim, then quit and reopen the app.")
            return
        }
        let job = makeJob(target, renderer, liveOptions)
        live = job
        busy = true
        statusChanged?()
        timeout = Task { [weak self, weak job] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            if let self, let job, self.live === job, !job.ready {
                self.captureFailed(Failure("No frame received. Check Screen Recording access and try again."))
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
        let reason = StopDisposition(error)
        if reason == .userStopped {
            // The system's Stop Sharing command has the same intent as OFF.
            turnOff()
            return
        }
        // A disconnect can reach the stream before the screen notification,
        // including during an automatic restart. Never fail a replacement job.
        guard let job = live else { return }
        checkDisplay()
        guard live === job else { return }
        if reason == .unconfirmed {
            turnOff(message: error.localizedDescription)
        } else {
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
        // Sleep or quit may reach us before the screen-change notification.
        // Resolve a pending terminal frame against the current display first.
        checkDisplay()
        releaseCapture()
    }

    private func releaseCapture(displayRemoved: Bool = false) {
        timeout?.cancel()
        timeout = nil
        let previous = live
        live = nil
        // A stop frame or delegate error can precede sleep or a mode change
        // while its main-actor callback is still pending. Honor that stop now.
        let reason = previous?.stop() ?? .allowResume
        // A terminal frame alone is ambiguous unless the display disappeared.
        // An explicit system stop always wins, even during a port change.
        if desired && (reason == .userStopped || (reason == .unconfirmed && !displayRemoved)) {
            desired = false
            notice = reason == .unconfirmed ? UnconfirmedStop().localizedDescription : ""
        }
        busy = false
        running = false
        statusChanged?()
    }

}
