import ScreenCaptureKit
import CoreMedia
import QuartzCore
import Metal

// Move sparse work by at most 1/16 of a refresh after two long scans
// in the last eight. An idle gap discards the previous burst.
struct AdaptiveSubmission {
    private var history: UInt8 = 0
    private var lastUS: UInt64?

    mutating func record(durationUS: Double, at us: UInt64) {
        if let lastUS, us < lastUS || us - lastUS > 100_000 { history = 0 }
        lastUS = us
        history = (history << 1) | (durationUS > 200 ? 1 : 0)
    }

    func wake(arrival: DispatchTime, refresh: Int, required: DispatchTime?) -> DispatchTime? {
        let us = arrival.uptimeNanoseconds / 1_000
        guard let lastUS, us >= lastUS, us - lastUS <= 100_000,
              history.nonzeroBitCount >= 2 else { return nil }
        // At most 1/16 of a display period. Do not wait if already late.
        let cap = min(500, 62_500 / max(24, refresh))
        let delay = min(cap, history.nonzeroBitCount * 125)
        let wake = arrival + .microseconds(delay)
        if let required, required <= wake { return nil }
        return wake
    }
}

// Only a sustained stream gets a short coalescing window. A fresh scan
// advances all motion timers, so it can also release the preceding hold.
// Never extend an isolated text edit (50 ms), startup or a video deadline.
struct MotionCadence {
    private let gaps: ClosedRange<Int>
    private let tolerance: Int
    private let maxCaptureWaitUS: Int
    private var last: UInt64?
    private var interval: Int?
    private var consecutive = 0
    private var regular = false
    private var gapsUS = SIMD4<Int>(repeating: 0)

    init(refresh: Int = 120) {
        // Allow one short display tick and slower content (down to 24 fps).
        // Captures can skip refreshes. Estimate cadence from observed gaps.
        let period = 1_000_000.0 / Double(max(24, refresh))
        gaps = max(1, Int(period * 0.75))...(42 * 1_000)
        tolerance = min(4_000, max(1_000, Int(period / 2)))
        // Reserve at most one eighth of a refresh for an incoming frame.
        maxCaptureWaitUS = min(1_000, 125_000 / max(24, refresh))
    }

    mutating func capture(at nowUS: UInt64) {
        defer { last = nowUS }
        guard let last, nowUS > last, nowUS - last <= UInt64(gaps.upperBound),
              gaps.contains(Int(nowUS - last)) else {
            interval = nil
            consecutive = 0
            regular = false
            return
        }
        let gap = Int(nowUS - last)
        gapsUS = SIMD4(gapsUS.y, gapsUS.z, gapsUS.w, gap)
        regular = interval.map { abs(gap - $0) <= tolerance } ?? false
        consecutive = min(4, consecutive + 1)
        interval = gap
    }

    // A continuous stream can have uneven gaps, e.g. 8, 25, 16, 17 ms.
    // A moving stream alone is not enough to defer a release.
    func isMoving(at us: UInt64) -> Bool {
        guard let last, us >= last else { return false }
        return (regular || consecutive >= 4) && us - last <= UInt64(gaps.upperBound)
    }

    // If the next expected capture would miss a pending verification,
    // include that verification in this fresh scan instead of waking twice.
    func reaches(_ deadline: DispatchTime, from now: DispatchTime) -> Bool {
        guard let interval else { return true }
        return now + .microseconds(interval) >= deadline
    }

    enum ReleaseAction { case scanNow, reuse, advanceWake }

    // Never wait for a fallback beyond the release or displace an earlier check.
    func releaseAction(arrival: DispatchTime, due: DispatchTime, wake: DispatchTime?) -> ReleaseAction {
        guard let wake, wake >= due, due > arrival,
              due <= arrival + .microseconds(maxCaptureWaitUS),
              isMoving(at: arrival.uptimeUS) else { return .scanNow }
        return wake == due ? .reuse : .advanceWake
    }

    func canMerge(releaseUS: Int) -> Bool {
        guard let interval, releaseUS > 0, releaseUS < MotionMask.isolatedTextUS else { return false }
        if regular && abs(releaseUS - interval) <= tolerance { return true }

        // Around a refresh boundary, one short gap can be followed by a long
        // one. Require two independent pairs to agree before using their mean.
        guard consecutive == 4 else { return false }
        let first = gapsUS.x + gapsUS.y
        let second = gapsUS.z + gapsUS.w
        guard abs(first - second) <= tolerance else { return false }
        let meanUS = (first + second + 2) / 4
        return abs(releaseUS - meanUS) <= tolerance
    }

    // Bound the fallback by half a display tick, 4 ms and the last hold.
    // Another capture can always trigger an immediate scan.
    func lateWindowUS(releaseUS: Int, lastReleaseUS: Int) -> Int {
        guard lastReleaseUS > releaseUS, canMerge(releaseUS: releaseUS) else { return 0 }
        return min(tolerance, lastReleaseUS - releaseUS)
    }
}

// Only an intermediate timer can borrow time. Further captures and timer
// releases cannot extend the deadline. A final release verifies immediately.
struct MotionVerification {
    private(set) var deadline: DispatchTime?

    mutating func postpone(at now: DispatchTime, moving: Bool, moreReleases: Bool) -> Bool {
        guard moving, moreReleases else { return false }
        if let deadline { return now < deadline }
        deadline = now + .milliseconds(80)
        return true
    }

    func wake(by next: DispatchTime?) -> DispatchTime? {
        guard let deadline else { return next }
        return min(next ?? deadline, deadline)
    }
}

