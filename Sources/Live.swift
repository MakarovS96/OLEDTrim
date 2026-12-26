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

    init(_ target: Target, layer: CALayer) {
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

    func install(_ layer: CALayer, for target: Target) {
        let view = NSView(frame: NSRect(origin: .zero, size: target.frame.size))
        layer.frame = view.bounds
        view.layer = layer
        view.wantsLayer = true
        contentView = view
        setFrame(target.frame, display: false)
        layer.contentsScale = target.scale
    }

    func clearOverlay() {
        // Never reattach a surface that a late GPU command can still write.
        contentView?.layer = CALayer()
    }
}

// A hide/show cycle invalidates callbacks even if both notifications arrive
// before the capture queue publishes its pending tiles.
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

// The panel owns a fresh root each time a stream starts. All changes for a
// frame, including removals, are published in one animation-free transaction.
private final class TileCanvas {
    private let root: CALayer
    private let scale: CGFloat
    private var layers: [Int: CALayer] = [:]

    init(_ root: CALayer, scale: CGFloat) {
        self.root = root
        self.scale = scale
    }

    @MainActor func clear() {
        apply(layers.keys.map(TilePatch.remove))
    }

    @MainActor func apply(_ patches: [TilePatch]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for patch in patches {
            guard let image = patch.surface else {
                layers.removeValue(forKey: patch.index)?.removeFromSuperlayer()
                continue
            }
            let tile = layers[patch.index] ?? CALayer()
            if tile.superlayer == nil {
                tile.contentsScale = scale
                tile.magnificationFilter = .nearest
                tile.minificationFilter = .nearest
                root.addSublayer(tile)
                layers[patch.index] = tile
            }
            let rect = CGRect(x: CGFloat(patch.x) / scale,
                              y: root.bounds.height - CGFloat(patch.y + patch.height) / scale,
                              width: CGFloat(patch.width) / scale, height: CGFloat(patch.height) / scale)
            tile.frame = rect
            tile.contents = image
        }
    }
}

enum CaptureStartupError: LocalizedError {
    case displayUnavailable, firstFrameTimeout

