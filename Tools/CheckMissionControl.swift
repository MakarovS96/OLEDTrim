// Real-display regression. Run with Tools/check-mission-control.sh.
// The operator enters and leaves Mission Control once at READY. No input is synthesized.
import AppKit
import QuartzCore
import ScreenCaptureKit

// ScreenCaptureKit displayTime is in host ticks. Keep the conversion
// separate from callback time so delayed delivery can be measured.
private let timebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

private func displayNS(_ value: Any?) -> UInt64 {
    guard let ticks = value as? UInt64 else { return 0 }
    return UInt64(Double(ticks) * Double(timebase.numer) / Double(timebase.denom))
}

private let start = ProcessInfo.processInfo.systemUptime
private var now: TimeInterval { ProcessInfo.processInfo.systemUptime - start }

private func log(_ line: String) {
    print(String(format: "+%.3f %@", now, line))
    fflush(stdout)
}

private enum Issue: Error {
    case permission, app, display, glass, transitionMissing, background, card, obstructed, buffer
    case invalidReference, noCorrection, drift, residual, timing
}

private func wait(until time: TimeInterval) async throws {
    let remaining = time - now
    if remaining > 0 { try await Task.sleep(nanoseconds: UInt64(remaining * 1e9)) }
}

// Two disjoint 352 × 96 pt test areas and one strip outside the area being cleared.
// The strip normally moves on every window change. With --static-strip, closing
// a card leaves the backdrop untouched. Opening B always moves the strip.
private let width = 704, height = 160
private let dark = NSColor(white: 0.12, alpha: 1)
private enum Side: String { case left = "A", right = "B" }

private final class Pattern: NSView {
    var side: Side?
    var phase = 0 { didSet { needsDisplay = true } }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        dark.setFill()
        bounds.fill()
        func label(_ text: String, _ x: Int, _ y: Int, _ size: CGFloat) {
            (text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor(white: 0.91, alpha: 1)
            ])
        }
        if let side {
            for (index, size) in [17.0, 14.0, 11.0].enumerated() {
                label("OLEDTrim \(side.rawValue) · Aa Bb 0123 · Текст", 16, 65 - 27 * index, size)
            }
            NSColor.white.setFill()
            for i in 0..<6 { NSRect(x: 315, y: 14 + i * 12, width: 22, height: 1 + i % 3).fill() }
        } else {
            // 16 pt of padding all around the sampled area.
            label("Live \(phase) · OLEDTrim", 24 + phase * 176, 24, 14)
        }
    }
}

#if LIVE_COMPARISON
// Sparse text for two consecutive short measurements. This process
// only draws the backdrop. The probe excludes its own windows from capture.
private final class Samples: NSView {
    override var isOpaque: Bool { true }
    var rightOffset: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        dark.setFill()
        bounds.fill()
        for column in 0..<2 {
            let x = floor(bounds.width * (column == 0 ? 0.10 : 0.56))
            for (row, size) in [24, 18, 16, 14, 13, 12, 11].enumerated() {
                let y = floor(bounds.midY) + CGFloat(3 - row) * 40 + (column == 1 ? rightOffset : 0)
                let label = column == 0 ? "Aa Bb EH 808 · White on black" : "0123456789 · Thin lines II ll"
                (label as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
                    .font: NSFont.systemFont(ofSize: CGFloat(size)),
                    .foregroundColor: NSColor(white: column == 0 ? 0.96 : 0.70, alpha: 1)
                ])
            }
        }
    }
}
#endif

#if LIVE_COMPARISON
// Use presentation timestamps, including on displays where a move spans a
// fractional number of refreshes. Never issue a burst after a missed callback.
private struct MoveClock {
    let rate: Int
    private var origin: Double?
    private var slot = 0
    private(set) var missed = 0

    init(rate: Int) { self.rate = rate }

    mutating func advance(to timestamp: Double, period: Double) -> Bool {
        guard let origin else { origin = timestamp; return false }
        // Place each request on the refresh closest to its ideal time.
        let next = Int((timestamp - origin + period / 2) * Double(rate) + 1e-8)
        guard next > slot else { return false }
        missed += next - slot - 1
        slot = next
        return true
    }
}

@MainActor
private final class WindowMotion: NSObject {
    private let card: NSPanel
    private let origin: NSPoint
    private var clock: MoveClock
    private var times: [Double] = []
    private var pending = false
    private var offsetsUS: [Int] = []
    private var began: Double?
    private let steps = 300

