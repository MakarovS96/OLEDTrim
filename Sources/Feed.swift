import ScreenCaptureKit
import CoreMedia
import QuartzCore
import Metal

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
    private var scanArrival: UInt64?
    #endif
    private var redrawPending = false
    private var textures: CaptureTextures?
    private var tiles: TileRenderer?
    // Only extend the video interval when no short text hold is pending.
    private static let videoScanInterval = DispatchTimeInterval.milliseconds(48)
    private static let mixedScanInterval = DispatchTimeInterval.milliseconds(32)
    private var nextVideoScan: DispatchTime?
    private var nextSettle: DispatchTime?
    private var scheduledSettle: DispatchTime?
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
        nextVideoScan = nil
        nextSettle = nil
        scheduledSettle = nil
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
        #if LIVE_COMPARISON
        let arrival = DispatchTime.now().uptimeNanoseconds
        ProbeTiming.shared.count("captures.received")
        #endif
        let previous = latest.buffer
        // A compositor update can flag unchanged pixels. Leave the queued
        // damage, latest usable texture and any scheduled wake-up intact.
        if confirmed, !isDrawing, options.hasCorrection,
           let damage = tiles?.damage, let previous, let dirtyRects,
           damage.canCompare(dirtyRects),
           !damage.needsFullScan(at: DispatchTime.now().uptimeNanoseconds / 1_000_000),
           Self.matches(previous, frame, in: dirtyRects) {
            #if LIVE_COMPARISON
            ProbeTiming.shared.count("captures.unchanged")
            #endif
            return
        }
        #if LIVE_COMPARISON
        pendingArrival = arrival
        if latest.isFresh { ProbeTiming.shared.count("captures.replaced") }
        #endif
        latest.replace(with: frame, changes: dirtyRects)
        if let deadline = videoDeadline(previous: previous, current: frame, changes: dirtyRects) {
            // Wake even if playback stops on this frame.
            scheduleSettle(deadline)
            #if LIVE_COMPARISON
            ProbeTiming.shared.count("captures.deferred")
            #endif
            return
        }
        // Map while the preceding GPU command is running. At zero shift
        // retain only the raw frame so an idle slider edit can resume.
        do {
            if options.hasCorrection { latest.mapped = try map(frame) }
        } catch {
            return failFrame(error)
        }
        paint(submit: submit)
    }

    private func videoDeadline(previous: CVPixelBuffer?, current: CVPixelBuffer,
                               changes: [CGRect]?) -> DispatchTime? {
        guard !isDrawing, let deadline = nextVideoScan, deadline > .now(),
              let changes, let previous, let tiles else { return nil }
        // Compare consecutive captures here. The eventual scan uses the
        // accumulated damage, including any intervening deferred frames.
        let canWait = tiles.canBatchVideo(changes) { Self.matches(previous, current, in: [$0]) }
        guard canWait else { return nil }
        return min(deadline, nextSettle ?? deadline)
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

    private func map(_ frame: CVPixelBuffer) throws -> Input {
        let cache = try textures ?? CaptureTextures(renderer.device)
        textures = cache
        return try Input(frame, cache)
    }

    // MARK: - Scan and presentation

    // A fresh edit elsewhere must not postpone a block that is almost clear.
    // Reuse an earlier wake-up if the next deadline moves later during motion.
    private func scheduleSettle(_ deadline: DispatchTime?) {
        nextSettle = deadline
        guard let deadline else { return }
        if let scheduledSettle, scheduledSettle <= deadline { return }
        scheduledSettle = deadline
        work.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, !self.stopped, self.canDraw, self.scheduledSettle == deadline else { return }
            self.scheduledSettle = nil
            guard let next = self.nextSettle else { return }
            if next > .now() {
                self.scheduleSettle(next)
            } else {
                self.nextSettle = nil
                self.paint()
            }
        }
    }

    private func paint(submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped, let frame = latest.buffer, canDraw else { return }
        guard !isDrawing else {
            redrawPending = true
            return
        }
        redrawPending = false
        nextVideoScan = nil
        nextSettle = nil
        let now = DispatchTime.now()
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
            let cmd = try grid.scan(input.texture, options, repeated: !latest.isFresh,
                                    dirtyRects: latest.dirtyRects,
                                    nowMS: now.uptimeNanoseconds / 1_000_000)
            #if LIVE_COMPARISON
            ProbeTiming.shared.record("prepareScan", since: now.uptimeNanoseconds)
            #endif
            latest.markScanned()
            isDrawing = true
            onCompletion(of: cmd, phase: "gpuScan") { feed in
                var deadline = grid.nextReleaseMS.map { now + .milliseconds($0) }
                if !canConfirm, let startup = feed.confirmAfter {
                    deadline = min(deadline ?? startup, startup)
                }
                feed.scheduleSettle(deadline)
                feed.drawChanges(input, canConfirm: canConfirm, scanStart: now)
            }
            submit(cmd)
        } catch {
            failFrame(error)
        }
    }

    // Both passes resume on the frame queue. A retired feed must never
    // publish results into the replacement overlay.
    private func onCompletion(of command: MTLCommandBuffer, phase: String,
                              then resume: @escaping (Feed) -> Void) {
        command.addCompletedHandler { [weak self] result in
            let error = result.error
            self?.work.async { [weak self] in
                guard let self, !self.stopped, self.canDraw else { return }
                if let error { return self.failFrame(error) }
                #if LIVE_COMPARISON
                ProbeTiming.shared.gpu(phase, result)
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
        let clear = tiles != nil
        tiles = nil
        latest.mapped = nil
        latest.markScanned()
        textures = nil
        scheduleSettle(canConfirm ? nil : confirmAfter)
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
            if confirmed {
                // The player continues at the display rate. Limit only the
                // analysis of already transparent, video-dominated frames.
                let hasTextDeadline = (tiles.nextReleaseMS ?? 0) <= MotionMask.textHoldMS
                nextVideoScan = scanStart + (hasTextDeadline ? Self.mixedScanInterval : Self.videoScanInterval)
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
        if patches.isEmpty, let arrival { ProbeTiming.shared.record("scan", since: arrival) }
        let queued = DispatchTime.now().uptimeNanoseconds
        #endif
        if patches.isEmpty && (confirmed || !canConfirm) {
            return complete(canConfirm: canConfirm)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.canDraw else { return }
            #if LIVE_COMPARISON
            ProbeTiming.shared.record("mainQueue", since: queued)
            #endif
            self.canvas.apply(patches, pool: pool)
            #if LIVE_COMPARISON
            if !patches.isEmpty, let arrival { ProbeTiming.shared.record("apply", since: arrival) }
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
