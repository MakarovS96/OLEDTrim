import AppKit
import ScreenCaptureKit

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

extension DisplayProfile {
    // All previews and live streams must use the same sampling parameters.
    func options(scale: CGFloat, live: Bool = false) -> Options {
        let rgb = trims ?? ChannelTrims()
        return Options(offset: Float(vertical), pixels: Float(scale), overlay: live ? 1 : 0,
                       split: live && split ? 1 : 0, horizontal: Float(horizontal),
                       adaptive: adaptive == true ? 1 : 0,
                       red: SIMD2(rgb.red), green: SIMD2(rgb.green), blue: SIMD2(rgb.blue))
    }
}

// One display owns its stream and its last confirmed state. Asynchronous
// events always refer to this instance, never to the current UI selection.
@MainActor final class DisplayCapture {
    typealias RetryWait = @MainActor (UInt64) async throws -> Void
    let target: Target
    let key: String?
    private let store: ProfileStore
    private let recheckDisplays: () -> Void
    private let statusChanged: () -> Void
    private let retryWait: RetryWait
    private let resume: (DisplayCapture) -> Void
    private var live: (any CaptureJob)?
    private var startupTimeout: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var retryCount = 0
    private(set) var running = false
    private(set) var notice = ""
    private(set) var permissionMissing = false
    private(set) var profile: DisplayProfile {
        didSet {
            if let key, profile != oldValue { store.update(profile, for: key) }
        }
    }

    init(target: Target, key: String?, profile: DisplayProfile, store: ProfileStore,
         retryWait: @escaping RetryWait, resume: @escaping (DisplayCapture) -> Void,
         recheckDisplays: @escaping () -> Void, statusChanged: @escaping () -> Void) {
        self.target = target
        self.key = key
        self.profile = profile
        self.store = store
        self.retryWait = retryWait
        self.resume = resume
        self.recheckDisplays = recheckDisplays
        self.statusChanged = statusChanged
    }

    var engaged: Bool { live != nil }
    var retrying: Bool { retryTask != nil }
    // Repeated wake notifications cannot bypass the delay or reset an exhausted budget.
    var canRestore: Bool { profile.enabled && !engaged && retryCount == 0 }
    var rowKey: String { key ?? "temporary-\(target.id)" }
    var isOn: Bool { engaged || profile.enabled }
    var options: Options { profile.options(scale: target.scale, live: true) }

    func previewAdjustment(_ draft: DisplayProfile?) {
        live?.update((draft ?? profile).options(scale: target.scale, live: true))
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
        release()
        markPermissionMissing()
        statusChanged()
    }

    func markPermissionMissing() {
        permissionMissing = true
        profile.enabled = false
        notice = "Allow Screen Recording for OLEDTrim, then quit and reopen the app."
    }

    func start(_ job: any CaptureJob, interactive: Bool) {
        if interactive { retryCount = 0 }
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
            do { try await Task.sleep(for: .seconds(8), clock: .suspending) } catch { return }
            guard let self, let job, self.live === job, job.needsStartupTimeout else { return }
            self.captureFailed(CaptureStartupError.firstFrameTimeout)
        }
    }

    private func captureReady() {
        startupTimeout?.cancel()
        startupTimeout = nil
        retryCount = 0
        profile.enabled = true
        running = true
        statusChanged()
    }

    private func captureFailed(_ error: Error) {
        let reason = StopDisposition(error)
        let failure = error as NSError
        let code = failure.domain == SCStreamError.errorDomain ? SCStreamError.Code(rawValue: failure.code) : nil
        if reason == .userStopped {
            // The system's Stop Sharing command has the same intent as OFF.
            turnOff()
            return
        }
        if reason == .permissionDenied {
            // Don't let a concurrent reconnect carry this permission denial
            // over to a fresh stream with a stale authorization check.
            permissionDenied()
            return
        }
        // A disconnect can reach the stream before the screen notification,
        // including during an automatic restart. Never fail a replacement job.
        guard let job = live else { return }
        recheckDisplays()
        guard live === job else { return }
        let transient = error is CaptureStartupError || code == .noDisplayList || code == .noCaptureSource ||
            code == .failedToStart || code == .failedApplicationConnectionInterrupted
        if reason == .unconfirmed {
            turnOff(message: error.localizedDescription)
        } else if !running, profile.enabled, transient {
            retryStartup(error)
        } else {
            fail(error.localizedDescription)
        }
    }

    private func retryStartup(_ error: Error) {
        let delays: [UInt64] = [1, 2, 4]
        let attempt = retryCount
        release()
        // stop() can reveal a pending system stop, which takes precedence.
        guard profile.enabled else { statusChanged(); return }
        retryCount = attempt + 1
        guard attempt < delays.count else {
            notice = error.localizedDescription
            statusChanged()
            return
        }
        notice = "Waiting for the display to become available…"
        retryTask = Task { [weak self, retryWait] in
            do { try await retryWait(delays[attempt]) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.recheckDisplays()
            guard !Task.isCancelled, self.profile.enabled else { return }
            self.retryTask = nil
            self.resume(self)
        }
        statusChanged()
    }

    private func fail(_ message: String) {
        if !running { profile.enabled = false }
        release()
        notice = message
        statusChanged()
    }

    // Sleep and unplug explain a pending terminal frame. An explicit
    // Stop Sharing request still wins over either interruption.
    func release(displayInterrupted: Bool = false) {
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        startupTimeout?.cancel()
        startupTimeout = nil
        let previous = live
        live = nil
        running = false
        let reason = previous?.stop() ?? .allowResume
        // The stream delegate can record denial before its main-queue callback.
        if reason == .permissionDenied {
            markPermissionMissing()
        } else if reason == .userStopped || (reason == .unconfirmed && !displayInterrupted) {
            profile.enabled = false
            notice = reason == .unconfirmed ? UnconfirmedStop().localizedDescription : ""
        }
    }
}