    init(card: NSPanel, rate: Int) {
        self.card = card
        origin = card.frame.origin
        clock = MoveClock(rate: rate)
        super.init()
        times.reserveCapacity(steps)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard times.count < steps else { return }
        if began == nil { began = now }
        let period = link.targetTimestamp - link.timestamp
        guard !pending, period > 0, clock.advance(to: link.targetTimestamp, period: period) else { return }
        guard windowPhase > 0 else { return move() }
        let callback = now
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + period * windowPhase) { [weak self] in
            guard let self, self.pending else { return }
            self.pending = false
            self.offsetsUS.append(Int(((now - callback) * 1e6).rounded()))
            self.move()
        }
    }

    private func move() {
        let tick = times.count + 1
        // Five traversals, each with 60 positions regardless of refresh rate.
        let offset = (60 - abs(tick % 120 - 60)) * 352
        times.append(now)
        card.setFrameOrigin(NSPoint(x: origin.x + (CGFloat(offset) / 60).rounded(), y: origin.y))
    }

    func run() async throws -> (steps: Int, stop: Double) {
        guard let screen = card.screen else { throw Issue.display }
        let refresh = max(1, screen.maximumFramesPerSecond)
        guard clock.rate <= refresh else { throw Issue.timing }
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        let hz = Float(refresh)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(clock.rate), maximum: hz, preferred: hz)
        link.add(to: .main, forMode: .common)
        defer { pending = false; link.invalidate() }
        let timeout = now + Double(steps) / Double(clock.rate) + 2
        // Only the display link moves the window. The watchdog also handles
        // unplugging the screen while its display link is suspended.
        while times.count < steps {
            guard now < timeout else { throw Issue.timing }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let began, let stop = times.last else { throw Issue.timing }
        log("moving rate=\(clock.rate) uptime=\(start + began)")
        log(String(format: "stopped uptime=%.6f duration=%.3f requestedHz=%.2f",
                   start + stop, stop - began, Double(steps) / (stop - began)))
        log("displayHz=\(refresh) missedSlots=\(clock.missed) positions=\(times.count)")
        log("requestedPhase=\(windowPhase)")
        for (i, offset) in offsetsUS.enumerated() { print("OFFSET_US", i + 1, offset) }
        for (i, time) in times.enumerated() { print("MOVE", i + 1, start + time) }
        return (steps, stop)
    }
}

