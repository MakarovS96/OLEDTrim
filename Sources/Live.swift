import AppKit
import ScreenCaptureKit
import CoreMedia
import QuartzCore
import Metal

struct Target: Equatable {
    let id: CGDirectDisplayID
    let frame: CGRect
    let scale: CGFloat
    let refresh: Int
    var width: Int { Int(frame.width * scale) }
    var height: Int { Int(frame.height * scale) }

    static func matches(builtin: Bool, mirrored: Bool, vendor: UInt32, model: UInt32) -> Bool {
        !builtin && !mirrored && vendor == 1556 && model == 802
    }

    // A resolution/rotation change can temporarily make the panel unsuitable
    // for capture. It is still connected, so keep the user's preference.
    static func isConnected() -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &n) == .success else { return true }
        return ids.prefix(Int(n)).contains { id in
            matches(builtin: CGDisplayIsBuiltin(id) != 0, mirrored: false,
                    vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id))
        }
    }

    @MainActor static func locate() -> (Target, NSScreen)? {
        let candidates = NSScreen.screens.compactMap { s -> (Target,NSScreen)? in
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
                  matches(builtin: CGDisplayIsBuiltin(id) != 0, mirrored: CGDisplayIsInMirrorSet(id) != 0,
                          vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id)),
                  CGDisplayIsActive(id) != 0, CGDisplayRotation(id) == 0,
                  s.frame.size == CGSize(width: 2048, height: 1280),
                  let mode = CGDisplayCopyDisplayMode(id),
                  mode.pixelWidth == Int(s.frame.width * s.backingScaleFactor),
                  mode.pixelHeight == Int(s.frame.height * s.backingScaleFactor)
            else { return nil }
            return (Target(id: id, frame: s.frame, scale: s.backingScaleFactor,
                           refresh: min(120, max(1, s.maximumFramesPerSecond))), s)
        }
        return candidates.count == 1 ? candidates.first : nil
    }
}

final class Glass: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(_ target: Target, layer: CAMetalLayer) {
        super.init(contentRect: target.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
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
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        setFrame(target.frame, display: false)
        let view = NSView(frame: NSRect(origin: .zero, size: target.frame.size))
        layer.frame = view.bounds
        view.layer = layer
        view.wantsLayer = true
        contentView = view
        layer.contentsScale = target.scale
        layer.drawableSize = CGSize(width: target.width, height: target.height)
    }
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
        "Причина остановки захвата неизвестна. Чтобы продолжить, включи коррекцию вручную."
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
// on a static desktop. Keep at most two frames in flight on the GPU.
final class Feed: NSObject, SCStreamOutput, SCStreamDelegate {
    let work = DispatchQueue(label: "OLEDTrim.frames", qos: .userInteractive)
    private let renderer: Renderer
    private let surface: CAMetalLayer
    private let target: Target
    // Accessed only on work. The feed can disappear before the last GPU
    // completion, so no balancing signal is required after teardown.
    private var inFlight = 0
    private var last: CVPixelBuffer?
    // Compare against the last frame submitted, even when capture outruns Metal.
    private var previous: CVPixelBuffer?
    private var motion: MotionMask?
    private var settleDeadline: DispatchTime?
    private var options: Options
    private var stopped = false
    private var pending = false
    private var presentation = PresentationRetry()
    private let event: (Error?) -> Void
    // The delegate, frame queue and main actor can observe termination in
    // different orders. Never wait on the frame queue during main-thread teardown.
    private let stopLock = NSLock()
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

    @discardableResult
    func end() -> StopDisposition {
        let result = stopLock.withLock {
            finished = true
            return disposition
        }
        work.async {
            self.stopped = true
            self.last = nil
            self.previous = nil
            self.settleDeadline = nil
        }
        return result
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
        stopped = true
        last = nil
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
        work.async { [weak self] in
            self?.stopped = true
            self?.last = nil
            self?.previous = nil
            self?.settleDeadline = nil
        }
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
            stopped = true
            event(Failure("Захват приостановлен системой."))
            return
        }
        receive(frame)
    }

