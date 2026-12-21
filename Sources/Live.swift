import AppKit
import ScreenCaptureKit
import CoreMedia
import QuartzCore
import Metal

final class Glass: NSPanel, NSWindowDelegate {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    var visibilityChanged: ((Bool) -> Void)?

    func windowDidChangeOcclusionState(_ notification: Notification) {
        visibilityChanged?(occlusionState.contains(.visible))
    }

    init(_ target: Target, layer: CAMetalLayer) {
        super.init(contentRect: target.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        delegate = self
        isReleasedWhenClosed = false
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        canHide = false
        isMovable = false
        animationBehavior = .none
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        // Screen-space corrections cannot follow windows into Mission Control.
        collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary, .ignoresCycle]
        install(layer, for: target)
    }

    func install(_ layer: CAMetalLayer, for target: Target) {
        let view = NSView(frame: NSRect(origin: .zero, size: target.frame.size))
        layer.frame = view.bounds
        view.layer = layer
        view.wantsLayer = true
        contentView = view
        setFrame(target.frame, display: false)
        layer.contentsScale = target.scale
        layer.drawableSize = CGSize(width: target.width, height: target.height)
    }

    func clearOverlay() {
        // Never reattach a surface that a late GPU command can still write.
        contentView?.layer = CALayer()
    }
}

// A hide/show cycle invalidates callbacks even if both notifications arrive
// before the capture queue finishes waiting for a drawable.
struct OverlayVisibility {
    private(set) var visible = true
    private(set) var generation: UInt64 = 0

    mutating func change(to value: Bool) -> UInt64? {
        guard visible != value else { return nil }
        visible = value
        generation &+= 1
        return generation
    }

    func permits(_ stamp: UInt64) -> Bool { visible && generation == stamp }
}

// A new source frame or a slider adjustment supersedes any delayed redraws.
// Retrying an existing revision never replenishes its budget.
struct PresentationRetry {
    enum Action { case ready, retry, ignore }
    private(set) var revision: UInt64 = 0
    private var retries = 0
    private var notified = false

    mutating func invalidate() {
        revision &+= 1
        retries = 0
    }

    mutating func presented(_ frame: UInt64, didShow: Bool) -> Action {
        if !didShow { return frame == revision && retries < 2 ? .retry : .ignore }
        if notified { return .ignore }
        notified = true
        return .ready
    }

    mutating func shouldRetry(_ dropped: UInt64) -> Bool {
        guard dropped == revision, retries < 2 else { return false }
        retries += 1
        return true
    }
}

// A terminal frame alone cannot tell us whether the user clicked Stop Sharing.
struct UnconfirmedStop: LocalizedError {
    var errorDescription: String? {
        "Screen capture stopped for an unknown reason. Turn correction on manually to resume."
    }
}

enum StopDisposition {
    case allowResume, userStopped, unconfirmed

    init(_ error: Error) {
        let reason = error as NSError
        if error is UnconfirmedStop {
            self = .unconfirmed
        } else if reason.domain == SCStreamError.errorDomain,
                  reason.code == SCStreamError.Code.userStopped.rawValue {
            self = .userStopped
        } else {
            self = .allowResume
        }
    }
}

// The stream calls into a serial queue. Hold one source for changing the slider
// on a static desktop. One command may run while the newest frame waits.
final class Feed: NSObject, SCStreamOutput, SCStreamDelegate {
    let work = DispatchQueue(label: "OLEDTrim.frames", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let renderer: Renderer
    private let surface: CAMetalLayer
    private let target: Target
    private let frameEvent: (Error?) -> Void
    private let streamStopped: (Error) -> Void
    private typealias Input = (frame: CVPixelBuffer, holder: CVMetalTexture, texture: MTLTexture)

    // A command can outlive the feed. Only its completion handler accesses
    // this lease, so inputs can return to capture even if work is busy.
    private final class InputLease: @unchecked Sendable {
        private var retained: (Input, Input?, CaptureTextures)?
        init(_ current: Input, _ prior: Input?, _ textures: CaptureTextures) {
            retained = (current, prior, textures)
        }
        func release() { retained = nil }
    }

    // Accessed only on work. Capture may get ahead of the last Metal submission.
    private var latestFrame: CVPixelBuffer?
    private var lastSubmittedInput: Input?
    private var inFlight = false
    private var redrawPending = false
    private var textures: CaptureTextures?
    private var motion: MotionMask?
    private var settleDeadline: DispatchTime?
    private var options: Options
    private var presentation = PresentationRetry()
    private var confirmAfter: DispatchTime?
    private var stopped = false  // Frames may stop before the delegate supplies a reason.

    // Shared under stopLock by the delegate, frame queue and main actor.
    // Never wait on the frame queue during main-thread teardown.
    private enum Lifetime { case active, retired, replacing, finished }
    private let stopLock = NSLock()
    private var lifetime: Lifetime = .active
    private var disposition: StopDisposition = .allowResume

    init(_ renderer: Renderer, _ surface: CAMetalLayer, _ target: Target, _ options: Options,
         streamStopped: ((Error) -> Void)? = nil,
         event: @escaping (Error?) -> Void) {
        self.renderer = renderer
        self.surface = surface
        self.target = target
        self.options = options
        self.frameEvent = event
        self.streamStopped = streamStopped ?? { event($0) }
    }

    func update(_ value: Options) {
        work.async {
            self.options = value
            self.presentation.invalidate()
            self.paint()
        }
    }

    // Retirement is permanent. Keep listening for Stop Sharing while the
    // panel is hidden, but discard all input and presentation state.
    func retire() {
        let changed = stopLock.withLock {
            guard lifetime == .active else { return false }
            lifetime = .retired
            return true
        }
        guard changed else { return }
        work.async { self.discardFrames() }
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
        latestFrame = nil
        lastSubmittedInput = nil
        textures = nil
        motion = nil
        settleDeadline = nil
        redrawPending = false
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
            if let frame = sample.imageBuffer { return receive(frame) }
            // A start notification can arrive before the first image.
            if status == .started { return }
        default:
            break
        }
        failFrame(Failure("macOS paused screen capture."))
    }

