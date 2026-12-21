import AppKit
import ScreenCaptureKit
import CoreMedia
import QuartzCore
import Metal

final class Glass: NSPanel, NSWindowDelegate {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    weak var feed: Feed?

    func windowDidChangeOcclusionState(_ notification: Notification) {
        feed?.setVisible(occlusionState.contains(.visible))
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
        // Host the Metal layer before the panel gets its first backing.
        let view = NSView(frame: NSRect(origin: .zero, size: target.frame.size))
        layer.frame = view.bounds
        view.layer = layer
        view.wantsLayer = true
        contentView = view
        setFrame(target.frame, display: false)
        layer.contentsScale = target.scale
        layer.drawableSize = CGSize(width: target.width, height: target.height)
    }
}

// A hide/show cycle invalidates callbacks even if both notifications arrive
// before the capture queue finishes waiting for a drawable.
struct OverlayVisibility {
    private var visible = true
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

    // Accessed only on work. The feed can disappear before the last GPU
    // completion, so no balancing signal is required after teardown.
    private var inFlight = false
    private var last: CVPixelBuffer?
    // Compare against the last frame submitted, even when capture outruns Metal.
    private var previous: Input?
    private var textures: CaptureTextures?
    private var motion: MotionMask?
    private var settleDeadline: DispatchTime?
    private var options: Options
    private var stopped = false
    private var pending = false
    private var presentation = PresentationRetry()
    private var generation: UInt64 = 0
    private let event: (Error?) -> Void
    // The delegate, frame queue and main actor can observe termination in
    // different orders. Never wait on the frame queue during main-thread teardown.
    private let stopLock = NSLock()
    private var visibility = OverlayVisibility()
    private var disposition: StopDisposition = .allowResume
    private var finished = false

    init(_ renderer: Renderer, _ surface: CAMetalLayer, _ target: Target, _ options: Options,
         event: @escaping (Error?) -> Void) {
        self.renderer = renderer
        self.surface = surface
        self.target = target
        self.options = options
        self.event = event
    }

    func update(_ value: Options) {
        work.async {
            self.options = value
            self.presentation.invalidate()
            self.paint()
        }
    }

    func setVisible(_ value: Bool) {
        guard let stamp = stopLock.withLock({ visibility.change(to: value) }) else { return }
        work.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.generation = stamp
            self.presentation.invalidate()
            self.settleDeadline = nil
            self.previous = nil
            self.motion = nil
            self.pending = false
            // With no previous image the first pass is transparent. Even a
            // static desktop then gets the normal 250 ms settling redraw.
            if value { self.paint() }
        }
    }

    private func canDraw(_ stamp: UInt64) -> Bool {
        stopLock.withLock { !finished && visibility.permits(stamp) }
    }

    @discardableResult
    func end() -> StopDisposition {
        let result = stopLock.withLock {
            finished = true
            return disposition
        }
        work.async { self.releaseFrames() }
        return result
    }

    private func releaseFrames() {
        dispatchPrecondition(condition: .onQueue(work))
        stopped = true
        last = nil
        previous = nil
        textures = nil
        motion = nil
        settleDeadline = nil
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
        stopLock.withLock {
            if !finished { disposition = .unconfirmed }
        }
        releaseFrames()
        work.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            self?.stoppedWithError(UnconfirmedStop())
        }
    }

    func stoppedWithError(_ error: Error) {
        let reason = StopDisposition(error)
        let report = stopLock.withLock {
            guard !finished else { return false }
            disposition = reason
            finished = true
            return true
        }
        guard report else { return }
        work.async { [weak self] in self?.releaseFrames() }
        event(error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopped, type == .screen, sample.isValid,
              let entries = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let code = entries.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: code) else { return }
        if status == .idle || (status == .started && sample.imageBuffer == nil) { return }
        if status == .stopped { stoppedFrame(); return }
        guard status == .complete || status == .started, let frame = sample.imageBuffer else {
            releaseFrames()
            event(Failure("macOS paused screen capture."))
            return
        }
        receive(frame)
    }

    func receive(_ frame: CVPixelBuffer, submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped else { return }
        guard CVPixelBufferGetWidth(frame) == target.width, CVPixelBufferGetHeight(frame) == target.height
        else { releaseFrames(); event(Failure("The display size changed.")); return }
        last = frame
        presentation.invalidate()
        paint(submit: submit)
    }

    // Capture can go idle as soon as a video pauses. Keep just one timer
    // pending, and redraw once after the last change even without an idle frame.
    private func scheduleSettle(_ deadline: DispatchTime) {
        let stamp = generation
        work.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, !self.stopped, self.canDraw(stamp), let latest = self.settleDeadline else { return }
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
        let stamp = generation
        guard !stopped, let buffer = last, canDraw(stamp) else { return }
        guard !inFlight else { pending = true; return }
        pending = false
        do {
            let cache = try textures ?? CaptureTextures(renderer.device)
            textures = cache
            let prior = previous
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
            guard canDraw(stamp) else { return }
            let cmd = try renderer.draw(current.texture, to: drawable.texture, options,
                                        motion: motion, previous: prior?.texture)
            if prior?.frame !== buffer {
                previous = current
                let deadline = DispatchTime.now() + .milliseconds(Int(MotionMask.holdMS))
                if settleDeadline == nil { scheduleSettle(deadline) }
                settleDeadline = deadline
            }
            let lease = InputLease(current, prior, cache)
            cmd.addCompletedHandler { [weak self] result in
                lease.release()
                let error = result.error
                self?.work.async { [weak self] in
                    guard let self, !self.stopped else { return }
                    self.inFlight = false
                    if let error, self.canDraw(stamp) { self.releaseFrames(); self.event(error); return }
                    if self.pending { self.paint() }
                }
            }
            // A skipped presentation can be the last update on a static screen.
            let revision = presentation.revision
            drawable.addPresentedHandler { [weak self] shown in
                let didShow = shown.presentedTime > 0
                self?.work.async { [weak self] in
                    guard let self, !self.stopped, self.canDraw(stamp) else { return }
                    switch self.presentation.presented(revision, didShow: didShow) {
                    case .ready: self.event(nil)
                    case .ignore: break
                    case .retry:
                        self.work.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                            guard let self, !self.stopped, self.canDraw(stamp),
                                  self.presentation.shouldRetry(revision) else { return }
                            self.paint()
                        }
                    }
                }
            }
            cmd.present(drawable)
            inFlight = true
            submit(cmd)
        } catch {
            guard canDraw(stamp) else { return }
            releaseFrames()
            event(error)
        }
    }
}

