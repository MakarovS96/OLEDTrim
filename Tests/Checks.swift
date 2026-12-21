import AppKit
import Metal
import ScreenCaptureKit

// Submit real Metal passes, but only over generated pixels. Odd dimensions
// exercise partial threadgroups at the right and bottom of the display.
func checkMotion(_ gpu: Renderer, horizontal: Bool = false) throws {
    let w = 193, h = 65
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,
        width: w, height: h, mipmapped: false)
    desc.storageMode = .shared
    desc.usage = [.shaderRead, .shaderWrite]
    let area = MTLRegionMake2D(0, 0, w, h)
    let mask = try MotionMask(gpu.device, width: w, height: h)
    var previous: MTLTexture?
    func pixel(_ x: Int, _ y: Int) -> Int { (y*w+x)*4 }
    func frame(_ ms: UInt64, _ dy: Int, split: Float = 0, reuse: Bool = false) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        for y in 0..<h {
            for x in 0..<w {
                let top = 12 + (x < 128 ? 0 : dy)
                let i = pixel(x, y)
                // The X-only pass needs vertical edges in both the static and moving tiles.
                let stroke = !horizontal || x == 10 || x == 111 || x % 32 == 0
                if stroke && (top..<top+8).contains(y) {
                    bytes[i] = 255; bytes[i+1] = 255; bytes[i+2] = 255
                }
                bytes[i+3] = 255
            }
        }
        guard let src = reuse ? previous : gpu.device.makeTexture(descriptor: desc),
              let dst = gpu.device.makeTexture(descriptor: desc) else { throw Failure("Motion textures") }
        if !reuse {
            bytes.withUnsafeBytes { src.replace(region: area, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w*4) }
        }
        let options = horizontal ? Options(offset: 0, pixels: 1, overlay: 1, split: split, horizontal: -0.14)
                                 : Options(offset: 0.14, pixels: 2, overlay: 1, split: split)
        let cmd = try gpu.draw(src, to: dst, options,
                               motion: mask, previous: previous, nowMS: ms)
        cmd.commit()
        cmd.waitUntilCompleted()
        if let error = cmd.error { throw error }
        previous = src
        bytes.withUnsafeMutableBytes { dst.getBytes($0.baseAddress!, bytesPerRow: w*4, from: area, mipmapLevel: 0) }
        return bytes
    }
    let first = try frame(0, 0)
    let still = try frame(250, 0)
    let moving = try frame(266, 8)
    let repeated = try frame(282, 8)
    let next = try frame(300, 16)
    // Timer redraws reuse the exact same source object, unlike a new capture
    // with identical pixels. They must expire the hold without resetting it.
    let held = try frame(549, 16, reuse: true)
    let settled = try frame(550, 16, reuse: true)
    let split = try frame(551, 16, split: 1)
    guard first.allSatisfy({ $0 == 0 }), still[pixel(160,12)+3] == 255,
          split[pixel(10,12)+3] == 0, split == settled.enumerated().map({ i, b in
              Float((i/4)%w) + 0.5 < Float(w)*0.5 ? 0 : b
          }), settled[pixel(192,28)+3] == 255
    else { throw Failure("Motion warm-up, recovery or split failed") }
    for output in [moving, repeated, next, held] {
        guard output[pixel(10,12)+3] == 255, output[pixel(111,12)+3] == 0,
              (0..<h).allSatisfy({ y in
                  output[pixel(128,y)..<pixel(w,y)].allSatisfy { $0 == 0 }
              }) else { throw Failure("Stale video pixels or lost static text") }
    }
    print("PASS: motion, adjacent guard, static text, 250 ms settle, split", horizontal ? "X 1x" : "Y 2x")
}

