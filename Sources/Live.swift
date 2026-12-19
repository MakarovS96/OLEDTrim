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
    private var options: Options
    private var stopped = false
    private var notified = false
    private var pending = false
    private let event: (String?) -> Void

    init(_ renderer: Renderer, _ surface: CAMetalLayer, _ target: Target, _ options: Options,
         event: @escaping (String?) -> Void) {
        self.renderer = renderer
        self.surface = surface
        self.target = target
        self.options = options
        self.event = event
    }

    func update(_ value: Options) {
        work.async { self.options = value; self.paint() }
    }

    func end() {
        work.async { self.stopped = true; self.last = nil }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        event(error.localizedDescription)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopped, type == .screen, sample.isValid,
              let entries = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let code = entries.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: code) else { return }
        if status == .idle || (status == .started && sample.imageBuffer == nil) { return }
        guard status == .complete || status == .started, let frame = sample.imageBuffer else {
            stopped = true
            event("Захват приостановлен системой.")
            return
        }
        receive(frame)
    }

    func receive(_ frame: CVPixelBuffer, submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped else { return }
        guard CVPixelBufferGetWidth(frame) == target.width, CVPixelBufferGetHeight(frame) == target.height
        else { event("Размер экрана изменился."); return }
        last = frame
        paint(submit: submit)
    }

    private func paint(submit: (MTLCommandBuffer) -> Void = { $0.commit() }) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !stopped, let buffer = last else { return }
        guard inFlight < 2 else { pending = true; return }
        pending = false
        do {
            let (holder, texture) = try renderer.wrap(buffer)
            guard let drawable = surface.nextDrawable() else { throw Failure("Слой Metal недоступен.") }
            let cmd = try renderer.draw(texture, to: drawable.texture, options)
            cmd.addCompletedHandler { [weak self, holder, buffer] result in
                withExtendedLifetime((holder, buffer)) {}
                self?.work.async { [weak self] in
                    guard let self, !self.stopped else { return }
                    self.inFlight -= 1
                    if let error = result.error { self.event(error.localizedDescription); return }
                    if self.pending { self.paint() }
                }
            }
            // WindowServer may skip the initial presentation even after a
            // successful GPU submission. Retry the freshest frame if idle.
            if !notified {
                drawable.addPresentedHandler { [weak self] shown in
                    let didShow = shown.presentedTime > 0
                    self?.work.async { [weak self] in
                        guard let self, !self.stopped, !self.notified else { return }
                        if didShow {
                            self.notified = true
                            self.event(nil)
                        } else {
                            self.work.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                                guard let self, !self.notified else { return }
                                self.paint()
                            }
                        }
                    }
                }
            }
            cmd.present(drawable)
            inFlight += 1
            submit(cmd)
        } catch {
            stopped = true
            event(error.localizedDescription)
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

    func start(_ callback: @escaping @MainActor (String?) -> Void) async throws {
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
                guard Target.locate()?.0 == self.target else { callback("TYPEC отключён."); return }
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

    func stop() {
        ended = true
        feed?.end()
        glass?.orderOut(nil)
        glass?.close()
        glass = nil
        if let stream { stream.stopCapture(completionHandler: { _ in }) }
        stream = nil
        feed = nil
    }
}