@MainActor final class Live {
    let target: Target
    private let renderer: Renderer
    private var stream: SCStream?
    private var feed: Feed?
    private var glass: Glass?
    private var ended = false
    private var options: Options
    private(set) var ready = false

    init(_ target: Target, _ renderer: Renderer, _ options: Options) {
        self.target = target
        self.renderer = renderer
        self.options = options
    }

    func update(_ value: Options) {
        options = value
        feed?.update(value)
    }

    func start(_ callback: @escaping @MainActor (Error?) -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard !ended else { return }
        guard Target.available().contains(target),
              let screen = content.displays.first(where: { $0.displayID == target.id }),
              let own = content.applications.first(where: { $0.processID == getpid() })
        else { throw Failure("Could not capture the selected display while excluding OLEDTrim.") }
        // Exclude our process, including any overlay created AFTER this point.
        let filter = SCContentFilter(display: screen, excludingApplications: [own], exceptingWindows: [])
        filter.includeMenuBar = true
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
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.maximumDrawableCount = 2
        layer.framebufferOnly = false
        layer.allowsNextDrawableTimeout = true
        layer.pixelFormat = Renderer.format
        layer.isOpaque = false
        layer.colorspace = Renderer.space
        layer.presentsWithTransaction = false
        let panel = Glass(target, layer: layer)
        guard panel.frame == target.frame else { throw Failure("The display bounds changed.") }
        glass = panel
        let sink = Feed(renderer, layer, target, options) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.ended else { return }
                if let error { callback(error); return }
                guard Target.available().contains(self.target) else { callback(Failure("The selected display changed.")); return }
                self.ready = true
                callback(nil)
            }
        }
        panel.feed = sink
        panel.orderFrontRegardless()
        let stream = SCStream(filter: filter, configuration: config, delegate: sink)
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.work)
        self.feed = sink
        self.stream = stream
        try await stream.startCapture()
        if ended { try? await stream.stopCapture() }
    }

    func stop() -> StopDisposition {
        ended = true
        let disposition = feed?.end() ?? .allowResume
        glass?.feed = nil
        glass?.orderOut(nil)
        glass?.close()
        glass = nil
        if let stream { stream.stopCapture(completionHandler: { _ in }) }
        stream = nil
        feed = nil
        return disposition
    }
}