// The middle of each side of a white box isolates one axis even in a diagonal pass.
private func checkAxes(_ gpu: Renderer) throws {
    let w = 53, h = 37
    func pixel(_ x: Int, _ y: Int) -> Int { (y*w+x)*4 }
    var box = [UInt8](repeating: 0, count: w*h*4)
    for y in 0..<h {
        for x in 0..<w {
            let i = pixel(x, y)
            if (8...44).contains(x) && (8...28).contains(y) {
                box[i] = 255; box[i+1] = 255; box[i+2] = 255
            }
            box[i+3] = 255
        }
    }
    let left = pixel(8,18), right = pixel(44,18), top = pixel(32,8), bottom = pixel(32,28)
    let saturated = (0..<3).map { channel -> [UInt8] in
        var color = box
        for i in stride(from: 0, to: box.count, by: 4) where box[i] != 0 {
            for j in 0..<3 { color[i+j] = channel == j ? 64 : 0 }
        }
        return color
    }
    for scale: Float in [1, 2] {
        for x: Float in [-0.2, 0, 0.2] {
            for y: Float in [-0.2, 0, 0.2] {
                let options = Options(offset: y, pixels: scale, overlay: 1, horizontal: x)
                let output = try gpu.sample(box, w, h, options)
                let context = "X=\(x), Y=\(y), scale=\(scale)"
                if x == 0 && y == 0 && !output.allSatisfy({ $0 == 0 }) { throw Failure("Zero shift painted pixels") }
                // A 0.2 px shift leaves 80% or 60% of white in linear light.
                let dim = scale == 1 ? 231 : 203
                for (i, shift) in [(left,x), (right,-x), (top,y), (bottom,-y), (pixel(32,18),0)] {
                    if shift == 0 {
                        guard output[i+3] == 0 else { throw Failure("Unchanged pixel covered: \(context)") }
                    } else {
                        guard output[i+3] == 255, output[i] == output[i+2],
                              abs(Int(output[i]) - (shift > 0 ? dim : 255)) <= 2,
                              abs(Int(output[i+1]) - (shift > 0 ? 255 : dim)) <= 2
                        else { throw Failure("Wrong edge color at \(i/4): \(context)") }
                    }
                }
                var split = options
                split.split = 1
                let half = try gpu.sample(box, w, h, split)
                for i in half.indices {
                    let keep = (i/4)%w >= w/2
                    if half[i] != (keep ? output[i] : 0) { throw Failure("Split leaked at \(i/4): \(context)") }
                }
                // Include the corners: both neighboring axes can contribute to a diagonal sample.
                for color in saturated {
                    let masked = try gpu.sample(color, w, h, options)
                    guard masked.allSatisfy({ $0 == 0 }) else { throw Failure("Saturated RGB leak: \(context)") }
                }
            }
        }
    }
    print("PASS: X and Y signs, diagonal shifts, physical pixel scale, split and RGB mask at 1x and 2x")
}