// Confined to the feed queue. Only the current deadline can start a paint,
// including when an event was already queued before a deadline changed.
final class SettleTimer {
    private let source: DispatchSourceTimer
    private let fire: (DispatchTime) -> Void
    private(set) var deadline: DispatchTime?
    #if LIVE_COMPARISON
    private(set) var id = 0
    private var control: AsyncSettleControl?
    #endif

    init(queue: DispatchQueue, fire: @escaping (DispatchTime) -> Void) {
        self.fire = fire
        source = DispatchSource.makeTimerSource(queue: queue)
        source.setEventHandler { [weak self] in self?.wake() }
        source.activate()
        #if LIVE_COMPARISON
        if !ProbeTiming.useSource {
            control = AsyncSettleControl(queue: queue) { [weak self] in self?.wake() }
        }
        #endif
    }

    deinit { source.cancel() }

    func schedule(_ next: DispatchTime?) {
        guard deadline != next else { return }
        #if LIVE_COMPARISON
        if deadline != nil { ProbeTiming.shared.timer(id, next == nil ? "cancel" : "move", next) }
        #endif
        deadline = next
        #if LIVE_COMPARISON
        if let control {
            id = control.schedule(next)
            return
        }
        if let next {
            id = ProbeTiming.shared.newTimerID()
            ProbeTiming.shared.timer(id, "arm", next)
        }
        #endif
        source.schedule(deadline: next ?? .distantFuture, repeating: .never)
    }

    private func wake() {
        #if LIVE_COMPARISON
        ProbeTiming.shared.timer(id, "callback", deadline)
        #endif
        guard let due = deadline else {
            #if LIVE_COMPARISON
            ProbeTiming.shared.timer(id, "empty", nil)
            #endif
            return
        }
        deadline = nil
        guard DispatchTime.now() >= due else {
            #if LIVE_COMPARISON
            ProbeTiming.shared.timer(id, "early", due)
            #endif
            schedule(due)
            return
        }
        fire(due)
    }
}