    var errorDescription: String? {
        switch self {
        case .displayUnavailable: return "The selected display is not ready for capture."
        case .firstFrameTimeout: return "No frame received. Check Screen Recording access and try again."
        }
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
    private let canvas: TileCanvas
    private let target: Target
    private let frameEvent: (Error?) -> Void
    private let streamStopped: (Error) -> Void
    // Each GPU pass can outlive the feed. Hold only its own source until the
    // last command finishes, even when a newer sample replaces latestFrame.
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

    // Accessed only on work. No queue of old frames and no previous image.
    private var latestFrame: CVPixelBuffer?
    private var pendingRects: [CGRect]?
    private var freshInput = false
    private(set) var isDrawing = false
    #if LIVE_COMPARISON
    private var scanStart: UInt64 = 0
    #endif
    private var redrawPending = false
    private var textures: CaptureTextures?
    private var tiles: TileRenderer?
    private var settleDeadlines: [UInt32: DispatchTime] = [:]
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
        self.target = target
        self.options = options
        self.frameEvent = event
        self.streamStopped = streamStopped ?? { event($0) }
    }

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
        // Only settings changes are paced. Capture and motion timers run as usual.
        nextEdit = .now() + .milliseconds(33)
        paint()
    }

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
        latestFrame = nil
        pendingRects = nil
        freshInput = false
        textures = nil
        tiles = nil
        pendingEdit = nil
        settleDeadlines.removeAll()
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
            if let frame = sample.imageBuffer {
                let changes = status == .complete ? DamageMap.rectangles(entries.first?[.dirtyRects]) : nil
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
        // Each list only spans one capture interval. Replacing an unscanned
        // frame loses that baseline, so check the entire newest image once.
        pendingRects = freshInput ? nil : dirtyRects
        latestFrame = frame
        freshInput = true
        paint(submit: submit)
    }

    // Only new captures reset the timers. Repainting an idle frame must
    // let the original deadlines expire, even while a slider is moving.
    private func didEncodeScan(at now: DispatchTime) {
        freshInput = false
        pendingRects = nil
        if confirmAfter == nil {
            confirmAfter = now + .milliseconds(Int(MotionMask.holdMS))
        }
        for delay in [MotionMask.textHoldMS, MotionMask.holdMS] {
            let deadline = now + .milliseconds(Int(delay))
            if settleDeadlines.updateValue(deadline, forKey: delay) == nil {
                scheduleSettle(delay, at: deadline)
            }
        }
    }

    // One pending wake-up per hold duration, even during continuous capture.
    // If the desktop goes idle, text and video can still settle independently.
    private func scheduleSettle(_ delay: UInt32, at deadline: DispatchTime) {
        work.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, !self.stopped, self.canDraw, let latest = self.settleDeadlines[delay] else { return }
            if latest > .now() {
                self.scheduleSettle(delay, at: latest)
                return
            }
            self.settleDeadlines[delay] = nil
            self.paint()
        }
    }

    private func paint(submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped, let buffer = latestFrame, canDraw else { return }
        guard !isDrawing else {
            redrawPending = true
            return
        }
        redrawPending = false
        do {
            let cache = try textures ?? CaptureTextures(renderer.device)
            textures = cache
            let grid = try tiles ?? TileRenderer(renderer, width: target.width, height: target.height)
            tiles = grid
            let input = try Input(buffer, cache)
            let now = DispatchTime.now()
            #if LIVE_COMPARISON
            scanStart = now.uptimeNanoseconds
            #endif
            let cmd = try grid.scan(input.texture, options, repeated: !freshInput,
                                    dirtyRects: pendingRects,
                                    nowMS: now.uptimeNanoseconds / 1_000_000)
            if freshInput { didEncodeScan(at: now) }
            let canConfirm = confirmAfter.map { now >= $0 } ?? false
            isDrawing = true
            cmd.addCompletedHandler { [weak self] result in
                let error = result.error
                self?.work.async { [weak self] in
                    guard let self, !self.stopped, self.canDraw else { return }
                    if let error { return self.failFrame(error) }
                    self.drawChanges(input, canConfirm: canConfirm)
                }
            }
            submit(cmd)
        } catch {
            failFrame(error)
        }
    }

    private func drawChanges(_ input: Input, canConfirm: Bool) {
        guard let tiles else { return }
        do {
            let (patches, command) = try tiles.render(input.texture)
            guard let command else { return publish(patches, canConfirm: canConfirm) }
            command.addCompletedHandler { [weak self, input] result in
                withExtendedLifetime(input) {}
                let error = result.error
                self?.work.async { [weak self] in
                    guard let self, !self.stopped, self.canDraw else { return }
                    if let error { return self.failFrame(error) }
                    self.publish(patches, canConfirm: canConfirm)
                }
            }
            command.commit()
        } catch {
            failFrame(error)
        }
    }

    private func publish(_ patches: [TilePatch], canConfirm: Bool) {
        #if LIVE_COMPARISON
        let start = scanStart
        if patches.isEmpty { ProbeTiming.shared.record(start, changed: false) }
        #endif
        if patches.isEmpty && (confirmed || !canConfirm) {
            return complete(canConfirm: canConfirm)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canDraw else { return }
            self.canvas.apply(patches)
            #if LIVE_COMPARISON
            if !patches.isEmpty { ProbeTiming.shared.record(start, changed: true) }
            #endif
            self.work.async { [weak self] in self?.complete(canConfirm: canConfirm) }
        }
    }

    private func complete(canConfirm: Bool) {
        guard !stopped, canDraw else { return }
        isDrawing = false
        if canConfirm && !confirmed {
            confirmed = true
            frameEvent(nil)
        }
        if redrawPending { paint() }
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

    static func captureInterval(for refresh: Int) -> CMTime {
        // A second 1/120 throttle skipped refreshes on a 120 Hz display.
        // At that rate let ScreenCaptureKit follow the display directly.
        if refresh == 120 { return .zero }
        return CMTime(value: 1, timescale: CMTimeScale(min(120, refresh)))
    }

    private func makeCaptureConfiguration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = target.width
        config.height = target.height
        config.captureResolution = .best
        config.minimumFrameInterval = Self.captureInterval(for: target.refresh)
        // One input can be in flight, one pending and one available to capture.
        config.queueDepth = 3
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
              let screen = content.displays.first(where: { $0.displayID == target.id })
        else { throw CaptureStartupError.displayUnavailable }
        guard let own = content.applications.first(where: { $0.processID == getpid() })
        else { throw Failure("Could not capture the selected display while excluding OLEDTrim.") }
        // Exclude our process, including any overlay created AFTER this point.
        let filter = SCContentFilter(display: screen, excludingApplications: [own], exceptingWindows: [])
        filter.includeMenuBar = true
        let config = makeCaptureConfiguration()

        let layer = CALayer()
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
                if let error {
                    self.callback?(error)
                    return
                }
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
