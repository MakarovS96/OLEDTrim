import AppKit

@MainActor protocol CaptureJob: AnyObject {
    var target: Target { get }
    var ready: Bool { get }
    var needsStartupTimeout: Bool { get }
    func start(_ callback: @escaping @MainActor (Error?) -> Void) async throws
    func update(_ value: Options)
    func stop() -> StopDisposition
}

extension CaptureJob {
    var needsStartupTimeout: Bool { !ready }
}

extension Live: CaptureJob {}

// A user preference and a live capture are different things. In particular,
// shutting down the app releases the capture but leaves the preference alone.
@MainActor final class Session: ObservableObject {
    typealias Factory = @MainActor (Target, Renderer, Options) -> any CaptureJob
    typealias PreviewSample = @Sendable (Renderer, [UInt8], Options) throws -> [UInt8]

    private enum CapturePhase { case idle, starting, running }

    private enum DisplaySelection: Equatable {
        case disconnected
        case unsupported
        case ambiguous(String)
        case saved(Target)
        case temporary(Target)

        var target: Target? {
            switch self {
            case .saved(let display), .temporary(let display): return display
            case .disconnected, .unsupported, .ambiguous: return nil
            }
        }
    }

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
    @Published private var selection: DisplaySelection = .disconnected
    @Published var calibrationTarget: Target?
    @Published private var capturePhase: CapturePhase = .idle
    @Published private(set) var notice = ""
    @Published private(set) var permissionMissing = false
    @Published private var profile: DisplayProfile
    @Published private var suspended = true
    private var live: (any CaptureJob)?
    private var startupTimeout: Task<Void, Never>?
    var statusChanged: (() -> Void)?
    var displayChanged: (() -> Void)?

    // MARK: - Selected display and settings