// Measure the composited marker independently of the renderer. Only retain
// callback times and pixel counts from the verified test crop.
private final class LatencyObserver: NSObject, SCStreamOutput {
    struct Sample {
        let time: Double
        var displayed: UInt64 = 0
        var callback: UInt64 { UInt64((start + time) * 1e9) }
        var bright = [0, 0]
        var rightEdge = -1
        var colored = [0, 0]
    }
    private let lock = NSLock()
    private var samples: [Sample] = []
    var trackWindow = false

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        var frame = Sample(time: now)
        guard type == .screen, sample.isValid,
              let entries = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let code = entries.first?[.status] as? Int, SCFrameStatus(rawValue: code) == .complete,
              let buffer = sample.imageBuffer,
              CVPixelBufferGetWidth(buffer) == width * 2, CVPixelBufferGetHeight(buffer) == height * 2,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        frame.displayed = displayNS(entries.first?[.displayTime])
        if trackWindow {
            // The rightmost white bar on the card is above the stationary strip.
            for y in 32..<192 {
                let row = (base + y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
                for x in stride(from: width * 2 - 1, through: 0, by: -1) where row[x*4+1] > 200 {
                    frame.rightEdge = max(frame.rightEdge, x)
                    break
                }
            }
            if frame.rightEdge >= 0 { lock.withLock { samples.append(frame) } }
            return
        }
        for y in 32..<(height * 2) {
            let row = (base + y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
            for x in 16..<(width * 2 - 16) {
                let b = Int(row[x*4]), g = Int(row[x*4+1]), r = Int(row[x*4+2])
                let side = x / width
                if g > 160 { frame.bright[side] += 1 }
                if abs(g-r) > 10 && abs(g-b) > 10 { frame.colored[side] += 1 }
            }
        }
        lock.withLock { samples.append(frame) }
    }

    func verifyWindow(steps: Int, rate: Int) throws {
        let frames = lock.withLock { samples }
        guard let first = frames.first, let last = frames.last else { throw Issue.timing }
        var previous = first.rightEdge
        var changes = [Double]()
        for sample in frames where abs(sample.rightEdge - previous) > 3 {
            changes.append(sample.time)
            previous = sample.rightEdge
        }
        guard let begin = changes.first, let end = changes.last, end > begin else { throw Issue.timing }
        for sample in frames { print("MARKER", sample.displayed, sample.callback, sample.rightEdge) }
        let fps = Double(changes.count - 1) / (end - begin)
        log(String(format: "frames=%d observedMoves=%d expectedMoves=%d observedHz=%.2f",
                   frames.count, changes.count, steps, fps))
        guard abs(last.rightEdge - first.rightEdge - width) <= 3,
              changes.count * 100 >= steps * 95, changes.count <= steps,
              abs(fps - Double(rate)) <= Double(rate) * 0.06 else { throw Issue.timing }
    }

    func verify(_ moves: [Double], burst: Double, stop: Double) throws {
        let frames = lock.withLock { samples }
        var clear = [Double](), apply = [Double](), total = [Double]()
        let ends = moves.dropFirst() + [burst]
        for (i, requested) in moves.enumerated() {
            let side = i % 2, old = 1 - side
            let end = ends[ends.startIndex + i]
            let interval = frames.filter { $0.time >= requested && $0.time < end }
            guard let raw = interval.first(where: { $0.bright[side] > 700 }) else { throw Issue.timing }
            let cleared = interval.filter { $0.time >= raw.time && $0.bright[old] < 5 && $0.colored[old] < 5 }
            guard let removed = cleared.first, let ready = cleared.first(where: { $0.colored[side] > 1000 })
            else { throw Issue.noCorrection }
            // Log only after the stream has stopped. All times are uptime ns.
            print("EDIT", i, UInt64((start + moves[i]) * 1e9), raw.displayed, raw.callback,
                  removed.displayed, removed.callback, ready.displayed, ready.callback)
            clear.append(removed.time - raw.time)
            apply.append(ready.time - raw.time)
            total.append(ready.time - requested)
        }
        for (label, values) in [("oldEdges", clear), ("visibleToCorrection", apply), ("requestToCorrection", total)] {
            let sorted = values.sorted(), n = values.count
            let median = (sorted[(n-1)/2] + sorted[n/2]) / 2
            log(String(format: "%@ n=%d median=%.2f ms p95=%.2f ms", label, n, median * 1000,
                       sorted[(n*95-1)/100] * 1000))
        }
        // Allow the previous overlay 100 ms to clear at the start of motion.
        let moving = frames.filter { $0.time > burst + 0.1 && $0.time < stop && $0.bright.max()! > 700 }
        let sides = moving.map { $0.bright[0] > $0.bright[1] }
        let changes = zip(sides, sides.dropFirst()).filter { $0 != $1 }.count
        guard changes >= 60 else { throw Issue.timing }
        guard moving.allSatisfy({ $0.colored[0] + $0.colored[1] < 5 }) else { throw Issue.residual }
        guard let resumed = frames.first(where: {
            $0.time > stop && $0.colored[1] > 1000 && $0.bright[0] < 5 && $0.colored[0] < 5
        }) else { throw Issue.noCorrection }
        log(String(format: "motion changes=%d recovery=%.2f ms", changes, (resumed.time - stop) * 1000))
    }
}
#endif

private struct Window {
    let id: CGWindowID
    let pid: pid_t
    let level: Int
    let frame: CGRect

    init?(_ entry: [String: Any]) {
        guard let id = entry[kCGWindowNumber as String] as? CGWindowID,
              let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
              let level = entry[kCGWindowLayer as String] as? Int,
              let bounds = entry[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
        self.id = id
        self.pid = pid
        self.level = level
        self.frame = frame
    }
}

private func visibleWindows() throws -> [Window] {
    guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
        as? [[String: Any]] else { throw Issue.permission }
    return list.compactMap(Window.init)
}

private struct Frame {
    let raw: [UInt8]
    let composite: [UInt8]