    func receive(_ frame: CVPixelBuffer, submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped, canDraw else { return }
        guard CVPixelBufferGetWidth(frame) == target.width, CVPixelBufferGetHeight(frame) == target.height else {
            return failFrame(Failure("The display size changed."))
        }
        latestFrame = frame
        presentation.invalidate()
        paint(submit: submit)
    }

    // Capture can go idle as soon as a video pauses. Keep just one timer
    // pending, and redraw once after the last change even without an idle frame.
    private func scheduleSettle(_ deadline: DispatchTime) {
        work.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, !self.stopped, self.canDraw, let latest = self.settleDeadline else { return }
            if latest > .now() {
                self.scheduleSettle(latest)
                return
            }
            self.settleDeadline = nil
            self.presentation.invalidate()
            self.paint()
        }
    }

    private func paint(submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped, let buffer = latestFrame, canDraw else { return }
        guard !inFlight else {
            redrawPending = true
            return
        }
        redrawPending = false
        do {
            let cache = try textures ?? CaptureTextures(renderer.device)
            textures = cache
            let prior = lastSubmittedInput
            let current: Input
            if let prior, prior.frame === buffer {
                current = prior
            } else {
                let (holder, texture) = try cache.wrap(buffer)
                current = (buffer, holder, texture)
            }
            if motion == nil {
                motion = try MotionMask(renderer.device, width: target.width, height: target.height)
            }
            guard let drawable = surface.nextDrawable() else { throw Failure("The Metal layer is unavailable.") }
            guard canDraw else { return }
            let cmd = try renderer.draw(current.texture, to: drawable.texture, options,
                                        motion: motion, previous: prior?.texture)
            if prior?.frame !== buffer {
                lastSubmittedInput = current
                let deadline = DispatchTime.now() + .milliseconds(Int(MotionMask.holdMS))
                if prior == nil { confirmAfter = deadline }
                if settleDeadline == nil { scheduleSettle(deadline) }
                settleDeadline = deadline
            }
            let lease = InputLease(current, prior, cache)
            cmd.addCompletedHandler { [weak self] result in
                lease.release()
                let error = result.error
                self?.work.async { [weak self] in
                    self?.didComplete(error: error)
                }
            }
            let revision = presentation.revision
            // The initial pass is transparent. Confirm a draw submitted
            // after the initial hold, whether the source is moving or idle.
            let canConfirm = confirmAfter.map { $0 <= .now() } ?? false
            drawable.addPresentedHandler { [weak self] shown in
                let didShow = shown.presentedTime > 0
                self?.work.async { [weak self] in
                    self?.didPresent(revision, didShow: didShow, canConfirm: canConfirm)
                }
            }
            cmd.present(drawable)
            inFlight = true
            submit(cmd)
        } catch {
            failFrame(error)
        }
    }

    private func didComplete(error: Error?) {
        guard !stopped, canDraw else { return }
        inFlight = false
        if let error { return failFrame(error) }
        if redrawPending { paint() }
    }

    private func didPresent(_ revision: UInt64, didShow: Bool, canConfirm: Bool) {
        guard !stopped, canDraw, !didShow || canConfirm else { return }
        switch presentation.presented(revision, didShow: didShow) {
        case .ready:
            frameEvent(nil)
        case .ignore:
            break
        case .retry:
            // A skipped presentation can be the last update on a static screen.
            work.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                guard let self, !self.stopped, self.canDraw,
                      self.presentation.shouldRetry(revision) else { return }
                self.paint()
            }
        }
    }
}

@MainActor final class Live {
    let target: Target
    private let renderer: Renderer
    private var stream: SCStream?
    private var feed: Feed?
    private var glass: Glass?
    private var callback: (@MainActor (Error?) -> Void)?
    private var visibility = OverlayVisibility()
    private var streamGeneration: UInt64?
    private var connecting = false
    private var needsRecovery = false
    private var recoveryTimeout: Task<Void, Never>?
    private var ended = false
    private var options: Options
    private(set) var ready = false
    // After the first hide, only a visible generation has a recovery deadline.
    var needsStartupTimeout: Bool { !ready && visibility.generation == 0 }