    var target: Target? { selection.target }
    var displayConnected: Bool { target != nil || selection == .unsupported }
    var temporaryDisplay: Bool {
        if case .temporary = selection { return true }
        return false
    }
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
    private var enabledPreference: Bool {
        get { profile.enabled }
        set { profile.enabled = newValue; store.update(profile) }
    }
    var busy: Bool { capturePhase == .starting }
    var running: Bool { capturePhase == .running }
    var engaged: Bool { capturePhase != .idle }
    var paused: Bool { enabledPreference && !engaged }
    var waitingForDisplay: Bool { paused && !displayConnected }
    var isOn: Bool { engaged || (enabledPreference && displayConnected) }
    var canToggle: Bool { isOn || (!suspended && target != nil) }
    var message: String {
        if !notice.isEmpty { return notice }
        if selection == .unsupported {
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
        let enabled = enabledPreference
        profile = target.map(DisplayProfile.initial) ?? DisplayProfile(name: profile.name)
        profile.enabled = enabled
        saveSettings()
    }

    // MARK: - Previews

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

    // MARK: - Display selection

    func selectDisplay(_ id: CGDirectDisplayID) {
        reconcile(available(), selectedID: id)
    }

    func checkDisplay() {
        reconcile(available(), selectedID: nil)
    }

    private func reconcile(_ list: [Target], selectedID: CGDirectDisplayID?) {
        if displays != list { displays = list }
        guard let next = resolveDisplay(in: list, selectedID: selectedID), next != selection else { return }

        // Stop before switching profiles. A pending Stop Sharing belongs to
        // the outgoing display, even if the incoming display is already here.
        if let live {
            releaseCapture(displayRemoved: lostConnection(to: live.target, in: list, next: next))
        }
        let previous = selection
        calibrationTarget = nil
        selection = next
        notice = ""
        permissionMissing = false
        applyProfile(for: next, replacing: previous)
        refreshPreview()
        if enabledPreference && target != nil { start(interactive: false) }
        if target != nil && previous.target != target { displayChanged?() }
        statusChanged?()
    }

    // A stale menu click must not deselect the current display. Only a
    // missing explicit ID returns nil; disconnection is a real transition.
    private func resolveDisplay(in list: [Target], selectedID: CGDirectDisplayID?) -> DisplaySelection? {
        if let id = selectedID {
            guard let display = list.first(where: { $0.id == id }) else { return nil }
            guard let key = display.profileKey, !display.identityConflict,
                  list.filter({ $0.profileKey == key }).count == 1 else { return .temporary(display) }
            return .saved(display)
        }

        if case .temporary(let current) = selection {
            guard let display = list.first(where: current.matchesTemporaryDisplay) else { return .disconnected }
            return .temporary(display)
        }

        if let key = store.selected {
            let legacy = key == ProfileStore.unclaimed
            let matches = list.filter { legacy ? $0.isLegacyPanel : $0.profileKey == key }
            guard let display = matches.first else { return connected(key) ? .unsupported : .disconnected }
            guard matches.count == 1, !display.identityConflict, !(legacy && display.legacyConflict)
            else { return .ambiguous(key) }
            return .saved(display)
        }

        // A conflict stays visible until the user chooses a display.
        if store.requireSelection { return selection }
        guard list.count == 1, let display = list.first, display.profileKey != nil,
              !display.identityConflict else { return .disconnected }
        return .saved(display)
    }

    private func lostConnection(to old: Target, in list: [Target], next: DisplaySelection) -> Bool {
        if case .ambiguous = next { return false }
        if list.contains(where: { $0.id == old.id }) { return false }
        // A port change can remove and reconnect the same panel in one update.
        if let replacement = next.target, replacement.profileKey == old.profileKey { return true }
        guard let key = old.profileKey else { return true }
        return !connected(key)
    }

    private func applyProfile(for next: DisplaySelection, replacing previous: DisplaySelection) {
        switch next {
        case .saved(let display):
            profile = store.select(display)
        case .temporary(let display):
            if case .temporary(let prior) = previous, prior.matchesTemporaryDisplay(display) { return }
            store.requireManualSelection(conflicting: display.profileKey)
            profile = .initial(for: display)
        case .ambiguous(let key):
            store.requireManualSelection(conflicting: key)
            profile = DisplayProfile(name: "")
            notice = "Multiple displays match this profile. Choose a display manually."
        case .disconnected, .unsupported:
            if case .temporary = previous { profile = DisplayProfile(name: "") }
        }
    }

    // MARK: - Capture lifecycle

    func restore() {
        suspended = false
        checkDisplay()
        if enabledPreference && !engaged { start(interactive: false) }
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
        guard enabledPreference else { return }
        turnOff()
    }

    private func turnOff(message: String = "") {
        enabledPreference = false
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
        capturePhase = .starting
        statusChanged?()
        scheduleStartupTimeout(for: job)
        Task { [self, job] in
            guard self.live === job else { return }
            do {
                try await job.start { [weak self, weak job] failure in
                    guard let self, let job, self.live === job else { return }
                    if let failure { self.captureFailed(failure); return }
                    self.captureReady()
                }
            } catch {
                if self.live === job { self.captureFailed(error) }
            }
        }
    }

    private func scheduleStartupTimeout(for job: any CaptureJob) {
        startupTimeout = Task { [weak self, weak job] in
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
            guard let self, let job, self.live === job, job.needsStartupTimeout else { return }
            self.captureFailed(Failure("No frame received. Check Screen Recording access and try again."))
        }
    }

    private func captureReady() {
        startupTimeout?.cancel()
        startupTimeout = nil
        enabledPreference = true
        capturePhase = .running
        statusChanged?()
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
        if !running { enabledPreference = false }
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
        startupTimeout?.cancel()
        startupTimeout = nil
        let previous = live
        live = nil
        // A stop frame or delegate error can precede sleep or a mode change
        // while its main-actor callback is still pending. Honor that stop now.
        let reason = previous?.stop() ?? .allowResume
        // A terminal frame alone is ambiguous unless the display disappeared.
        // An explicit system stop always wins, even during a port change.
        let preventsResume = reason == .userStopped || (reason == .unconfirmed && !displayRemoved)
        if enabledPreference && preventsResume {
            enabledPreference = false
            notice = reason == .unconfirmed ? UnconfirmedStop().localizedDescription : ""
        }
        capturePhase = .idle
        statusChanged?()
    }

}