    // All samples come from the same fixed 2x rectangle. Only counts are logged.
    func valid(_ side: Side?, phase: Int) throws -> Bool {
        var bright = [0, 0, 0], corrected = bright
        var residual = 0, weakResidual = 0, offEdge = 0, peak = 0
        let background = Int(raw[1])
        guard (8...96).contains(background) else { throw Issue.background }
        let stride = width * 2 * 4
        for y in 2..<(height * 2 - 2) {
            for x in 2..<(width * 2 - 2) {
                let i = y * stride + x * 4
                let region = y < 224 ? (x < width ? 0 : 1) : 2
                let active = region == 2 ? x / 352 == phase : (region == 0 ? side == .left : side == .right)
                guard raw[i + 3] == 255, composite[i + 3] == 255 else { throw Issue.invalidReference }
                if raw[i + 1] > 180 { bright[region] += 1 }
                var delta = 0
                for c in i...i+2 {
                    if !active && abs(Int(raw[c]) - background) > 3 { throw Issue.invalidReference }
                    delta = max(delta, abs(Int(composite[c]) - Int(raw[c])))
                }
                if !active {
                    if delta > 3 { residual += 1 }
                    else if delta > 0 { weakResidual += 1 }
                    peak = max(peak, delta)
                } else if delta > 3 {
                    corrected[region] += 1
                    let edge = [-stride, -4, 4, stride].contains {
                        abs(Int(raw[i + 1]) - Int(raw[i + 1 + $0])) > 2
                    }
                    if !edge { offEdge += 1 }
                }
            }
        }
        log("A/B/strip phase=\(phase) bright=\(bright) corrected=\(corrected) residual=\(residual) weak1to3=\(weakResidual) peak=\(peak) offEdge=\(offEdge)")
        guard bright[2] > 100, side != .left || bright[0] > 600, side != .right || bright[1] > 600
        else { throw Issue.invalidReference }
        return residual == 0 && offEdge == 0 && corrected[2] > 100 &&
            (side != .left || corrected[0] > 300) && (side != .right || corrected[1] > 300)
    }

    // Quantization can vary at the same text edges. Compare the signed RGB
    // corrections at strong edges over all integer displacements up to 3 px.
    func checkAlignment(with other: Frame) throws {
        let row = width * 2 * 4
        var strong = [Int]()
        for y in 4..<(height * 2 - 4) {
            for x in 4..<(width * 2 - 4) {
                let i = y * row + x * 4
                if (i...i+2).contains(where: { abs(Int(raw[$0]) - Int(composite[$0])) > 8 }) {
                    strong.append(i)
                }
            }
        }
        guard strong.count > 300 else { throw Issue.noCorrection }
        var best = Int.max, second = Int.max, dx = 0, dy = 0
        for y in -3...3 {
            for x in -3...3 {
                let offset = y * row + x * 4
                var error = 0
                for i in strong {
                    for j in i...i+2 {
                        let before = Int(composite[j]) - Int(raw[j])
                        let after = Int(other.composite[j + offset]) - Int(other.raw[j + offset])
                        error += abs(before - after)
                    }
                }
                if error < best {
                    second = best
                    best = error
                    dx = x
                    dy = y
                } else {
                    second = min(second, error)
                }
            }
        }
        log("strong=\(strong.count) shiftPixels=\(dx),\(dy) error=\(best) runnerUp=\(second)")
        guard dx == 0, dy == 0, best < second else { throw Issue.drift }
    }
}

@MainActor
private final class Probe {
    private let pid: pid_t
    private let displayID: CGDirectDisplayID
    private let display, area, outer, panelFrame: CGRect
    private let background: NSPanel
    private let strip: Pattern
    private let staticStrip: Bool
    private var card: NSPanel?
    private var closed: Set<CGWindowID> = []
    private var glass: CGWindowID = 0

    private static func targetApp() throws -> NSRunningApplication {
        #if LIVE_COMPARISON
        if CommandLine.arguments.contains("--comparison") {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "local.oledtrim.tilesprobe")
            guard apps.count == 1, let app = apps.first, let url = app.bundleURL?.resolvingSymlinksInPath()
            else { throw Issue.app }
            let stage = url.deletingLastPathComponent()
            guard url.lastPathComponent == "OLEDTrim Tile Test.app",
                  stage.lastPathComponent.hasPrefix("OLEDTrimTiles."),
                  ["/tmp", "/private/tmp"].contains(stage.deletingLastPathComponent().path)
            else { throw Issue.app }
            return app
        }
        #endif
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "local.oledtrim.mac")
        guard apps.count == 1, let app = apps.first,
              app.bundleURL?.path == "/Applications/OLEDTrim.app" else { throw Issue.app }
        return app
    }