@MainActor func runTests() throws {
    func expect(_ result: Bool, _ reason: String) throws {
        if !result { throw Failure(reason) }
    }
    var plan = CalibrationPlan()
    try expect(plan.step == .vertical && plan.selection == .init(), "Calibration did not start neutral")
    plan.choose(-14)
    plan.next()
    try expect(plan.step == .verticalFine && plan.candidates.contains(.init(y: -17)), "Vertical fine choices")
    plan.choose(-17)
    plan.next()
    try expect(plan.step == .horizontal && plan.candidates.allSatisfy { $0.y == -17 }, "Lost Y on X selection")
    plan.choose(14)
    plan.next()
    try expect(plan.step == .horizontalFine && plan.candidates.contains(.init(x: 11, y: -17)), "Horizontal fine choices")
    plan.choose(11)
    plan.next()
    plan.choose(0)
    try expect(plan.step == .review && plan.candidates.isEmpty &&
               plan.selection.horizontal == 0.11 && plan.selection.vertical == -0.17, "Review changed shifts")
    plan.back()
    plan.choose(35)
    plan.back()
    try expect(plan.current == 14 && plan.selection.y == -17, "Back did not restore coarse X")
    plan.next()
    try expect(plan.candidates.allSatisfy { abs($0.x) <= 35 }, "Fine choices exceeded slider bounds")
    plan.back()
    plan.back()
    try expect(plan.step == .verticalFine && plan.selection.x == 0, "Back left a stale X shift")
    print("PASS: calibration choices, fine tuning, review and back")
    let gpu = try Renderer()
    try checkAxes(gpu)
    try checkMotion(gpu)
    try checkMotion(gpu, horizontal: true)
    let w = 32, h = 16
    var stripe = [UInt8]()
    for y in 0..<h {
        let v: UInt8 = (4..<12).contains(y) ? 255 : 0
        for _ in 0..<w { stripe += [v,v,v,255] }
    }
    func at(_ x: Int, _ y: Int) -> Int { (y*w+x)*4 }
    let noChange = try gpu.sample(stripe,w,h,Options(offset: 0))
    try expect(noChange == stripe, "zero must pass through")
    let corrected = try gpu.sample(stripe,w,h,Options(offset: 0.16))
    let reversed = try gpu.sample(stripe,w,h,Options(offset: -0.16))
    let top = at(10,4), bottom = at(10,11)
    try expect(corrected[top] == corrected[top+2] && corrected[top] < corrected[top+1], "top edge should get greener")
    try expect(corrected[bottom] > corrected[bottom+1], "bottom edge should get magenta")
    try expect(reversed[top] > reversed[top+1] && reversed[bottom] < reversed[bottom+1], "reverse direction")
    let mask = try gpu.sample(stripe,w,h,Options(offset: 0.16,overlay: 1,split: 1))
    try expect(mask[at(4,4)+3] == 0 && mask[at(20,4)+3] == 255 && mask[at(20,7)+3] == 0, "split and transparency")
    let red = stripe.enumerated().map { $0.offset % 4 < 2 ? UInt8(0) : $0.element }
    let protected = try gpu.sample(red,w,h,Options(offset: 0.16))
    try expect(protected == red, "saturated edge must stay intact")
    // Computing chroma after interpolation used to paint adjacent black rows
    // red even when the source edge was entirely saturated.
    let cases: [(UInt8, Float)] = [(32, 0.35), (64, 0.14), (128, 0.14), (255, 0.04)]
    for (level, offset) in cases {
        for channel in 0..<3 {
            var color = stripe
            for i in stride(from: 0, to: stripe.count, by: 4) where stripe[i] != 0 {
                for j in 0..<3 { color[i+j] = j == channel ? level : 0 }
            }
            for shift in [offset, -offset] {
                let options = Options(offset: shift, pixels: 2, overlay: 1)
                let overlay = try gpu.sample(color, w, h, options)
                try expect(overlay.allSatisfy { $0 == 0 }, "Color leaked into mask at \(level), channel \(channel), shift \(shift)")
                let neutral = try gpu.sample(stripe, w, h, options)
                try expect(neutral[top+3] == 255 && neutral[bottom+3] == 255, "Lost neutral edge at \(shift)")
            }
        }
    }
    print("PASS: saturated RGB edges and neutral controls, both directions at 2x")

    var visibility = OverlayVisibility()
    let beforeHide = visibility.generation
    try expect(visibility.permits(beforeHide) && visibility.change(to: true) == nil, "Duplicate exposure")
    guard let hidden = visibility.change(to: false) else { throw Failure("Missed occlusion") }
    try expect(!visibility.permits(beforeHide) && !visibility.permits(hidden), "Drawing while occluded")
    guard let restored = visibility.change(to: true) else { throw Failure("Missed exposure") }
    try expect(visibility.permits(restored) && !visibility.permits(beforeHide), "Stale callback after exposure")
    print("PASS: overlay occlusion invalidates old callbacks")

    var retry = PresentationRetry()
    retry.invalidate()
    try expect(retry.presented(retry.revision, didShow: true) == .ready, "First presentation did not signal ready")
    retry.invalidate()
    let old = retry.revision
    try expect(retry.presented(old, didShow: false) == .retry, "Did not retry after initial success")
    try expect(retry.shouldRetry(old), "Missing retry for a dropped frame")
    retry.invalidate() // A newer frame or slider change arrived before the timer fired.
    let latest = retry.revision
    try expect(retry.presented(old, didShow: false) == .ignore, "Obsolete drop requested redraw")
    try expect(!retry.shouldRetry(old), "Replayed a superseded frame")
    try expect(retry.presented(latest, didShow: false) == .retry, "Dropped final frame ignored")
    try expect(retry.shouldRetry(latest) && retry.shouldRetry(latest), "New frame did not get its retry budget")
    try expect(!retry.shouldRetry(latest), "Unbounded retry on idle desktop")
    try expect(retry.presented(latest, didShow: true) == .ignore, "Duplicate ready callback")
    print("PASS: obsolete redraw suppressed, latest frame limited to two retries")
    for scale in [1, 2] {
        let image = TestStrip(scale: CGFloat(scale))
        try expect(image.pixelWidth == Int(TestStrip.size.width) * scale &&
                   image.pixelHeight == Int(TestStrip.size.height) * scale, "calibration image resolution")
        let test = try gpu.sample(image.original, image.pixelWidth, image.pixelHeight,
                                  Options(offset: 0.14, pixels: Float(scale)))
        let count = zip(test, image.original).filter { abs(Int($0.0)-Int($0.1)) > 3 }.count
        try expect(count > 250 * scale * scale && count < test.count/2, "calibration text: too little or too much change")
    }
    var buffer: CVPixelBuffer?
    let attributes: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                                     kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
    try expect(CVPixelBufferCreate(nil,4096,2560,kCVPixelFormatType_32BGRA,attributes as CFDictionary,&buffer) == kCVReturnSuccess, "CVPixelBuffer")
    let textures = try CaptureTextures(gpu.device)
    let (holder,src) = try textures.wrap(buffer!)
    let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,width:4096,height:2560,mipmapped:false)
    spec.usage = .shaderWrite
    spec.storageMode = .private
    guard let dst = gpu.device.makeTexture(descriptor: spec) else { throw Failure("Metal output unavailable") }
    var timings = [Double]()
    for _ in 0..<12 {
        let cmd = try gpu.draw(src, to: dst, Options(offset:0.14,overlay:1))
        cmd.commit()
        cmd.waitUntilCompleted()
        if let error = cmd.error { throw error }
        timings.append((cmd.gpuEndTime-cmd.gpuStartTime)*1000)
    }
    withExtendedLifetime((textures, holder, buffer)) {}
    print("Metal 4096x2560, synthetic buffer, median GPU ms:",timings.sorted()[6])
    try expect(Target.eligible(builtin: false, mirrored: false, active: true, rotation: 0), "external display")
    try expect(!Target.eligible(builtin: true, mirrored: false, active: true, rotation: 0), "built-in guard")
    try expect(!Target.eligible(builtin: false, mirrored: true, active: true, rotation: 0), "mirror guard")
    try expect(!Target.eligible(builtin: false, mirrored: false, active: false, rotation: 0), "inactive guard")
    for rotation: Double in [90, 180, 270] {
        try expect(!Target.eligible(builtin: false, mirrored: false, active: true, rotation: rotation), "rotation guard")
    }
    print("PASS: external display guard. Available displays:", Target.available().count)
    print("PASS. Synthetic frames only. No capture.")
}

