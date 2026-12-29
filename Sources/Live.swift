import AppKit
import ScreenCaptureKit
import CoreMedia
import QuartzCore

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
    case allowResume, userStopped, permissionDenied, unconfirmed

    init(_ error: Error) {
        let reason = error as NSError
        if error is UnconfirmedStop {
            self = .unconfirmed
        } else if reason.domain == SCStreamError.errorDomain {
            switch SCStreamError.Code(rawValue: reason.code) {
            case .userStopped: self = .userStopped
            case .userDeclined: self = .permissionDenied
            default: self = .allowResume
            }
        } else {
            self = .allowResume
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

    static func captureInterval(for refresh: Int) -> CMTime {
        // Follow the display directly unless its mode exceeds the capture cap.
        refresh <= 120 ? .zero : CMTime(value: 1, timescale: 120)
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
        let sink = makeFeed(layer, generation: generation)
        let stream = SCStream(filter: filter, configuration: config, delegate: sink)
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.work)
        self.feed = sink
        self.stream = stream
        if generation == 0 { glass?.orderFrontRegardless() }
        try await stream.startCapture()
        if ended { try? await stream.stopCapture() }
    }

    private func makeFeed(_ layer: CALayer, generation: UInt64) -> Feed {
        Feed(renderer, layer, target, options, streamStopped: { [weak self] error in
            DispatchQueue.main.async {
                guard let self, !self.ended, self.streamGeneration == generation else { return }
                self.callback?(error)
            }
        }) { [weak self] error in
            DispatchQueue.main.async {
                self?.frameReady(error, generation: generation)
            }
        }
    }

    private func frameReady(_ error: Error?, generation: UInt64) {
        guard !ended, visibility.permits(generation) else { return }
        if let error {
            callback?(error)
            return
        }
        guard Target.available().contains(target) else {
            callback?(Failure("The selected display changed."))
            return
        }
        recoveryTimeout?.cancel()
        recoveryTimeout = nil
        guard !ready else { return }
        ready = true
        callback?(nil)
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
            do { try await Task.sleep(for: .seconds(6), clock: .suspending) } catch { return }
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
                try await Task.sleep(for: .milliseconds(120), clock: .suspending)
                guard !self.ended, self.visibility.permits(stamp) else { return }
                guard try await self.stopRetiredStream(), self.visibility.permits(stamp) else { return }
                try await self.openStream(stamp)
            } catch {
                guard !self.ended, self.visibility.permits(stamp) || StopDisposition(error) != .allowResume else { return }
                self.callback?(error)
            }
        }
    }

    private func stopRetiredStream() async throws -> Bool {
        guard let stream, let feed else { return true }
        guard feed.beginReplacement() else { return false }
        do {
            try await stream.stopCapture()
        } catch {
            // If stopping failed, the user may have revoked capture.
            if StopDisposition(error) != .allowResume { throw error }
            throw UnconfirmedStop()
        }
        self.stream = nil
        guard !ended, feed.finishReplacement() else { return false }
        streamGeneration = nil
        self.feed = nil
        return true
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