    init(staticStrip: Bool) throws {
        self.staticStrip = staticStrip
        let process = try Self.targetApp().processIdentifier
        pid = process
        let layers = try visibleWindows().filter { $0.pid == process && $0.level == 2 }
        guard layers.count == 1, let layer = layers.first else { throw Issue.glass }
        let screens = NSScreen.screens.filter {
            guard let id = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDisplayBounds(id.uint32Value) == layer.frame
        }
        guard screens.count == 1, let screen = screens.first, screen.backingScaleFactor == 2,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { throw Issue.display }
        displayID = number.uint32Value
        display = CGDisplayBounds(displayID)
        guard CGDisplayIsBuiltin(displayID) == 0, CGDisplayIsInMirrorSet(displayID) == 0,
              CGDisplayRotation(displayID) == 0, display.width > 760, display.height > 240 else { throw Issue.display }
        area = CGRect(x: floor(display.midX) - 352, y: floor(display.midY) - 80, width: CGFloat(width), height: CGFloat(height))
        outer = area.insetBy(dx: -16, dy: -16)
        panelFrame = CGRect(x: screen.frame.minX + outer.minX - display.minX,
                            y: screen.frame.maxY - outer.maxY + display.minY, width: outer.width, height: outer.height)
        strip = Pattern(frame: CGRect(origin: .zero, size: panelFrame.size))
        background = Self.panel(panelFrame, strip)
    }

    private static func panel(_ frame: CGRect, _ pattern: NSView) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = true
        panel.backgroundColor = dark
        panel.ignoresMouseEvents = true
        panel.isMovable = false
        panel.hasShadow = false
        panel.canHide = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.level = NSWindow.Level(rawValue: 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentView = pattern
        return panel
    }