    func receive(_ frame: CVPixelBuffer, submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped else { return }
        guard CVPixelBufferGetWidth(frame) == target.width, CVPixelBufferGetHeight(frame) == target.height
        else { event(Failure("Размер экрана изменился.")); return }
        last = frame
        presentation.invalidate()
        paint(submit: submit)
    }

    // Capture can go idle as soon as a video pauses. Keep just one timer
    // pending, and redraw once after the last change even without an idle frame.
    private func scheduleSettle(_ deadline: DispatchTime) {
        work.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, !self.stopped, let latest = self.settleDeadline else { return }
            if latest > .now() {
                self.scheduleSettle(latest)
                return
            }
            self.settleDeadline = nil
            self.paint()
        }
    }

    private func paint(submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped, let buffer = last else { return }
        guard inFlight < 2 else { pending = true; return }
        pending = false
        do {
            let (holder, texture) = try renderer.wrap(buffer)
            if motion == nil {
                motion = try MotionMask(renderer.device, width: target.width, height: target.height)
            }
            let prior = previous
            let old = try prior.map { try renderer.wrap($0) }
            guard let drawable = surface.nextDrawable() else { throw Failure("Слой Metal недоступен.") }
            let cmd = try renderer.draw(texture, to: drawable.texture, options,
                                        motion: motion, previous: old?.1)
            if prior !== buffer {
                previous = buffer
                let deadline = DispatchTime.now() + .milliseconds(Int(MotionMask.holdMS))
                if settleDeadline == nil { scheduleSettle(deadline) }
                settleDeadline = deadline
            }
            cmd.addCompletedHandler { [weak self, holder, buffer, prior, old] result in
                withExtendedLifetime((holder, buffer, prior, old)) {}
                self?.work.async { [weak self] in
                    guard let self, !self.stopped else { return }
                    self.inFlight -= 1
                    if let error = result.error { self.event(error); return }
                    if self.pending { self.paint() }
                }
            }
            // A skipped presentation can be the last update on a static screen.
            let revision = presentation.revision
            drawable.addPresentedHandler { [weak self] shown in
                let didShow = shown.presentedTime > 0
                self?.work.async { [weak self] in
                    guard let self, !self.stopped else { return }
                    switch self.presentation.presented(revision, didShow: didShow) {
                    case .ready: self.event(nil)
                    case .ignore: break
                    case .retry:
                        self.work.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                            guard let self, !self.stopped, self.presentation.shouldRetry(revision) else { return }
                            self.paint()
                        }
                    }
                }
            }
            cmd.present(drawable)
            inFlight += 1
            submit(cmd)
        } catch {
            stopped = true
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
        guard Target.locate()?.0 == target,
              let screen = content.displays.first(where: { $0.displayID == target.id }),
              let own = content.applications.first(where: { $0.processID == getpid() })
        else { throw Failure("Не удалось безопасно исключить OLEDTrim из захвата TYPEC.") }
        // Exclude our process, including any overlay created AFTER this point.
        let filter = SCContentFilter(display: screen, excludingApplications: [own], exceptingWindows: [])
        filter.includeMenuBar = true
        let config = SCStreamConfiguration()
        config.width = target.width
        config.height = target.height
        config.captureResolution = .best
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(target.refresh))
        config.queueDepth = 5
        config.showsCursor = false
        config.capturesAudio = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.displayP3
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = Renderer.format
        layer.isOpaque = false
        layer.colorspace = Renderer.space
        layer.presentsWithTransaction = false
        layer.drawableSize = CGSize(width: target.width, height: target.height)
        let panel = Glass(target, layer: layer)
        guard panel.frame == target.frame else { throw Failure("Область экрана изменилась.") }
        glass = panel
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        let sink = Feed(renderer, layer, target, options) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.ended else { return }
                if let error { callback(error); return }
                guard Target.locate()?.0 == self.target else { callback(Failure("TYPEC отключён.")); return }
                self.ready = true
                callback(nil)
            }
        }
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
        glass?.orderOut(nil)
        glass?.close()
        glass = nil
        if let stream { stream.stopCapture(completionHandler: { _ in }) }
        stream = nil
        feed = nil
        return disposition
    }
}
