import AppKit
import Metal

// Submit real Metal passes, but only over generated pixels. Odd dimensions
// exercise partial threadgroups at the right and bottom of the display.
func checkMotion(_ gpu: Renderer) throws {
    let w = 193, h = 65
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,
        width: w, height: h, mipmapped: false)
    desc.storageMode = .shared
    desc.usage = [.shaderRead, .renderTarget]
    let area = MTLRegionMake2D(0, 0, w, h)
    let mask = try MotionMask(gpu.device, width: w, height: h)
    var previous: MTLTexture?
    func pixel(_ x: Int, _ y: Int) -> Int { (y*w+x)*4 }
    func frame(_ ms: UInt64, _ dy: Int, split: Float = 0) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        for y in 0..<h {
            for x in 0..<w {
                let top = 12 + (x < 128 ? 0 : dy)
                let i = pixel(x, y)
                if (top..<top+8).contains(y) {
                    bytes[i] = 255; bytes[i+1] = 255; bytes[i+2] = 255
                }
                bytes[i+3] = 255
            }
        }
        guard let src = gpu.device.makeTexture(descriptor: desc),
              let dst = gpu.device.makeTexture(descriptor: desc) else { throw Failure("Motion textures") }
        bytes.withUnsafeBytes { src.replace(region: area, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w*4) }
        let cmd = try gpu.draw(src, to: dst, Options(offset: 0.14, overlay: 1, split: split),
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
    let held = try frame(549, 16)
    let settled = try frame(550, 16)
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
    print("PASS: transparent moving region, adjacent guard, static text, 250 ms settle, split")
}

@MainActor func runTests() throws {
    func expect(_ result: Bool, _ reason: String) throws {
        if !result { throw Failure(reason) }
    }
    let gpu = try Renderer()
    try checkMotion(gpu)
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
    let image = TestStrip()
    let test = try gpu.sample(image.original, TestStrip.w, TestStrip.h, Options(offset: 0.14))
    let count = zip(test, image.original).filter { abs(Int($0.0)-Int($0.1)) > 3 }.count
    try expect(count > 1000 && count < test.count/2, "calibration text: too little or too much change")
    var buffer: CVPixelBuffer?
    let attributes: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                                     kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
    try expect(CVPixelBufferCreate(nil,4096,2560,kCVPixelFormatType_32BGRA,attributes as CFDictionary,&buffer) == kCVReturnSuccess, "CVPixelBuffer")
    let (holder,src) = try gpu.wrap(buffer!)
    let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,width:4096,height:2560,mipmapped:false)
    spec.usage = [.renderTarget]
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
    withExtendedLifetime(holder) {}
    print("Metal 4096x2560, synthetic buffer, median GPU ms:",timings.sorted()[6])
    try expect(!Target.matches(builtin:true,mirrored:false,vendor:1556,model:802), "built-in guard")
    try expect(!Target.matches(builtin:false,mirrored:true,vendor:1556,model:802), "mirror guard")
    try expect(!Target.matches(builtin:false,mirrored:false,vendor:0,model:802), "vendor guard")
    print("Display:", Target.locate()?.0 as Any)
    print("PASS. Synthetic frames only. No capture.")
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
    guard let (t, screen) = Target.locate() else { throw Failure("TYPEC unavailable") }
    let gpu = try Renderer()
    let layer = CAMetalLayer()
    layer.device = gpu.device
    layer.pixelFormat = Renderer.format
    layer.isOpaque = false
    layer.colorspace = Renderer.space
    let panel = Glass(t, layer: layer)
    defer { panel.orderOut(nil); panel.close() }
    panel.orderFrontRegardless()
    panel.displayIfNeeded()
    CATransaction.flush()
    events(0.2)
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
    var pixelBuffer: CVPixelBuffer?
    let attrs: [String:Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                               kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String:Any]]
    guard CVPixelBufferCreate(nil, t.width, t.height, kCVPixelFormatType_32BGRA,
                              attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
          let blank = pixelBuffer else { throw Failure("Cannot create synthetic frame") }
    CVPixelBufferLockBaseAddress(blank, [])
    memset(CVPixelBufferGetBaseAddress(blank)!, 0, CVPixelBufferGetBytesPerRow(blank)*t.height)
    CVPixelBufferUnlockBaseAddress(blank, [])
    // Regression: make the last callback(s) run only AFTER Feed is destroyed.
    // Holding submission here makes teardown deterministic even on a fast GPU.
    for i in 0..<20 {
        let count = 1 + i % 2
        weak var released: Feed?
        let commands: [MTLCommandBuffer] = autoreleasepool {
            let feed = Feed(gpu, layer, t, Options(offset: 0.14, overlay: 1)) { _ in }
            released = feed
            let held = feed.work.sync {
                var buffers: [MTLCommandBuffer] = []
                for _ in 0..<(count == 2 ? 3 : 1) {
                    feed.receive(blank) { buffers.append($0) }
                }
                return buffers
            }
            feed.end()
            feed.work.sync {}
            return held
        }
        guard commands.count == count, released == nil else {
            throw Failure("Unexpected outstanding commands or Feed lifetime (cycle \(i))")
        }
        for command in commands { command.commit() }
        for command in commands {
            command.waitUntilCompleted()
            if let error = command.error { throw error }
        }
        events(0.025)
    }
    print("PASS: 20 shutdowns, one or two late Metal completions, no live Feed retained")
}