    #if LIVE_COMPARISON
    static func showSamples(moving: Bool) async throws {
        let screens = NSScreen.screens.filter { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { return false }
            return CGDisplayIsBuiltin(id) == 0 && CGDisplayIsActive(id) != 0 &&
                CGDisplayIsInMirrorSet(id) == 0 && CGDisplayRotation(id) == 0
        }
        guard screens.count == 1, let screen = screens.first,
              screen.frame.width >= 960, screen.frame.height >= 480 else { throw Issue.display }
        let view = Samples(frame: NSRect(origin: .zero, size: screen.frame.size))
        let backdrop = panel(screen.frame, view)
        defer { backdrop.close() }
        backdrop.ignoresMouseEvents = false
        backdrop.collectionBehavior = [.transient, .ignoresCycle]
        let close = NSButton(title: "Close Samples", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        close.frame = NSRect(x: view.bounds.maxX - 160, y: view.bounds.maxY - 84, width: 144, height: 36)
        view.addSubview(close)
        backdrop.orderFrontRegardless()
        guard backdrop.screen == screen, backdrop.frame == screen.frame else { throw Issue.display }
        let mode = moving ? "moving" : "static"
        log("READY \(mode) samples for 45 seconds on \(screen.localizedName)")
        let start = now
        if moving {
            // Leave the left column still. Move the right by 4 pt per tick
            // so capture keeps delivering new frames throughout both runs.
            for tick in 1...1350 {
                try await wait(until: start + Double(tick) / 30)
                view.rightOffset = CGFloat(60 - abs(tick % 60 - 30) * 4)
                view.needsDisplay = true
            }
        } else {
            try await wait(until: start + 45)
        }
    }
    #endif

    private func show(_ side: Side) {
        let frame = CGRect(x: panelFrame.minX + 16 + (side == .left ? 0 : 352),
                           y: panelFrame.maxY - 16 - 96, width: 352, height: 96)
        let pattern = Pattern(frame: CGRect(origin: .zero, size: frame.size))
        pattern.side = side
        let panel = Self.panel(frame, pattern)
        card = panel
        strip.phase = side == .left ? 0 : 2
        panel.orderFrontRegardless()
        log("shown \(side.rawValue) id=\(panel.windowNumber)")
    }

    private func closeCard() {
        guard let card else { return }
        let id = CGWindowID(card.windowNumber)
        card.orderOut(nil)
        card.close()
        self.card = nil
        closed.insert(id)
        if !staticStrip { strip.phase += 1 }
        log("closed id=\(id)")
    }

    func cleanup() {
        card?.close()
        background.close()
    }

    private func layer(in windows: [Window]) throws -> CGWindowID? {
        let layers = windows.filter { $0.pid == pid && $0.level == 2 }
        guard layers.count <= 1, layers.allSatisfy({ $0.frame == display }) else { throw Issue.glass }
        return layers.first?.id
    }

    // Check ordering before and after every sample. A closed card still on screen,
    // a missing backdrop, or another window over our crop invalidates the measurement.
    private func scene() throws -> [Window] {
        guard CGPreflightScreenCaptureAccess() else { throw Issue.permission }
        let windows = try visibleWindows()
        guard try layer(in: windows) == glass else { throw Issue.glass }
        guard let index = windows.firstIndex(where: {
            $0.pid == getpid() && $0.id == CGWindowID(background.windowNumber) && $0.frame == outer
        }) else { throw Issue.background }
        let relevant = windows[...index].filter { $0.frame.intersects(area.insetBy(dx: -2, dy: -2)) }
        guard relevant.first?.id == glass else { throw Issue.obstructed }
        let own = relevant.filter { $0.pid == getpid() }
        guard own.count == (card == nil ? 1 : 2), relevant.count == own.count + 1,
              !windows.contains(where: { $0.pid == getpid() && closed.contains($0.id) }) else { throw Issue.card }
        if let card, own.first?.id != CGWindowID(card.windowNumber) { throw Issue.card }
        return relevant
    }

    // Never ask for desktop pixels. The allowlist contains only our opaque test
    // windows and, for the composite, the verified foreground OLEDTrim layer.
    private func captureSetup(_ overlay: Bool) async throws -> (SCContentFilter, SCStreamConfiguration) {
        let expected = try scene().filter { overlay || $0.pid == getpid() }
        let available = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let slot = available.displays.first(where: { $0.displayID == displayID && $0.frame == display })
        else { throw Issue.display }
        let allowed = try expected.map { item -> SCWindow in
            guard let found = available.windows.first(where: {
                $0.windowID == item.id && $0.isOnScreen && $0.owningApplication?.processID == item.pid &&
                $0.windowLayer == item.level && $0.frame == item.frame
            }) else { throw Issue.obstructed }
            return found
        }
        let filter = SCContentFilter(display: slot, including: allowed)
        filter.includeMenuBar = false
        let config = SCStreamConfiguration()
        config.sourceRect = area.offsetBy(dx: -display.minX, dy: -display.minY)
        config.width = width * 2
        config.height = height * 2
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        config.captureResolution = .best
        config.colorSpaceName = CGColorSpace.displayP3
        _ = try scene()
        return (filter, config)
    }

    #if LIVE_COMPARISON
    private func moveWindow(rate: Int) async throws {
        show(.left)
        guard let card else { throw Issue.card }
        let motion = WindowMotion(card: card, rate: rate)
        try await wait(until: now + 0.8)
        let initial = try await readFrame(since: now)
        guard try initial.valid(.left, phase: 0) else { throw Issue.noCorrection }
        let observe = ProcessInfo.processInfo.environment["OLEDTRIM_NO_OBSERVER"] != "1"
        log("motionObserver=\(observe ? "on" : "off")")
        let sink = LatencyObserver()
        sink.trackWindow = true
        let queue = DispatchQueue(label: "OLEDTrim.motion", qos: .userInteractive)
        var stream: SCStream?
        if observe {
            let (filter, config) = try await captureSetup(true)
            // A second throttle can discard positions visible for only one refresh.
            config.minimumFrameInterval = .zero
            let observer = SCStream(filter: filter, configuration: config, delegate: nil)
            try observer.addStreamOutput(sink, type: .screen, sampleHandlerQueue: queue)
            try await observer.startCapture()
            stream = observer
        }
        let steps: Int
        do {
            try await wait(until: now + 0.3)
            let result = try await motion.run()
            steps = result.steps
            let stop = result.stop
            try await wait(until: stop + 0.65)
            let settled = try await readFrame(since: stop)
            guard try settled.valid(.right, phase: 0) else { throw Issue.residual }
        } catch {
            try? await stream?.stopCapture()
            throw error
        }
        try await stream?.stopCapture()
        queue.sync {}
        guard try await verifyClosure() else { throw Issue.residual }
        if observe {
            try sink.verifyWindow(steps: steps, rate: rate)
        } else {
            log("positions unobserved, stationary and closure checks only")
        }
    }

    private func observe() async throws {
        strip.phase = 3
        try await wait(until: now + 0.8)
        let (filter, config) = try await captureSetup(true)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        let sink = LatencyObserver()
        let queue = DispatchQueue(label: "OLEDTrim.observer", qos: .userInteractive)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        var moves = [Double]()
        let burst, stop: Double
        do {
            try await wait(until: now + 0.5)
            let extended = ProcessInfo.processInfo.environment["OLEDTRIM_EDITS"] == "100"
            for n in 0..<(extended ? 100 : 32) {
                _ = try scene()
                moves.append(now)
                strip.phase = n.isMultiple(of: 2) ? 0 : 3
                try await wait(until: now + (extended ? 0.210 : 0.535))
            }
            _ = try scene()
            burst = now
            for tick in 0..<120 {
                try await wait(until: burst + Double(tick) / 30)
                strip.phase = tick.isMultiple(of: 2) ? 0 : 3
            }
            stop = now
            try await wait(until: now + 0.68)
            _ = try scene()
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        try await stream.stopCapture()
        queue.sync {}
        try sink.verify(moves, burst: burst, stop: stop)
    }
    #endif

    private func capture(_ overlay: Bool) async throws -> [UInt8] {
        let (filter, config) = try await captureSetup(overlay)
        let sample = try await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config)
        _ = try scene()
        guard let buffer = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetWidth(buffer) == config.width, CVPixelBufferGetHeight(buffer) == config.height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw Issue.buffer }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw Issue.buffer }
        let row = config.width * 4
        var bytes = [UInt8](repeating: 0, count: row * config.height)
        bytes.withUnsafeMutableBytes { destination in
            for j in 0..<config.height {
                memcpy(destination.baseAddress! + j * row, base + j * CVPixelBufferGetBytesPerRow(buffer), row)
            }
        }
        return bytes
    }

    private func readFrame(since event: TimeInterval) async throws -> Frame {
        let image = try await capture(true)
        log(String(format: "glass=%u phase=%d sampleAfter=%.3f", glass, strip.phase, now - event))
        return Frame(raw: try await capture(false), composite: image)
    }

    private func transition() async throws {
        log("READY enter Mission Control once and return to this desktop")
        var hidden = false
        let deadline = now + 60
        while now < deadline {
            try await wait(until: now + 0.06)
            let id = try layer(in: visibleWindows())
            if !hidden && id == nil {
                hidden = true
                log("glass visible=false id=\(glass)")
            } else if hidden, let id {
                log("glass visible=true id=\(id) previous=\(glass)")
                glass = id
                return
            } else if let id, id != glass {
                throw Issue.transitionMissing
            }
        }
        throw Issue.transitionMissing
    }

    private func verifyClosure() async throws -> Bool {
        closeCard()
        let closedAt = now
        var clean = true
        for delay in [0.65, 3.0] {
            try await wait(until: closedAt + delay)
            let frame = try await readFrame(since: closedAt)
            guard now - closedAt < delay + 0.75 else { throw Issue.timing }
            if try !frame.valid(nil, phase: strip.phase) {
                if delay == 3 { throw Issue.residual }
                clean = false
            }
        }
        return clean
    }

    func run(control: Bool) async throws {
        guard let id = try layer(in: visibleWindows()) else { throw Issue.glass }
        glass = id
        #if LIVE_COMPARISON
        if let rate = windowRate {
            log("mode=moving-window rate=\(rate) pid=\(pid) display=\(displayID) glass=\(glass)")
            background.orderFrontRegardless()
            return try await moveWindow(rate: rate)
        }
        #endif
        let mode = arguments.contains("--observe") ? "observe" : (control ? "control" : "mission")
        log("mode=\(mode) staticStrip=\(staticStrip) pid=\(pid) display=\(displayID) glass visible=true id=\(glass)")
        background.orderFrontRegardless()
        #if LIVE_COMPARISON
        if arguments.contains("--observe") { return try await observe() }
        #endif
        show(.left)
        let startedAt = now
        try await wait(until: startedAt + 1.6)
        let before = try await readFrame(since: startedAt)
        guard try before.valid(.left, phase: 0) else { throw Issue.noCorrection }

        if !control { try await transition() }
        let returnedAt = now
        try await wait(until: returnedAt + 1.8)
        let after = try await readFrame(since: returnedAt)
        guard try after.valid(.left, phase: 0) else { throw Issue.noCorrection }
        try before.checkAlignment(with: after)
        if staticStrip {
            // Replicate the original stationary card's last sample just before dismissal.
            try await wait(until: returnedAt + 2.8)
            let settled = try await readFrame(since: returnedAt)
            guard try settled.valid(.left, phase: 0) else { throw Issue.noCorrection }
            try before.checkAlignment(with: settled)
        }

        let cleanA = try await verifyClosure()
        show(.right)
        let movedAt = now
        try await wait(until: movedAt + 1.6)
        let moved = try await readFrame(since: movedAt)
        guard try moved.valid(.right, phase: 2) else { throw Issue.noCorrection }
        let cleanB = try await verifyClosure()
        guard cleanA && cleanB else { throw Issue.residual }
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
var allowed = ["--control", "--static-strip"]
#if LIVE_COMPARISON
allowed += ["--comparison", "--observe"]
let windowRate: Int?
let windowPhase: Double
if arguments == ["--check-timing"] {
    for hz in [30, 50, 59.94, 60, 75, 90, 120, 144, 165, 240, 360] {
        for rate in [30, 60] where Double(rate) <= hz + 0.1 {
            var clock = MoveClock(rate: rate)
            var ticks = [Int]()
            for i in 0...Int((hz * 5).rounded()) {
                if clock.advance(to: 100 + Double(i) / hz, period: 1 / hz) { ticks.append(i) }
            }
            let period = hz / Double(rate)
            guard ticks.count == rate * 5, clock.missed == 0,
                  zip(ticks, ticks.dropFirst()).allSatisfy({ (a,b) in
                      (Int(floor(period))...Int(ceil(period))).contains(b - a)
                  }) else { log("FAIL timing \(hz) Hz at \(rate) moves/s"); exit(1) }
        }
    }
    var delayed = MoveClock(rate: 60)
    guard !delayed.advance(to: 0, period: 1.0 / 60), delayed.advance(to: 0.05, period: 1.0 / 60),
          !delayed.advance(to: 0.05, period: 1.0 / 60), delayed.missed == 2 else { exit(1) }
    log("PASS display timing and missed callbacks")
    exit(0)
}
if arguments.contains("--moving-window") {
    let options = arguments.filter { $0 != "--comparison" }
    guard options.count == 2 || (options.count == 4 && options[2] == "--phase"),
          options.first == "--moving-window", let rate = Int(options[1]), [30, 60].contains(rate),
          let phase = Double(options.count == 4 ? options[3] : "0"), (0..<1).contains(phase) else {
        log("Usage: check-mission-control.sh [--comparison] --moving-window 30|60 [--phase 0..<1]")
        exit(2)
    }
    windowRate = rate
    windowPhase = phase
    allowed += options
} else {
    windowRate = nil
    windowPhase = 0
}
if arguments == ["--samples"] || arguments == ["--moving-samples"] {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        do { try await Probe.showSamples(moving: arguments == ["--moving-samples"]) }
        catch { log("FAIL samples \(error)"); exit(1) }
        app.terminate(nil)
    }
    app.run()
    exit(0)
}
#endif
guard arguments.allSatisfy({ allowed.contains($0) }) else {
    log("Usage: check-mission-control.sh " + allowed.map { "[\($0)]" }.joined(separator: " "))
    exit(2)
}
guard CGPreflightScreenCaptureAccess() else {
    log("STOP no existing screen access")
    exit(2)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
Task { @MainActor in
    do {
        let probe = try Probe(staticStrip: arguments.contains("--static-strip") || arguments.contains("--moving-window"))
        defer { probe.cleanup() }
        try await probe.run(control: arguments.contains("--control"))
        log("PASS")
    } catch let error as Issue {
        log("FAIL \(error)")
        exit(1)
    } catch {
        log("FAIL capture error code=\((error as NSError).code)")
        exit(1)
    }
    app.terminate(nil)
}
app.run()
