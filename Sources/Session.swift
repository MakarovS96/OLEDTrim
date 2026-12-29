import AppKit

// Selection only controls the editor. Each connected display has its own
// capture, options and callbacks, even while another display is selected.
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
    private let retryWait: DisplayCapture.RetryWait
    private let makeJob: Factory

    @Published private(set) var original: NSImage
    @Published private(set) var preview: NSImage
    @Published private(set) var previewError = ""
    @Published private(set) var displays: [Target] = []
    @Published var calibrationTarget: Target? {
        didSet { if calibrationTarget != nil { cancelTrial() } }
    }
    @Published private(set) var trialSeconds = 0
    private var trial: DisplayProfile?
    private var trialTimer: Task<Void, Never>?
    private var captures: [CGDirectDisplayID: DisplayCapture] = [:]
    private var selected: DisplayCapture?
    private var deniedProfiles = Set<String>()
    private var selectionNotice = ""
    private var unsupported = false
    private var suspended = true
    var statusChanged: (() -> Void)?
    var displayChanged: (() -> Void)?

    private func notify() {
        if !running { cancelTrial() }
        objectWillChange.send()
        statusChanged?()
    }

    // MARK: - Display rows

    private func capture(for screen: Target) -> DisplayCapture? {
        guard let item = captures[screen.id], item.target == screen else { return nil }
        return item
    }

    var activeCount: Int { captures.values.filter(\.engaged).count }
    var runningCount: Int { captures.values.filter(\.running).count }
    private func showsRightHalf(_ item: DisplayCapture) -> Bool {
        item === selected ? profile.split : item.profile.split
    }

    var capturesInSplitView: Bool {
        captures.values.contains { $0.running && showsRightHalf($0) }
    }
    var waitingProfiles: [(key: String, name: String)] {
        store.enabledKeys.compactMap { key in
            guard !captures.values.contains(where: { $0.key == key }),
                  let saved = store.profile(for: key) else { return nil }
            return (key, displayTitle(saved.name, key: key))
        }
    }

    func displayTitle(_ screen: Target) -> String {
        guard let item = capture(for: screen) else { return screen.name }
        return displayTitle(screen.name, key: item.rowKey)
    }

    // Keep same-name monitors distinguishable across a port swap, including
    // when one of them is waiting to resume in the disconnected list.
    private func displayTitle(_ name: String, key: String) -> String {
        let visible = captures.values.filter { $0.target.name == name }.map(\.rowKey)
        let enabled = store.enabledKeys.filter { store.profile(for: $0)?.name == name }
        let keys = Set(visible + enabled).sorted()
        guard keys.count > 1, let index = keys.firstIndex(of: key) else { return name }
        return "\(name) (\(index + 1))"
    }

    func isRunning(_ screen: Target) -> Bool { capture(for: screen)?.running == true }
    func isOn(_ screen: Target) -> Bool { capture(for: screen)?.isOn == true }
    func canToggle(_ screen: Target) -> Bool { !suspended && capture(for: screen) != nil }
    func permissionMissing(for screen: Target) -> Bool { capture(for: screen)?.permissionMissing == true }

    var canRetry: Bool {
        guard let selected else { return false }
        return !suspended && selected.profile.enabled && !selected.engaged && !selected.retrying
    }

    func stateTitle(_ screen: Target) -> String {
        guard let item = capture(for: screen) else { return "Unavailable" }
        if item.running { return showsRightHalf(item) ? "Right half" : "On" }
        if item.engaged { return "Starting…" }
        if item.retrying { return "Retrying…" }
        if item.permissionMissing { return "Permission needed" }
        if item.profile.enabled { return "Paused" }
        return item.notice.isEmpty ? "Off" : "Check settings"
    }

    // MARK: - Selected display and settings

    private var profile: DisplayProfile { trial ?? selected?.profile ?? store.current ?? DisplayProfile(name: "") }
    var target: Target? { selected?.target }
    var displayConnected: Bool { selected != nil || unsupported }
    var temporaryDisplay: Bool { selected != nil && selected?.key == nil }
    var selectedDisplayID: CGDirectDisplayID? { target?.id }
    var selectedDisplayName: String? { target?.name ?? store.current?.name }
    var notice: String { selected?.notice ?? selectionNotice }
    var permissionMissing: Bool { selected?.permissionMissing == true }
    var busy: Bool { engaged && !running }
    var running: Bool { selected?.running == true }
    var engaged: Bool { selected?.engaged == true }
    var paused: Bool { profile.enabled && !engaged }
    var waitingForDisplay: Bool { paused && !displayConnected }
    var isOn: Bool { engaged || (profile.enabled && displayConnected) }
    var canToggle: Bool { isOn || (!suspended && target != nil) }
    var message: String {
        if !notice.isEmpty { return notice }
        if unsupported { return "Use an extended display with mirroring and rotation off." }
        return previewError
    }

    init(_ gpu: Renderer, preferences: UserDefaults = .standard,
         available: @escaping @MainActor () -> [Target] = { Target.available() },
         connected: @escaping @MainActor (String) -> Bool = { Target.isConnected($0) },
         permission: @escaping @MainActor (Bool) -> Bool = { interactive in
             CGPreflightScreenCaptureAccess() || (interactive && CGRequestScreenCaptureAccess())
         },
         retryWait: @escaping DisplayCapture.RetryWait = { seconds in
             try await Task.sleep(for: .seconds(seconds), clock: .suspending)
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
        self.retryWait = retryWait
        self.makeJob = makeJob
        store = ProfileStore(preferences)
        let sample = TestStrip()
        strip = sample
        let image = sample.image(sample.original)
        original = image
        preview = image
        checkDisplay()
        if previewRevision == 0 { refreshPreview() }
    }

    var preset: PanelPreset { profile.preset }
    var adaptive: Bool {
        get { profile.adaptive == true }
        set { adjust { $0.adaptive = newValue ? true : nil } }
    }
    var trims: ChannelTrims {
        get { profile.trims ?? ChannelTrims() }
        set {
            adjust {
                $0.preset = .custom
                $0.trims = newValue == ChannelTrims() ? nil : newValue
            }
        }
    }
    var verticalShift: Double {
        get { profile.vertical }
        set {
            adjust {
                $0.preset = .custom
                $0.vertical = DisplayProfile.limited(newValue)
                if $0.vertical != 0 { $0.reverse = $0.vertical < 0 }
            }
        }
    }
    var horizontalShift: Double {
        get { profile.horizontal }
        set {
            adjust {
                $0.preset = .custom
                $0.horizontal = DisplayProfile.limited(newValue)
            }
        }
    }
    var strength: Double {
        get { abs(verticalShift) }
        set { verticalShift = reverse ? -abs(newValue) : abs(newValue) }
    }
    var reverse: Bool {
        get { profile.reverse }
        set {
            adjust {
                $0.preset = .custom
                $0.reverse = newValue
                $0.vertical = newValue ? -abs($0.vertical) : abs($0.vertical)
            }
        }
    }
    var split: Bool {
        get { profile.split }
        set { adjust { $0.split = newValue } }
    }

    private func adjust(_ edit: (inout DisplayProfile) -> Void) {
        guard let selected else { return }
        if calibrationTarget != nil { calibrationTarget = nil }
        var value = profile
        let scale = selected.target.scale
        let oldPreview = value.options(scale: scale)
        edit(&value)
        if trial != nil {
            trial = value
            selected.previewAdjustment(value)
        } else {
            selected.adjust(value)
        }
        // Split view only affects the live overlay, never the sample image.
        if value.options(scale: scale) != oldPreview { refreshPreview() }
        notify()
    }

    // Only Keep commits the draft. Closing the settings window, changing
    // displays or losing capture cannot leave a temporary filter saved.
    func tryOtherMode() {
        guard running, trial == nil, calibrationTarget == nil else { return }
        trial = profile
        trialSeconds = 15
        adaptive.toggle()
        trialTimer = Task { [weak self] in
            let deadline = DispatchTime.now().uptimeMS + 15_000
            for seconds in (0..<15).reversed() {
                let nextTick = deadline - UInt64(seconds) * 1_000
                let now = DispatchTime.now().uptimeMS
                if nextTick > now {
                    do { try await Task.sleep(for: .milliseconds(nextTick - now), clock: .suspending) } catch { return }
                }
                guard let self, !Task.isCancelled, self.trial != nil else { return }
                if seconds == 0 { self.cancelTrial() }
                else { self.trialSeconds = seconds }
            }
        }
    }

    func cancelTrial() {
        guard trial != nil else { return }
        endTrial()
        selected?.previewAdjustment(nil)
        refreshPreview()
        statusChanged?()
    }

    private func endTrial() {
        trialTimer?.cancel()
        trialTimer = nil
        trial = nil
        trialSeconds = 0
    }

    func keepTrial() {
        guard let trial, running, let selected else { return }
        selected.adjust(trial)
        endTrial()
        statusChanged?()
    }

    func setPreset(_ preset: PanelPreset) { adjust { $0.use(preset) } }

    func applyCalibration(horizontal: Double, vertical: Double) {
        guard let current = target else { return }
        checkDisplay()
        guard target == current else { return }
        guard horizontal != horizontalShift || vertical != verticalShift else { return }
        adjust {
            $0.preset = .custom
            $0.horizontal = DisplayProfile.limited(horizontal)
            $0.vertical = DisplayProfile.limited(vertical)
            $0.reverse = vertical < 0
        }
    }

    func reset() {
        guard let target else { return }
        adjust {
            let enabled = $0.enabled
            $0 = .initial(for: target)
            $0.enabled = enabled
        }
    }

    // MARK: - Previews

    // Wizard candidates never change the active filter or preferences.
    func calibrationPreview(horizontal: Double, vertical: Double) async -> NSImage? {
        guard let display = target, !Task.isCancelled else { return nil }
        if horizontal == 0 && vertical == 0 && trims == ChannelTrims() { return original }
        let sample = strip
        var candidate = profile
        candidate.horizontal = DisplayProfile.limited(horizontal)
        candidate.vertical = DisplayProfile.limited(vertical)
        let options = candidate.options(scale: display.scale)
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
        let options = profile.options(scale: target?.scale ?? 2)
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

    // MARK: - Connections and selection

    func selectDisplay(_ id: CGDirectDisplayID) {
        checkDisplay()
        guard let item = captures[id], selected !== item else { return }
        store.select(item.key)
        choose(item)
        notify()
    }

    private func choose(_ item: DisplayCapture?) {
        guard selected !== item else { return }
        cancelTrial()
        selected = item
        calibrationTarget = nil
        if item != nil {
            selectionNotice = ""
            unsupported = false
        }
        refreshPreview()
        if item != nil { displayChanged?() }
    }

    func checkDisplay() {
        let list = available()
        let changed = list != displays
        if changed { reconcile(list) }
        // A connected display in an unsupported mode and a disconnected
        // display can both be absent from the list of eligible targets.
        let unavailable = selected == nil && (store.selected.map(connected) ?? false)
        if changed || unsupported != unavailable {
            unsupported = unavailable
            notify()
        }
    }

    private func reconcile(_ list: [Target]) {
        var conflicts = Set<String>()
        var keys = Set<String>()
        for screen in list {
            guard let key = screen.profileKey else { continue }
            if !keys.insert(key).inserted || screen.identityConflict { conflicts.insert(key) }
        }
        let legacy = list.filter(\.isLegacyPanel)
        if legacy.count > 1 || legacy.first?.legacyConflict == true || legacy.first?.identityConflict == true {
            conflicts.insert(ProfileStore.unclaimed)
        }

        // Retire removed or changed connections before resolving replacements.
        // This consumes any pending system stop before loading the saved state.
        var next: [CGDirectDisplayID: DisplayCapture] = [:]
        var temporary: [CGDirectDisplayID: DisplayProfile] = [:]
        for item in captures.values {
            let old = item.target
            let replacement = list.first { $0.id == old.id }
            let becameAmbiguous = item.key.map(conflicts.contains) ?? false
            let claimLegacy = old.isLegacyPanel && store.hasUnclaimedProfile &&
                !conflicts.contains(ProfileStore.unclaimed) && item.key != nil
            if replacement == old && !becameAmbiguous && !claimLegacy {
                next[old.id] = item
                continue
            }
            // A hub can reassign the old ID to another monitor in the same update.
            let removed: Bool
            if let key = item.key {
                removed = replacement?.profileKey != key && !conflicts.contains(key)
                    && (keys.contains(key) || !connected(key))
            } else {
                removed = replacement == nil
            }
            item.release(displayInterrupted: removed)
            if let key = item.key, item.permissionMissing { deniedProfiles.insert(key) }
            if item.key == nil, let replacement, old.matchesTemporaryDisplay(replacement) {
                temporary[old.id] = item.profile
            }
        }

        for key in conflicts {
            store.disable(key)
            if store.selected == key {
                store.select(nil)
                selectionNotice = "Multiple displays match this profile. Choose a display manually."
            }
        }

        var added: [DisplayCapture] = []
        for screen in list where next[screen.id] == nil {
            let prior = temporary[screen.id]
            let key = screen.profileKey.flatMap { conflicts.contains($0) || prior != nil ? nil : $0 }
            let profile = key.map {
                store.register(screen, key: $0, migrateLegacy: !conflicts.contains(ProfileStore.unclaimed))
            } ?? prior ?? .initial(for: screen)
            let item = DisplayCapture(target: screen, key: key, profile: profile, store: store,
                                      retryWait: retryWait,
                                      resume: { [weak self] in self?.start($0, interactive: false) },
                                      recheckDisplays: { [weak self] in self?.checkDisplay() },
                                      statusChanged: { [weak self] in self?.notify() })
            if let key, deniedProfiles.remove(key) != nil { item.markPermissionMissing() }
            next[screen.id] = item
            added.append(item)
        }
        displays = list
        captures = next
        restoreSelection()

        // Resume returning monitors independently of the editor selection.
        if !suspended {
            for item in added where item.profile.enabled { start(item, interactive: false) }
        }
    }

    private func restoreSelection() {
        if let key = store.selected {
            choose(captures.values.first { $0.key == key })
        } else if temporaryDisplay, let old = target, let item = captures[old.id],
                  item.key == nil, old.matchesTemporaryDisplay(item.target) {
            choose(item)
        } else if !store.requireSelection, captures.count == 1, let only = captures.values.first, let key = only.key {
            store.select(key)
            choose(only)
        } else {
            choose(nil)
        }
    }

    // MARK: - Capture controls

    func restore() {
        checkDisplay()
        suspended = false
        for item in captures.values where item.canRestore {
            start(item, interactive: false)
        }
        notify()
    }

    func suspend(forSleep: Bool = false) {
        cancelTrial()
        suspended = true
        // A terminal frame can precede the sleep notification while the
        // monitor is still online. Reconcile its changing mode on wake.
        if !forSleep { checkDisplay() }
        for item in captures.values { item.release(displayInterrupted: forSleep) }
        notify()
    }

    func toggle() {
        if let target { toggle(target) }
        else if unsupported { cancelResume() }
    }

    func toggle(_ screen: Target) {
        guard let item = capture(for: screen) else { return }
        if item.isOn {
            item.turnOff()
            return
        }
        checkDisplay()
        guard capture(for: screen) === item else { return }
        start(item, interactive: true)
    }

    func retry() {
        guard let selected, canRetry else { return }
        checkDisplay()
        guard selected === self.selected, canRetry else { return }
        start(selected, interactive: true)
    }

    private func start(_ item: DisplayCapture, interactive: Bool) {
        guard captures[item.target.id] === item, !suspended, !item.engaged else { return }
        let allowed = permission(interactive)
        guard captures[item.target.id] === item, !suspended, !item.engaged else { return }
        guard allowed else { item.permissionDenied(); return }
        item.start(makeJob(item.target, renderer, item.options), interactive: interactive)
    }

    func cancelResume() {
        if let selected, selected.profile.enabled { selected.turnOff() }
        else if let key = store.selected { cancelResume(for: key) }
    }

    func cancelResume(for key: String) {
        if let item = captures.values.first(where: { $0.key == key }) {
            item.turnOff()
        } else {
            store.disable(key)
            notify()
        }
    }
}