    init(_ target: Target, _ renderer: Renderer, _ options: Options) {
        self.target = target
        self.renderer = renderer
        self.options = options
    }

    func update(_ value: Options) {
        options = value
        feed?.update(value)
    }

    private func makeCaptureConfiguration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = target.width
        config.height = target.height
        config.captureResolution = .best
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(min(120, target.refresh)))
        // Reserve one free slot at 120 Hz while the GPU reads an input pair
        // and the newest pending frame waits for completion.
        config.queueDepth = 4
        config.showsCursor = false
        config.capturesAudio = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.displayP3
        return config
    }

    func start(_ callback: @escaping @MainActor (Error?) -> Void) async throws {
        self.callback = callback
        connecting = true
        defer { connectionFinished() }
        let stamp = visibility.generation
        do { try await openStream(stamp) }
        catch {
            if visibility.permits(stamp) || StopDisposition(error) != .allowResume { throw error }
        }
    }

    private func openStream(_ generation: UInt64) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard !ended, visibility.permits(generation) else { return }
        guard Target.available().contains(target),
              let screen = content.displays.first(where: { $0.displayID == target.id }),
              let own = content.applications.first(where: { $0.processID == getpid() })
        else { throw Failure("Could not capture the selected display while excluding OLEDTrim.") }
        // Exclude our process, including any overlay created AFTER this point.
        let filter = SCContentFilter(display: screen, excludingApplications: [own], exceptingWindows: [])
        filter.includeMenuBar = true
        let config = makeCaptureConfiguration()

        let layer = renderer.makeOverlayLayer()
        if let glass {
            glass.install(layer, for: target)
        } else {
            let panel = Glass(target, layer: layer)
            guard panel.frame == target.frame else { throw Failure("The display bounds changed.") }
            panel.visibilityChanged = { [weak self] in self?.visibilityChanged($0) }
            glass = panel
        }
        streamGeneration = generation
        // A terminal signal still matters while hidden. Frame callbacks
        // queued before retirement must not affect the next visible layer.
        let sink = Feed(renderer, layer, target, options, streamStopped: { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.ended, self.streamGeneration == generation else { return }
                self.callback?(error)
            }
        }) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.ended, self.visibility.permits(generation) else { return }
                if let error { self.callback?(error); return }
                guard Target.available().contains(self.target) else {
                    self.callback?(Failure("The selected display changed."))
                    return
                }
                self.recoveryTimeout?.cancel()
                self.recoveryTimeout = nil
                guard !self.ready else { return }
                self.ready = true
                self.callback?(nil)
            }
        }
        let stream = SCStream(filter: filter, configuration: config, delegate: sink)
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.work)
        self.feed = sink
        self.stream = stream
        if generation == 0 { glass?.orderFrontRegardless() }
        try await stream.startCapture()
        if ended { try? await stream.stopCapture() }
    }

    private func visibilityChanged(_ visible: Bool) {
        guard !ended, let stamp = visibility.change(to: visible) else { return }
        recoveryTimeout?.cancel()
        if !visible {
            feed?.retire()
            glass?.clearOverlay()
            needsRecovery = true
            return
        }
        // Covers an unresponsive old stream, a missing first image, and a
        // Metal command that never reaches presentation. No polling on idle.
        recoveryTimeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
            guard let self, !self.ended, self.visibility.permits(stamp) else { return }
            self.callback?(Failure("The overlay did not recover. Turn correction on again."))
        }
        recoverIfNeeded()
    }

    private func connectionFinished() {
        connecting = false
        recoverIfNeeded()
    }

    // Serialize transitions. A second hide/show while the old stream stops
    // supersedes the pending generation without starting two streams.
    private func recoverIfNeeded() {
        guard !ended, !connecting, needsRecovery, visibility.visible else { return }
        let stamp = visibility.generation
        needsRecovery = false
        connecting = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.connectionFinished() }
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                guard !self.ended, self.visibility.permits(stamp) else { return }
                if let stream = self.stream, let feed = self.feed {
                    guard feed.beginReplacement() else { return }
                    do { try await stream.stopCapture() }
                    catch {
                        // If the old stream could not be stopped, never assume
                        // the user still wants capture to resume.
                        if StopDisposition(error) == .userStopped { throw error }
                        throw UnconfirmedStop()
                    }
                    self.stream = nil
                    guard !self.ended, feed.finishReplacement() else { return }
                    self.streamGeneration = nil
                    self.feed = nil
                }
                guard self.visibility.permits(stamp) else { return }
                try await self.openStream(stamp)
            } catch {
                guard !self.ended, self.visibility.permits(stamp) || StopDisposition(error) != .allowResume else { return }
                self.callback?(error)
            }
        }
    }

    func stop() -> StopDisposition {
        ended = true
        recoveryTimeout?.cancel()
        callback = nil
        let disposition = feed?.end() ?? .allowResume
        glass?.visibilityChanged = nil
        glass?.orderOut(nil)
        glass?.close()
        glass = nil
        if let stream { stream.stopCapture(completionHandler: { _ in }) }
        stream = nil
        feed = nil
        return disposition
    }
}