// The stream calls into a serial queue. Hold one source for changing the slider
// on a static desktop. One command may run while the newest frame waits.
final class Feed: NSObject, SCStreamOutput, SCStreamDelegate {
    let work = DispatchQueue(label: "OLEDTrim.frames", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let renderer: Renderer
    private let canvas: TileCanvas
    private let target: Target
    private let frameEvent: (Error?) -> Void
    private let streamStopped: (Error) -> Void

    // Each GPU pass can outlive the feed. Hold only its own source until the
    // last command finishes, even when a newer sample replaces the latest image.
    private struct Input {
        let frame: CVPixelBuffer
        let cache: CaptureTextures
        let holder: CVMetalTexture
        let texture: MTLTexture
        init(_ frame: CVPixelBuffer, _ cache: CaptureTextures) throws {
            self.frame = frame
            self.cache = cache
            (holder, texture) = try cache.wrap(frame)
        }
    }

    // Each damage report is relative to the previous capture. Keep the
    // newest image, but accumulate all changes since the last scan.
    private struct LatestFrame {
        var buffer: CVPixelBuffer?
        var mapped: Input?
        private(set) var dirtyRects: [CGRect]?
        private(set) var isFresh = false

        mutating func replace(with frame: CVPixelBuffer, changes: [CGRect]?) {
            buffer = frame
            mapped = nil
            dirtyRects = isFresh ? DamageMap.merging(dirtyRects, changes) : changes
            isFresh = true
        }

        // Preserve an outstanding video scan, but retain the actual last image
        // in case the compositor omitted a region from its change report.
        mutating func refreshSource(_ frame: CVPixelBuffer) {
            buffer = frame
            mapped = nil
        }

        mutating func markScanned() {
            dirtyRects = nil
            isFresh = false
        }
    }

    // Accessed only on work.
    private var latest = LatestFrame()
    private var placements: [Placement] = []
    private(set) var isDrawing = false
    #if LIVE_COMPARISON
    private var pendingArrival: UInt64?
    private var frameDisplay: UInt64 = 0
    private var pendingDisplay: UInt64 = 0
    private var scanArrival: UInt64?
    private var pendingTrigger: String?
    private var passID = 0
    private var scanTrigger = ""
    private var scanMode = ""
    private var timing = ProbeTiming.Submission()
    #endif
    private var submission = AdaptiveSubmission()
    #if LIVE_COMPARISON
    private let adaptiveScheduling = TimerExperiment.active == .adaptive
    private let adaptSubmission = TimerExperiment.active == .adaptive || ProbeTiming.adaptiveSubmit
    #else
    private let adaptiveScheduling = true
    private let adaptSubmission = true
    #endif
    private var releaseDue: DispatchTime?
    private enum PendingDraw { case capture, required }
    private var pendingDraw: PendingDraw?
    private var textures: CaptureTextures?
    private var tiles: TileRenderer?
    private var videoWindow: VideoScanWindow?
    private var captureCadence = CaptureCadence()
    private var cadence: MotionCadence
    private var verification = MotionVerification()
    private lazy var settle = SettleTimer(queue: work) { [weak self] due in self?.settleFired(due) }
    private var nextSettle: DispatchTime? { settle.deadline }
    private var needsVerification = false
    // A completed partial scan with no motion leaves the overlay intact.
    // Keep the verified input across such reports until the quiet check.
    private var reference: CVPixelBuffer?
    private var justPublished = false
    private var checkAfter: DispatchTime?
    private var verificationScheduled = false
    private var options: Options
    private var nextEdit = DispatchTime.now()
    private var pendingEdit: Options?
    private var confirmed = false
    private var confirmAfter: DispatchTime?
    private var stopped = false  // Frames may stop before the delegate supplies a reason.

    // Shared under stopLock by the delegate, frame queue and main actor.
    // Never wait on the frame queue during main-thread teardown.
    private enum Lifetime { case active, retired, replacing, finished }
    private let stopLock = NSLock()
    private var lifetime: Lifetime = .active
    private var disposition: StopDisposition = .allowResume

    init(_ renderer: Renderer, _ surface: CALayer, _ target: Target, _ options: Options,
         streamStopped: ((Error) -> Void)? = nil,
         event: @escaping (Error?) -> Void) {
        self.renderer = renderer
        canvas = TileCanvas(surface, scale: target.scale)
        cadence = MotionCadence(refresh: target.refresh)
        self.target = target
        self.options = options
        self.frameEvent = event
        self.streamStopped = streamStopped ?? { event($0) }
    }

    // MARK: - Settings

    func update(_ value: Options) {
        work.async { [self] in
            guard !stopped, canDraw else { return }
            if pendingEdit != nil {
                pendingEdit = value
                return
            }
            guard value != options else { return }
            if DispatchTime.now() >= nextEdit {
                applyEdit(value)
                return
            }
            // Keep one trailing edit during a drag, even on a static desktop.
            pendingEdit = value
            work.asyncAfter(deadline: nextEdit) { [weak self] in
                guard let self, let latest = self.pendingEdit else { return }
                self.pendingEdit = nil
                self.applyEdit(latest)
            }
        }
    }

    private func applyEdit(_ value: Options) {
        guard !stopped, canDraw, value != options else { return }
        options = value
        #if LIVE_COMPARISON
        if pendingTrigger == nil { pendingTrigger = "settings" }
        #endif
        // Only settings changes are paced. Capture and motion timers run as usual.
        nextEdit = .now() + .milliseconds(33)
        paint()
    }

    // MARK: - Capture lifetime

    // Retirement is permanent. Keep listening for Stop Sharing while the
    // panel is hidden, but discard all input and presentation state.
    @MainActor func retire() {
        guard retireCapture() else { return }
        // The stream delegate stays alive while hidden. Release its tile
        // surfaces now, even if the user stays in Mission Control.
        canvas.clear()
    }

    private func retireCapture() -> Bool {
        let changed = stopLock.withLock {
            guard lifetime == .active else { return false }
            lifetime = .retired
            return true
        }
        if changed { work.async { self.discardFrames() } }
        return changed
    }

    private var canDraw: Bool {
        stopLock.withLock { lifetime == .active }
    }

    func beginReplacement() -> Bool {
        stopLock.withLock {
            guard lifetime == .retired, disposition == .allowResume else { return false }
            lifetime = .replacing
            return true
        }
    }

    // A system stop during stopCapture() wins over an automatic restart.
    func finishReplacement() -> Bool {
        stopLock.withLock {
            guard lifetime == .replacing, disposition == .allowResume else { return false }
            lifetime = .finished
            return true
        }
    }

    @discardableResult
    func end() -> StopDisposition {
        let result = stopLock.withLock {
            lifetime = .finished
            return disposition
        }
        work.async { self.releaseFrames() }
        return result
    }

    private func releaseFrames() {
        stopped = true
        discardFrames()
    }

    private func discardFrames() {
        dispatchPrecondition(condition: .onQueue(work))
        latest = LatestFrame()
        placements = []
        textures = nil
        tiles = nil
        pendingEdit = nil
        videoWindow = nil
        captureCadence = CaptureCadence()
        submission = AdaptiveSubmission()
        releaseDue = nil
        settle.schedule(nil)
        justPublished = false
        cadence = MotionCadence(refresh: target.refresh)
        verification = MotionVerification()
        cancelVerification()
        pendingDraw = nil
    }

    private func failFrame(_ error: Error) {
        guard canDraw else { return }
        releaseFrames()
        frameEvent(error)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stoppedWithError(error)
    }

    // A terminal frame can arrive before the delegate supplies the reason,
    // including userStopped. Don't leave the old overlay up indefinitely if
    // ScreenCaptureKit never sends the delegate callback.
    func stoppedFrame() {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped else { return }
        let unexpected = stopLock.withLock {
            guard lifetime == .active || lifetime == .retired else { return false }
            disposition = .unconfirmed
            return true
        }
        releaseFrames()
        guard unexpected else { return }
        work.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            self?.stoppedWithError(UnconfirmedStop())
        }
    }

    func stoppedWithError(_ error: Error) {
        let reason = StopDisposition(error)
        let report = stopLock.withLock {
            guard lifetime != .finished else { return false }
            disposition = reason
            lifetime = .finished
            return true
        }
        guard report else { return }
        work.async { [weak self] in self?.releaseFrames() }
        streamStopped(error)
    }