private func blankFrame(_ target: Target, token: NSObject? = nil) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attrs: [String:Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                               kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String:Any]]
    guard CVPixelBufferCreate(nil, target.width, target.height, kCVPixelFormatType_32BGRA,
                              attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
          let blank = pixelBuffer else { throw Failure("Cannot create synthetic frame") }
    CVPixelBufferLockBaseAddress(blank, [])
    memset(CVPixelBufferGetBaseAddress(blank)!, 0, CVPixelBufferGetBytesPerRow(blank)*target.height)
    CVPixelBufferUnlockBaseAddress(blank, [])
    if let token { CVBufferSetAttachment(blank, "test-token" as CFString, token, .shouldNotPropagate) }
    return blank
}

// A retained attachment lets the test check which input backs the next draw
// without exposing or reading any pixel buffers from the live capture path.
private func checkPending(_ gpu: Renderer, _ layer: CAMetalLayer, _ target: Target, _ blank: CVPixelBuffer) throws {
    let feed = Feed(gpu, layer, target, Options(offset: 0.14, pixels: Float(target.scale), overlay: 1)) { _ in }
    defer { feed.end(); feed.work.sync {} }
    weak var newest: NSObject?
    let first: MTLCommandBuffer = try feed.work.sync {
        var held: [MTLCommandBuffer] = []
        feed.receive(blank) { held.append($0) }
        weak var dropped: NSObject?
        try autoreleasepool {
            let token = NSObject()
            dropped = token
            feed.receive(try blankFrame(target, token: token)) { held.append($0) }
        }
        guard dropped != nil else { throw Failure("Second frame was not queued") }
        try autoreleasepool {
            let token = NSObject()
            newest = token
            feed.receive(try blankFrame(target, token: token)) { held.append($0) }
        }
        guard held.count == 1, dropped == nil, newest != nil else { throw Failure("Pending frame was not replaced") }
        return held[0]
    }
    first.commit()
    first.waitUntilCompleted()
    if let error = first.error { throw error }
    // Drain the work enqueued by completion, then the pending GPU submission.
    feed.work.sync {}
    guard let fence = gpu.queue.makeCommandBuffer() else { throw Failure("Cannot drain pending draw") }
    fence.commit()
    fence.waitUntilCompleted()
    if let error = fence.error { throw error }
    let probe: MTLCommandBuffer? = feed.work.sync {
        var command: MTLCommandBuffer?
        feed.receive(blank) { command = $0 }
        return command
    }
    // Replacing "latestFrame" would drop the token unless the pending frame actually
    // became the source used for motion comparison by this probe.
    guard let probe, newest != nil else { throw Failure("Latest pending frame never reached Metal") }
    // Keep the capture queue occupied until Metal finishes. The prior input
    // should be free immediately, even with a fresh pending frame.
    try feed.work.sync {
        weak var waiting: NSObject?
        try autoreleasepool {
            let token = NSObject()
            waiting = token
            feed.receive(try blankFrame(target, token: token))
        }
        guard newest != nil, waiting != nil else { throw Failure("Missing in-flight input") }
        probe.commit()
        probe.waitUntilCompleted()
        if let error = probe.error { throw error }
        guard newest == nil, waiting != nil else { throw Failure("Previous input retained after Metal completion") }
    }
    print("PASS: latest pending frame reached Metal and prior input released while capture queue was busy")
}

