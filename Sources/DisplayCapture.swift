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

// One display owns its stream and its last confirmed state. Asynchronous
// events always refer to this instance, never to the current UI selection.
@MainActor final class DisplayCapture {
    let target: Target
    let key: String?
    private let store: ProfileStore
    private let recheckDisplays: () -> Void
    private let statusChanged: () -> Void
    private var live: (any CaptureJob)?
    private var startupTimeout: Task<Void, Never>?
    private(set) var running = false
    private(set) var notice = ""
    private(set) var permissionMissing = false
    private(set) var profile: DisplayProfile {
        didSet {
            if let key, profile != oldValue { store.update(profile, for: key) }
        }
    }

    init(target: Target, key: String?, profile: DisplayProfile, store: ProfileStore,
         recheckDisplays: @escaping () -> Void, statusChanged: @escaping () -> Void) {
        self.target = target
        self.key = key
        self.profile = profile
        self.store = store
        self.recheckDisplays = recheckDisplays
        self.statusChanged = statusChanged
    }

    var engaged: Bool { live != nil }
    var rowKey: String { key ?? "temporary-\(target.id)" }
    var isOn: Bool { engaged || profile.enabled }
    var options: Options {
        Options(offset: Float(profile.vertical), pixels: Float(target.scale), overlay: 1,
                split: profile.split ? 1 : 0, horizontal: Float(profile.horizontal))
    }

    func adjust(_ value: DisplayProfile) {
        profile = value
        live?.update(options)
    }

    func turnOff(message: String = "") {
        profile.enabled = false
        release()
        notice = message
        permissionMissing = false
        statusChanged()
    }

    func permissionDenied() {
        permissionMissing = true
        fail("Allow Screen Recording for OLEDTrim, then quit and reopen the app.")
    }

    func start(_ job: any CaptureJob) {
        notice = ""
        permissionMissing = false
        live = job
        scheduleStartupTimeout(for: job)
        statusChanged()
        Task { [weak self, job] in
            guard self?.live === job else { return }
            do {
                try await job.start { [weak self, weak job] failure in
                    guard let self, let job, self.live === job else { return }
                    if let failure { self.captureFailed(failure); return }
                    self.captureReady()
                }
            } catch {
                if self?.live === job { self?.captureFailed(error) }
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
        profile.enabled = true
        running = true
        statusChanged()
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
        recheckDisplays()
        guard live === job else { return }
        if reason == .unconfirmed {
            turnOff(message: error.localizedDescription)
        } else {
            fail(error.localizedDescription)
        }
    }

    private func fail(_ message: String) {
        if !running { profile.enabled = false }
        release()
        notice = message
        statusChanged()
    }

    // Retiring a connection keeps the last confirmed preference. A stop
    // already reported by macOS must win over a concurrent topology change.
    func release(displayRemoved: Bool = false) {
        startupTimeout?.cancel()
        startupTimeout = nil
        let previous = live
        live = nil
        running = false
        let reason = previous?.stop() ?? .allowResume
        if reason == .userStopped || (reason == .unconfirmed && !displayRemoved) {
            profile.enabled = false
            notice = reason == .unconfirmed ? UnconfirmedStop().localizedDescription : ""
        }
    }
}