    // MARK: - Incoming frames

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopped, type == .screen, sample.isValid,
              let entries = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let code = entries.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: code) else { return }
        switch status {
        case .idle:
            return
        case .stopped:
            return stoppedFrame()
        case .started, .complete:
            if let frame = sample.imageBuffer {
                let changes = status == .complete && options.hasCorrection
                    ? DamageMap.rectangles(entries.first?[.dirtyRects]) : nil
                #if LIVE_COMPARISON
                frameDisplay = ProbeTiming.frameTime(entries.first?[.displayTime])
                #endif
                return receive(frame, dirtyRects: changes)
            }
            // A start notification can arrive before the first image.
            if status == .started { return }
        default:
            break
        }
        failFrame(Failure("macOS paused screen capture."))
    }

    func receive(_ frame: CVPixelBuffer, dirtyRects: [CGRect]? = nil,
                 submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped, canDraw else { return }
        guard CVPixelBufferGetWidth(frame) == target.width, CVPixelBufferGetHeight(frame) == target.height,
              CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA else {
            return failFrame(Failure("The captured display size or pixel format changed."))
        }
        let arrival = DispatchTime.now()
        captureCadence.arrived(at: arrival.uptimeUS)
        #if LIVE_COMPARISON
        ProbeTiming.shared.count("captures.received")
        #endif
        let previous = latest.buffer
        // Small unchanged reports need no immediate draw. Do not postpone
        // pending damage or the deadline for the last video frame.
        if confirmed, !isDrawing, options.hasCorrection,
           let damage = tiles?.damage, let previous, let dirtyRects,
           damage.canCompare(dirtyRects),
           !damage.needsFullScan(at: DispatchTime.now().uptimeUS),
           Self.matches(previous, frame, in: dirtyRects) {
            if !needsVerification && nextSettle == nil && !latest.isFresh {
                reference = previous
            }
            justPublished = false
            latest.refreshSource(frame)
            needsVerification = true
            if nextSettle == nil && !latest.isFresh { scheduleVerification() }
            #if LIVE_COMPARISON
            ProbeTiming.shared.count("captures.unchanged")
            ProbeTiming.shared.video("unchanged", arrival: arrival.uptimeNanoseconds,
                                     display: frameDisplay, target: nextSettle)
            #endif
            return
        }
        #if LIVE_COMPARISON
        let replaced = pendingArrival
        pendingArrival = arrival.uptimeNanoseconds
        pendingDisplay = frameDisplay
        pendingTrigger = latest.isFresh ? "coalesced" : "capture"
        if latest.isFresh { ProbeTiming.shared.count("captures.replaced") }
        #endif
        // A reported area can be too large for the quick duplicate check
        // yet still contain no changes (for example, our own excluded layer).
        let stable = dirtyRects != nil && !latest.isFresh && !isDrawing &&
            nextSettle == nil && options.hasCorrection
        // Never substitute a partially checked frame for a lost baseline.
        // A motion hold, in-flight work or a gap breaks the chain.
        let baseline = needsVerification ? reference : previous
        cancelVerification()
        if stable { reference = baseline }
        let pendingCapture = latest.isFresh
        latest.replace(with: frame, changes: dirtyRects)
        if let deadline = videoDeadline(changes: dirtyRects, previous: previous, current: frame) {
            #if LIVE_COMPARISON
            pendingTrigger = "video"
            #endif
            // Wake even if playback stops on this frame.
            settle.schedule(deadline)
            #if LIVE_COMPARISON
            ProbeTiming.shared.count("captures.deferred")
            ProbeTiming.shared.video("defer", arrival: pendingArrival, replaced: replaced,
                                     display: frameDisplay, target: nextSettle, periodUS: captureCadence.periodUS)
            #endif
            return
        }
        // The queued frame keeps all intervening damage. The existing timer
        // also handles a pause, even if no further capture ever arrives.
        if shouldWaitForRelease(arrival: arrival) {
            #if LIVE_COMPARISON
            pendingTrigger = "joined"
            ProbeTiming.shared.count("settle.earlyCaptures")
            ProbeTiming.shared.video("join", arrival: pendingArrival, replaced: replaced,
                                     display: frameDisplay, target: nextSettle)
            #endif
            return
        }
        // One delay at most per batch. A new capture, visible damage,
        // video, or a closer deadline always takes priority.
        if adaptSubmission, confirmed, !isDrawing, options.hasCorrection,
           !pendingCapture, videoWindow == nil, cadence.isMoving(at: arrival.uptimeUS),
           let changes = latest.dirtyRects, let tiles,
           let wake = submission.wake(arrival: arrival, refresh: target.refresh,
                                      required: verification.wake(by: releaseDue)),
           nextSettle.map({ wake < $0 }) ?? true,
           tiles.canWaitForRelease(changes, at: wake.uptimeUS),
           tiles.isSparseChange(changes), wake > .now() {
            settle.schedule(wake)
            #if LIVE_COMPARISON
            pendingTrigger = "adaptive"
            ProbeTiming.shared.count("adaptive.deferred")
            ProbeTiming.shared.video("adaptive", arrival: pendingArrival, display: frameDisplay, target: wake)
            #endif
            return
        }
        // Map while the preceding GPU command is running. At zero shift
        // retain only the raw frame so an idle slider edit can resume.
        #if LIVE_COMPARISON
        if ProbeTiming.traceVideo {
            let reason = isDrawing ? "busy" : (videoWindow == nil ? "direct" : "scan")
            ProbeTiming.shared.video(reason, arrival: pendingArrival, replaced: replaced,
                                     display: frameDisplay, target: nextSettle, periodUS: captureCadence.periodUS)
        }
        #endif
        do {
            if options.hasCorrection { latest.mapped = try map(frame) }
        } catch {
            return failFrame(error)
        }
        if isDrawing {
            // An edit or an expired timer must still force an immediate paint.
            if pendingDraw == nil { pendingDraw = .capture }
            return
        }
        paint(submit: submit)
    }

    private func cancelVerification() {
        needsVerification = false
        reference = nil
        checkAfter = nil
    }

    // Only use a separate wake-up if there is no motion deadline to reuse.
    // Never keep a captured buffer in a delayed closure.
    private func scheduleVerification() {
        // A burst without a reliable baseline can only be verified by
        // Metal. Let the next capture absorb the work during active editing.
        checkAfter = .now() + .milliseconds(reference == nil ? 750 : 80)
        if !verificationScheduled { waitForVerification() }
    }

    private func waitForVerification() {
        guard let deadline = checkAfter else { return }
        verificationScheduled = true
        work.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            self.verificationScheduled = false
            guard let due = self.checkAfter else { return }
            if due > .now() { return self.waitForVerification() }
            self.checkAfter = nil
            guard self.canDraw, !self.stopped, self.options.hasCorrection,
                  self.needsVerification, self.nextSettle == nil, let frame = self.latest.buffer else { return }
            // This timer can expire while a layer transaction is completing.
            // The next scan must own the coverage buffer exclusively.
            if self.isDrawing {
                self.scheduleVerification()
                return
            }
            let original = self.reference
            self.reference = nil
            if let original, let tiles = self.tiles {
                if Self.matchesVisible(original, frame, tiles: tiles) {
                    self.needsVerification = false
                    #if LIVE_COMPARISON
                    ProbeTiming.shared.count("checks.identical")
                    #endif
                    return
                }
            }
            self.latest.replace(with: frame, changes: nil)
            #if LIVE_COMPARISON
            pendingTrigger = original == nil ? "fallback.noReference" : "fallback.changed"
            ProbeTiming.shared.count("checks.fallback")
            #endif
            self.paint()
        }
    }

    private func shouldWaitForRelease(arrival: DispatchTime) -> Bool {
        guard confirmed, !isDrawing, options.hasCorrection,
              let due = releaseDue, nextSettle != nil else { return false }
        let action = cadence.releaseAction(arrival: arrival, due: due, wake: nextSettle)
        guard action != .scanNow, let tiles, let changes = latest.dirtyRects,
              tiles.canWaitForRelease(changes, at: due.uptimeUS) else { return false }
        // Recheck after inspecting damage. The renderer subtracts whole
        // microseconds, so it may already be able to expire the hold.
        guard TileRenderer.needsTimeToRelease(at: .now(), due: due) else { return false }
        if action == .advanceWake {
            // Only the comparison host can promote a later wake. Normal
            // captures may join an exact deadline or scan immediately.
            #if LIVE_COMPARISON
            guard ProbeTiming.advanceWake else { return false }
            if let check = verification.deadline, cadence.reaches(check, from: due) { return false }
            settle.schedule(due)
            ProbeTiming.shared.count("settle.advanced")
            #else
            return false
            #endif
        }
        return true
    }

    private func videoDeadline(changes: [CGRect]?, previous: CVPixelBuffer?,
                               current: CVPixelBuffer) -> DispatchTime? {
        guard !isDrawing, let videoWindow, let changes, let tiles else { return nil }
        let now = DispatchTime.now()
        let required = verification.wake(by: releaseDue)
        guard !tiles.damage.needsFullScan(at: now.uptimeUS),
              let deadline = videoWindow.deferredUntil(at: now, nextRelease: required,
                                                       periodUS: captureCadence.periodUS) else { return nil }
        if adaptiveScheduling && videoWindow.acceptsUncertainFrame(at: now, nextRelease: required,
                                                                  periodUS: captureCadence.periodUS) {
            #if LIVE_COMPARISON
            ProbeTiming.shared.count("video51.accepted")
            ProbeTiming.shared.video("accept", arrival: pendingArrival, display: pendingDisplay,
                                     target: deadline, periodUS: captureCadence.periodUS)
            #endif
            return nil
        }
        let safe = tiles.canBatchVideo(changes) { rect in
            guard let previous else { return false }
            return Self.matches(previous, current, in: [rect])
        }
        return safe ? deadline : nil
    }

    // Callers supply bounded, validated damage. Lock each BGRA image once
    // for the entire list. The two surfaces may have different row strides.
    static func matches(_ old: CVPixelBuffer, _ new: CVPixelBuffer, in rects: [CGRect]) -> Bool {
        guard old !== new, CVPixelBufferLockBaseAddress(old, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(old, .readOnly) }
        guard CVPixelBufferLockBaseAddress(new, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(new, .readOnly) }
        guard let a = CVPixelBufferGetBaseAddress(old), let b = CVPixelBufferGetBaseAddress(new) else { return false }
        let strideA = CVPixelBufferGetBytesPerRow(old), strideB = CVPixelBufferGetBytesPerRow(new)
        for rect in rects {
            let pixels = rect.integral
            let x = Int(pixels.minX) * 4, bytes = Int(pixels.width) * 4
            for y in Int(pixels.minY)..<Int(pixels.maxY) {
                if memcmp(a + y * strideA + x, b + y * strideB + x, bytes) != 0 { return false }
            }
        }
        return true
    }

    static func matchesVisible(_ old: CVPixelBuffer, _ new: CVPixelBuffer, tiles: TileRenderer) -> Bool {
        #if LIVE_COMPARISON
        let geometry = ProbeTiming.threadTime()
        #endif
        let strideA = CVPixelBufferGetBytesPerRow(old), strideB = CVPixelBufferGetBytesPerRow(new)
        let bands = tiles.comparisonBands(oldStride: strideA, newStride: strideB)
        #if LIVE_COMPARISON
        ProbeTiming.shared.threadCost("geometry", since: geometry)
        #endif
        if bands.isEmpty { return true }
        #if LIVE_COMPARISON
        let start = DispatchTime.now().uptimeNanoseconds
        var compared = 0
        defer { ProbeTiming.shared.comparison(bytes: compared, since: start) }
        #endif
        return withPixels(old, new) { a, b in
            for band in bands {
                var left = a + band.oldOffset, right = b + band.newOffset
                for _ in 0..<band.rows {
                    #if LIVE_COMPARISON
                    compared += band.bytes * 2
                    #endif
                    if memcmp(left, right, band.bytes) != 0 { return false }
                    left += strideA
                    right += strideB
                }
            }
            return true
        }
    }

    private static func withPixels(_ old: CVPixelBuffer, _ new: CVPixelBuffer,
                                   compare: (UnsafeRawPointer, UnsafeRawPointer) -> Bool) -> Bool {
        #if LIVE_COMPARISON
        let start = ProbeTiming.threadTime()
        #endif
        guard old !== new, CVPixelBufferLockBaseAddress(old, .readOnly) == kCVReturnSuccess else { return false }
        guard CVPixelBufferLockBaseAddress(new, .readOnly) == kCVReturnSuccess else {
            CVPixelBufferUnlockBaseAddress(old, .readOnly)
            return false
        }
        #if LIVE_COMPARISON
        let locked = ProbeTiming.threadTime()
        #endif
        var same = false
        if let a = CVPixelBufferGetBaseAddress(old), let b = CVPixelBufferGetBaseAddress(new) {
            same = compare(a, b)
        }
        #if LIVE_COMPARISON
        let read = ProbeTiming.threadTime()
        #endif
        CVPixelBufferUnlockBaseAddress(new, .readOnly)
        CVPixelBufferUnlockBaseAddress(old, .readOnly)
        #if LIVE_COMPARISON
        ProbeTiming.shared.threadCost("unlock", since: read)
        ProbeTiming.shared.threadCost("read", since: locked, until: read)
        ProbeTiming.shared.threadCost("lock", since: start, until: locked)
        #endif
        return same
    }

    private func map(_ frame: CVPixelBuffer) throws -> Input {
        let cache = try textures ?? CaptureTextures(renderer.device)
        textures = cache
        return try Input(frame, cache)
    }

    // MARK: - Scan and presentation

    private func settleFired(_ due: DispatchTime) {
        #if LIVE_COMPARISON
        let id = settle.id
        let before = passID
        let busy = isDrawing
        defer {
            let pass = passID == before ? 0 : passID
            ProbeTiming.shared.timer(id, busy ? "busy" : "paint", due, pass: pass)
        }
        #endif
        guard !stopped, canDraw else { return }
        #if LIVE_COMPARISON
        if pendingTrigger == nil { pendingTrigger = confirmed ? "settle" : "startup" }
        ProbeTiming.shared.video("wake", arrival: pendingArrival, target: due)
        #endif
        paint(wake: due)
    }

    private var skipsEmptyReleases: Bool {
        #if LIVE_COMPARISON
        adaptiveScheduling || TimerExperiment.active == .skip || TimerExperiment.active == .skipEarly
        #else
        true
        #endif
    }

    private func paint(wake: DispatchTime? = nil, submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped, let frame = latest.buffer, canDraw else { return }
        guard !isDrawing else {
            pendingDraw = .required
            return
        }
        pendingDraw = nil
        let wasVideo = videoWindow != nil
        let originalDue = releaseDue
        videoWindow = nil
        let now = DispatchTime.now()
        #if LIVE_COMPARISON
        timing = ProbeTiming.Submission()
        timing.arrival = pendingArrival
        timing.display = pendingArrival == nil ? 0 : pendingDisplay
        timing.deadline = releaseDue?.uptimeNanoseconds
        let nextSettle = wake ?? self.nextSettle
        timing.wake = nextSettle?.uptimeNanoseconds
        ProbeTiming.shared.video("paint", arrival: pendingArrival, target: nextSettle)
        if latest.isFresh, let due = releaseDue, let wake = nextSettle, wake > due, now >= due {
            ProbeTiming.shared.count("settle.joined")
        }
        #endif
        releaseDue = nil
        settle.schedule(nil)
        if confirmAfter == nil { confirmAfter = now + .milliseconds(Int(MotionMask.holdMS)) }
        let canConfirm = confirmAfter.map { now >= $0 } ?? false
        #if LIVE_COMPARISON
        scanArrival = pendingArrival
        pendingArrival = nil
        #endif
        guard options.hasCorrection else { return bypass(canConfirm: canConfirm) }
        do {
            let input = try latest.mapped ?? map(frame)
            latest.mapped = input
            let grid = try tiles ?? TileRenderer(renderer, width: target.width, height: target.height)
            tiles = grid
            #if LIVE_COMPARISON
            if let scanArrival { ProbeTiming.shared.record("arrivalToScan", since: scanArrival) }
            #endif
            let us = now.uptimeUS
            let fresh = latest.isFresh
            let moving = confirmed && cadence.isMoving(at: us) && !grid.mostlyVideo
            let pending = verification.deadline
            let due = pending.map { limit in
                !moving || now >= limit || (fresh && cadence.reaches(limit, from: now))
            } ?? false
            let check = !fresh && (needsVerification || pending != nil)
            let postpone = check && !due && !grid.damage.needsFullScan(at: us)
                && verification.postpone(at: now, moving: moving, moreReleases: grid.hasLaterRelease(at: us))
            let verify = (check && !postpone) || (fresh && due)
            var regions = latest.dirtyRects
            if verify {
                // nil and invalid damage must still force a complete scan.
                let visible = grid.visibleRegions()
                regions = fresh ? regions.map { $0.isEmpty ? [] : $0 + visible } : visible
            }
            let repeatOnly = !fresh && (regions?.isEmpty ?? true)
            if skipsEmptyReleases, confirmed, repeatOnly, !verify, !wasVideo,
               let wake, let release = originalDue, now >= release,
               let skipped = grid.skipEmptyRelease(frame, options: options, at: us) {
                let next = release + .microseconds(skipped.advanceUS)
                releaseDue = next
                settle.schedule(verification.wake(by: next))
                justPublished = false
                needsVerification = false
                reference = nil
                latest.markScanned()
                #if LIVE_COMPARISON
                pendingTrigger = nil
                ProbeTiming.shared.skipped(release, wake: wake, start: now, next: next, blocks: skipped.blocks)
                #endif
                return
            }
            #if LIVE_COMPARISON
            let predict = TimerExperiment.active == .shadow && confirmed && repeatOnly
                && !verify && wake != nil && !wasVideo
            let predictedEmpty = predict ? grid.predictEmpty(frame, options: options, at: us) : nil
            #endif
            let cmd = try grid.scan(input.texture, options, repeated: repeatOnly,
                                    dirtyRects: regions, verifying: verify, nowUS: us)
            // Small duplicates never reach this path. When a layer update
            // triggers a fresh sparse capture, reuse its command and coverage.
            var comparison: Input?
            if justPublished, fresh, !verify, grid.damage.sparse, let reference,
               reference !== frame, let old = try? map(reference) {
                try grid.compareVisible(in: cmd, from: old.texture, to: input.texture)
                comparison = old
                #if LIVE_COMPARISON
                ProbeTiming.shared.count("checks.attached")
                #endif
            }
            justPublished = false
            #if LIVE_COMPARISON
            timing.scanned = repeatOnly ? 0 : grid.damage.markedBlocks
            passID = ProbeTiming.shared.beginPass()
            scanTrigger = pendingTrigger ?? "redraw"
            pendingTrigger = nil
            scanMode = repeatOnly ? "timers" : grid.damage.scanReason
            if postpone { ProbeTiming.shared.count("checks.postponed") }
            if verify {
                scanMode = "verify." + scanMode
                ProbeTiming.shared.count("checks.merged")
            }
            ProbeTiming.shared.record("prepareScan", since: now.uptimeNanoseconds)
            #endif
            // A targeted verification completes the check. Its own small
            // damage list must not schedule another verification.
            if fresh { cadence.capture(at: us) }
            if verify || (fresh && !grid.damage.partial) { verification = MotionVerification() }
            needsVerification = fresh && grid.damage.partial && !verify
            if !needsVerification { reference = nil }
            latest.markScanned()
            isDrawing = true
            let measureSparse = adaptSubmission && fresh && !verify && grid.damage.sparse
            onCompletion(of: cmd, phase: "gpuScan", measureSparse: measureSparse) { feed in
                #if LIVE_COMPARISON
                if let predictedEmpty { grid.checkEmptyPrediction(predictedEmpty) }
                #endif
                let release = feed.motionDeadline(grid, from: now, fresh: fresh, canConfirm: canConfirm)
                let deadline = feed.verification.wake(by: release)
                feed.settle.schedule(deadline)
                if deadline != nil {
                    feed.reference = nil
                } else if feed.needsVerification && !feed.latest.isFresh {
                    // The queue serializes coverage changes. A newer capture
                    // or an edit invalidates either the inputs or this result.
                    if let comparison, feed.reference === comparison.frame,
                       feed.latest.buffer === input.frame, feed.pendingDraw == nil,
                       grid.visiblePixelsMatch {
                        feed.cancelVerification()
                        #if LIVE_COMPARISON
                        ProbeTiming.shared.count("checks.gpuMatch")
                        #endif
                    } else {
                        feed.scheduleVerification()
                    }
                }
                feed.drawChanges(input, canConfirm: canConfirm, scanStart: now)
            }
            #if LIVE_COMPARISON
            timing.submitted = DispatchTime.now().uptimeNanoseconds
            ProbeTiming.shared.count("submitted.scan")
            #endif
            submit(cmd)
        } catch {
            failFrame(error)
        }
    }

    private func motionDeadline(_ grid: TileRenderer, from start: DispatchTime,
                                fresh: Bool, canConfirm: Bool) -> DispatchTime? {
        let delay = grid.nextReleaseUS
        let due = delay.map { start + .microseconds($0) }
        releaseDue = due
        if !canConfirm, let startup = confirmAfter { return min(due ?? startup, startup) }
        guard fresh, confirmed, !latest.isFresh, !grid.mostlyVideo,
              let delay, let due else { return due }
        let extra = cadence.lateWindowUS(releaseUS: delay, lastReleaseUS: grid.lastReleaseUS)
        guard extra > 0 else { return due }

        // An incoming capture calls paint immediately. If it never comes,
        // this one-shot wake-up still settles the last image.
        #if LIVE_COMPARISON
        ProbeTiming.shared.count("settle.windows")
        if TimerExperiment.active == .early || TimerExperiment.active == .skipEarly {
            let capped = TimerExperiment.earlyWindow(extra, refresh: target.refresh)
            if capped < extra {
                ProbeTiming.shared.count(TimerExperiment.active == .early ? "timer49.early" : "timer50.early")
            }
            return due + .microseconds(capped)
        }
        #endif
        return due + .microseconds(extra)
    }

    // Both passes resume on the frame queue. A retired feed must never
    // publish results into the replacement overlay.
    private func onCompletion(of command: MTLCommandBuffer, phase: String, measureSparse: Bool = false,
                              then resume: @escaping (Feed) -> Void) {
        command.addCompletedHandler { [weak self] result in
            let error = result.error
            self?.work.async { [weak self] in
                guard let self, !self.stopped, self.canDraw else { return }
                if let error { return self.failFrame(error) }
                if measureSparse, result.gpuEndTime > result.gpuStartTime {
                    self.submission.record(durationUS: (result.gpuEndTime - result.gpuStartTime) * 1e6,
                                           at: DispatchTime.now().uptimeUS)
                }
                #if LIVE_COMPARISON
                #if METAL_PROBE
                self.tiles?.metalProbe?.completed(pass: self.passID, phase: phase)
                #endif
                if phase == "gpuScan" { self.timing.ink = self.tiles?.inkBlockCount ?? 0 }
                ProbeTiming.shared.gpu(phase, result, pass: self.passID,
                                       trigger: self.scanTrigger, mode: self.scanMode, timing: self.timing)
                #endif
                resume(self)
            }
        }
    }

    // Called only after the preceding frame has drained. Drop its history
    // and surfaces once. The next nonzero edit starts with a full motion hold.
    private func bypass(canConfirm: Bool) {
        #if LIVE_COMPARISON
        if scanArrival != nil { ProbeTiming.shared.count("captures.bypassed") }
        #endif
        cancelVerification()
        justPublished = false
        submission = AdaptiveSubmission()
        cadence = MotionCadence(refresh: target.refresh)
        verification = MotionVerification()
        let clear = tiles != nil
        tiles = nil
        latest.mapped = nil
        latest.markScanned()
        textures = nil
        settle.schedule(canConfirm ? nil : confirmAfter)
        guard clear || (!confirmed && canConfirm) else { return }
        isDrawing = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canDraw else { return }
            if clear { self.canvas.clear() }
            self.work.async { [weak self] in self?.complete(canConfirm: canConfirm) }
        }
    }

    private func drawChanges(_ input: Input, canConfirm: Bool, scanStart: DispatchTime) {
        guard options.hasCorrection else { return complete(canConfirm: canConfirm) }
        guard let tiles else { return }
        do {
            #if LIVE_COMPARISON
            let start = DispatchTime.now().uptimeNanoseconds
            #endif
            let (patches, command) = try tiles.render(input.texture)
            if confirmed && tiles.mostlyVideo {
                // The player continues at the display rate. Limit only the
                // analysis of already transparent, video-dominated frames.
                let hasTextDeadline = (tiles.nextReleaseUS ?? 0) <= MotionMask.textHoldUS
                videoWindow = VideoScanWindow(start: scanStart, refresh: target.refresh,
                                              hasTextDeadline: hasTextDeadline)
            }
            #if LIVE_COMPARISON
            ProbeTiming.shared.record("prepareTiles", since: start)
            #endif
            guard let command else {
                return publish(patches.map { Placement($0, on: target) }, canConfirm: canConfirm)
            }
            onCompletion(of: command, phase: "gpuWrite") { [input] feed in
                withExtendedLifetime(input) {}
                let ready = feed.placements
                feed.placements = []
                feed.publish(ready, canConfirm: canConfirm)
            }
            #if LIVE_COMPARISON
            timing.submitted = DispatchTime.now().uptimeNanoseconds
            ProbeTiming.shared.count("submitted.write")
            #endif
            command.commit()
            // The completion above runs on this same serial queue. It cannot
            // publish until this batch is ready, even on a very fast GPU.
            placements = patches.map { Placement($0, on: target) }
        } catch {
            failFrame(error)
        }
    }

    private func publish(_ patches: [Placement], canConfirm: Bool) {
        guard options.hasCorrection else { return complete(canConfirm: canConfirm) }
        guard let pool = tiles?.pool else { return }
        #if LIVE_COMPARISON
        let arrival = scanArrival
        let event = passID
        if patches.isEmpty, let arrival { ProbeTiming.shared.record("scan", since: arrival) }
        let queued = DispatchTime.now().uptimeNanoseconds
        #endif
        if patches.isEmpty && (confirmed || !canConfirm) {
            return complete(canConfirm: canConfirm)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canDraw else { return }
            #if LIVE_COMPARISON
            let began = DispatchTime.now().uptimeNanoseconds
            ProbeTiming.shared.record("mainQueue", since: queued)
            #endif
            self.canvas.apply(patches, pool: pool)
            #if LIVE_COMPARISON
            ProbeTiming.shared.presented(event, queued: queued, began: began)
            if !patches.isEmpty, let arrival { ProbeTiming.shared.record("apply", since: arrival) }
            #endif
            self.work.async { [weak self] in
                guard let self else { return }
                self.justPublished = !patches.isEmpty && self.pendingDraw == nil
                self.complete(canConfirm: canConfirm)
            }
        }
    }

    private func complete(canConfirm: Bool) {
        guard !stopped, canDraw else { return }
        isDrawing = false
        if canConfirm && !confirmed {
            confirmed = true
            frameEvent(nil)
        }
        guard let pendingDraw else { return }
        self.pendingDraw = nil
        // Coverage is valid only after the previous GPU pass. A busy burst
        // has no reliable comparison buffer, so check every accumulated rect
        // and reject even a one-pixel overlap with a corrected edge.
        if pendingDraw == .capture, options.hasCorrection, latest.isFresh,
           let frame = latest.buffer,
           let deadline = videoDeadline(changes: latest.dirtyRects, previous: nil, current: frame) {
            #if LIVE_COMPARISON
            pendingTrigger = "video"
            ProbeTiming.shared.count("captures.rebatched")
            #endif
            settle.schedule(deadline)
            return
        }
        paint()
    }
}