// Observe real drawables on the feed queue. A skipped presentation can still
// report completion, so check visible output separately from the settling draw.
private final class SettleProbe: CAMetalLayer {
    var sourceLayer: CAMetalLayer?
    let afterHold = DispatchSemaphore(value: 0)
    private var deadline: DispatchTime?

    override func nextDrawable() -> (any CAMetalDrawable)? {
        guard let drawable = sourceLayer?.nextDrawable() else { return nil }
        if let deadline {
            if DispatchTime.now() >= deadline {
                drawable.addPresentedHandler { [afterHold] _ in afterHold.signal() }
            }
        } else {
            deadline = .now() + .milliseconds(Int(MotionMask.holdMS))
        }
        return drawable
    }
}

// Explicit integration check for a transparent, click-through panel. No TCC
// access: a blank texture is supplied by the test itself.
@MainActor func testPanel() throws {
    NSApp.setActivationPolicy(.accessory)
    func events(_ seconds: Double) {
        let until = Date(timeIntervalSinceNow: seconds)
        while Date() < until {
            if let event = NSApp.nextEvent(matching:.any, until:until, inMode:.default, dequeue:true) { NSApp.sendEvent(event) }
            NSApp.updateWindows()
        }
    }
    NSApp.finishLaunching()
    let available = Target.available()
    guard available.count == 1, let t = available.first, let screen = Target.screen(for: t.id)
    else { throw Failure("Panel test requires exactly one eligible external display") }
    let gpu = try Renderer()
    let layer = gpu.makeOverlayLayer()
    let panel = Glass(t, layer: layer)
    defer { panel.orderOut(nil); panel.close() }
    panel.orderFrontRegardless()
    events(0.2)
    guard panel.collectionBehavior.contains([.canJoinAllSpaces, .transient, .fullScreenAuxiliary, .ignoresCycle]),
          !panel.collectionBehavior.contains(.stationary) else {
        throw Failure("The overlay must hide in Mission Control and follow normal and full-screen Spaces.")
    }
    guard panel.frame == t.frame, panel.screen == screen, panel.ignoresMouseEvents,
          !panel.canBecomeKey, !panel.canBecomeMain, panel.isVisible,
          layer.drawableSize == CGSize(width: t.width,height: t.height),
          panel.occlusionState.contains(.visible) else {
        throw Failure("Unexpected overlay geometry: \(panel.frame), \(layer.drawableSize)")
    }
    let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format, width:t.width,height:t.height,mipmapped:false)
    spec.usage = .shaderRead
    spec.storageMode = .shared
    guard let source = gpu.device.makeTexture(descriptor: spec) else { throw Failure("Source unavailable") }
    let clear = [UInt8](repeating: 0, count: t.width*t.height*4)
    clear.withUnsafeBytes { source.replace(region: MTLRegionMake2D(0,0,t.width,t.height),mipmapLevel:0,withBytes:$0.baseAddress!,bytesPerRow:t.width*4) }
    let presented = DispatchSemaphore(value: 0)
    for _ in 0..<8 {
        guard let out = layer.nextDrawable() else { throw Failure("No drawable") }
        guard !out.texture.isFramebufferOnly, out.texture.pixelFormat == Renderer.format,
              out.texture.usage.isEmpty || out.texture.usage.contains(.shaderWrite)
        else { throw Failure("Metal layer does not support direct compute output") }
        let cmd = try gpu.draw(source, to:out.texture, Options(offset:0.14,pixels:Float(t.scale),overlay:1))
        out.addPresentedHandler { frame in
            if frame.presentedTime > 0 { presented.signal() }
        }
        cmd.present(out)
        cmd.commit()
        cmd.waitUntilCompleted()
        if let error = cmd.error { throw error }
        CATransaction.flush()
        events(0.04)
    }
    events(0.15)
    guard presented.wait(timeout: .now()) == .success else { throw Failure("No visible presentation") }
    print("PASS: presented transparent Metal layer only on",screen.localizedName,layer.drawableSize)
    let blank = try blankFrame(t)
    let options = Options(offset: 0.14, pixels: Float(t.scale), overlay: 1)
    let interrupted = Feed(gpu, layer, t, options) { _ in }
    interrupted.retire()
    guard interrupted.beginReplacement() else { throw Failure("Could not prepare a replacement") }
    interrupted.retire()
    guard !interrupted.beginReplacement() else { throw Failure("Duplicate stream replacement") }
    interrupted.stoppedWithError(NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userStopped.rawValue))
    guard !interrupted.finishReplacement(), interrupted.end() == .userStopped else {
        throw Failure("A replacement ignored Stop Sharing")
    }

    let old = Feed(gpu, layer, t, options) { _ in }
    let held: MTLCommandBuffer? = old.work.sync {
        var command: MTLCommandBuffer?
        old.receive(blank) { command = $0 }
        return command
    }
    guard let held else { throw Failure("No pre-occlusion command") }
    old.retire()
    panel.clearOverlay()
    try old.work.sync {
        var submitted = false
        weak var hidden: NSObject?
        try autoreleasepool {
            let token = NSObject()
            hidden = token
            old.receive(try blankFrame(t, token: token)) { _ in submitted = true }
        }
        guard !submitted, hidden == nil else { throw Failure("Hidden frame submitted or retained") }
    }
    guard old.beginReplacement(), old.finishReplacement() else {
        throw Failure("The old feed could not be retired")
    }
    let freshLayer = gpu.makeOverlayLayer()
    panel.install(freshLayer, for: t)
    held.commit()
    held.waitUntilCompleted()
    events(0.1)
    guard panel.contentView?.layer === freshLayer else { throw Failure("Old layer survived exposure") }
    let restored = DispatchSemaphore(value: 0)
    let probe = SettleProbe()
    probe.sourceLayer = freshLayer
    let feed = Feed(gpu, probe, t, options) { error in
        if error == nil { restored.signal() }
    }
    feed.work.sync { feed.receive(blank) }
    func received(_ signal: DispatchSemaphore) -> Bool {
        let deadline = DispatchTime.now() + .seconds(2)
        while signal.wait(timeout: .now()) != .success {
            if DispatchTime.now() >= deadline { return false }
            events(0.04)
        }
        return true
    }
    let redrew = received(restored) && received(probe.afterHold)
    feed.end()
    guard redrew else {
        throw Failure("Missing visible output or settling redraw after exposure")
    }
    print("PASS: retired feed, Stop Sharing, and visible output after a fresh frame settled")
    try checkPending(gpu, freshLayer, t, blank)
    events(0.05)
    // Regression: make the last callback(s) run only AFTER Feed is destroyed.
    // Holding submission here makes teardown deterministic even on a fast GPU.
    for i in 0..<20 {
        let frames = i.isMultiple(of: 2) ? 1 : 3
        weak var released: Feed?
        let commands: [MTLCommandBuffer] = autoreleasepool {
            let feed = Feed(gpu, freshLayer, t, options) { _ in }
            released = feed
            let held = feed.work.sync {
                var buffers: [MTLCommandBuffer] = []
                for _ in 0..<frames {
                    feed.receive(blank) { buffers.append($0) }
                }
                return buffers
            }
            feed.end()
            feed.work.sync {}
            return held
        }
        guard commands.count == 1, released == nil else {
            throw Failure("Unexpected outstanding commands or Feed lifetime (cycle \(i))")
        }
        for command in commands { command.commit() }
        for command in commands {
            command.waitUntilCompleted()
            if let error = command.error { throw error }
        }
        events(0.025)
    }
    print("PASS: 20 shutdowns, one late Metal completion with and without pending frames, no live Feed retained")
}
