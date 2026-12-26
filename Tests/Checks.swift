import AppKit
import CoreMedia
import IOSurface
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
    try expect(Live.captureInterval(for: 60) == CMTime(value: 1, timescale: 60), "60 Hz capture interval")
    try expect(Live.captureInterval(for: 120) == .zero, "Native capture at 120 Hz")
    try expect(Live.captureInterval(for: 144) == CMTime(value: 1, timescale: 120), "120 fps cap above 120 Hz")

    // Select by value, independently of the random letter assignment.
    var plan = CalibrationPlan()
    func choose(_ shift: CalibrationPlan.Shift) throws {
        guard let index = plan.samples.firstIndex(of: shift) else { throw Failure("Missing calibration sample \(shift)") }
        plan.index = index
        plan.next()
    }
    try expect(plan.step == .vertical && plan.samples.map(\.y).sorted() == [-14, 0, 14], "Initial blind choices")
    try choose(.init(y: 14))
    let fine = plan.samples
    try expect(plan.step == .verticalFine && fine.map(\.y).sorted() == [13, 14, 15], "Vertical fine choices")
    try choose(.init(y: 13))
    try expect(plan.step == .verticalConfirm && Set(plan.samples) == Set(fine) &&
               zip(fine, plan.samples).allSatisfy { $0 != $1 }, "Confirmation kept an old label")
    try choose(.init(y: 15))
    try expect(plan.step == .verticalConfirm && plan.retry, "Inconsistent choices were accepted")
    try choose(.init(y: 15))
    try expect(plan.step == .horizontal && plan.samples.allSatisfy { $0.y == 15 }, "Lost the vertical result")
    try choose(.init(x: -14, y: 15))
    try expect(plan.step == .horizontalFine && plan.samples.map(\.x).sorted() == [-15, -14, -13], "Horizontal fine choices")
    try choose(.init(x: -13, y: 15))
    let confirmation = plan.samples
    try choose(.init(x: -13, y: 15))
    try expect(plan.step == .review && plan.selection.horizontal == -0.13 && plan.selection.vertical == 0.15, "Wrong review")
    plan.adjust(\.x, to: -40)
    plan.adjust(\.y, to: 36)
    try expect(plan.selection == .init(x: -35, y: 35), "Review exceeded slider bounds")
    plan.back()
    try expect(plan.samples == confirmation && plan.selection == .init(x: -13, y: 15), "Back lost a blind choice")
    plan.next(keepAxis: true)
    try expect(plan.selection == .init(y: 15), "No difference discarded a confirmed axis")

    plan = CalibrationPlan(horizontal: 0.12, vertical: -0.35)
    try choose(.init(x: 12, y: -35))
    try expect(plan.samples.map(\.y).sorted() == [-35, -34, -33], "Duplicate or out-of-range fine choices")
    plan.next(keepAxis: true)
    plan.next(keepAxis: true)
    try expect(plan.step == .review && plan.selection == .init(x: 12, y: -35), "No difference changed a saved shift")
    plan = CalibrationPlan()
    plan.next(keepAxis: true)
    plan.next(keepAxis: true)
    try expect(plan.selection == .init(), "No difference changed a new display")
    print("PASS: blind A/B/C, fine steps, reshuffled confirmation, no difference, bounds and back")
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

    try checkTiles(gpu)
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

private enum Backdrop { case plain, color, gradient }

private func syntheticFrame(_ target: Target, lines: Bool = false, backdrop: Backdrop = .plain,
                            token: NSObject? = nil) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attrs: [String:Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                               kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String:Any]]
    guard CVPixelBufferCreate(nil, target.width, target.height, kCVPixelFormatType_32BGRA,
                              attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
          let frame = pixelBuffer, CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess
    else { throw Failure("Cannot create synthetic frame") }
    defer { CVPixelBufferUnlockBaseAddress(frame, []) }
    guard let base = CVPixelBufferGetBaseAddress(frame) else { throw Failure("Missing synthetic pixels") }
    let pitch = CVPixelBufferGetBytesPerRow(frame)
    memset(base, 0, pitch * target.height)
    if lines {
        // Horizontal edges on both sides of a 256-pixel boundary.
        guard target.width >= 320, target.height >= 288 else { throw Failure("Panel test needs 320 × 288 pixels") }
        if backdrop != .plain {
            // A dark grayscale ramp can look flat if only the overall
            // channel spread of a 2 x 2 cell is considered.
            for y in 224..<288 {
                for x in 224..<288 {
                    let gray = UInt32(20 + x % 16) * 0x010101
                    let pixel: UInt32 = backdrop == .color ? 0xffff3030 : 0xff000000 | gray
                    (base + y * pitch + 4 * x).storeBytes(of: pixel, as: UInt32.self)
                }
            }
        }
        for y in stride(from: 240, through: 272, by: 8) {
            if backdrop != .plain {
                for row in [y-1, y+1] { memset(base + row * pitch + 224 * 4, 0, 64 * 4) }
            }
            memset(base + y * pitch + 224 * 4, 255, 64 * 4)
        }
    }
    if let token { CVBufferSetAttachment(frame, "test-token" as CFString, token, .shouldNotPropagate) }
    return frame
}

private func commitAndWait(_ command: MTLCommandBuffer) throws {
    let completed = DispatchSemaphore(value: 0)
    command.addCompletedHandler { _ in completed.signal() }
    command.commit()
    guard completed.wait(timeout: .now() + .seconds(3)) == .success else { throw Failure("GPU completion timed out") }
    if let error = command.error { throw error }
}

private func checkTiles(_ gpu: Renderer) throws {
    let target = Target(id: 0, frame: CGRect(x: 0, y: 0, width: 513, height: 385), scale: 1,
                        refresh: 60, name: "Synthetic", vendor: 0, model: 0, serial: 0)
    let textures = try CaptureTextures(gpu.device)
    let tiles = try TileRenderer(gpu, width: target.width, height: target.height)
    var options = Options(offset: 0.14, pixels: 1, overlay: 1)
    func step(_ frame: CVPixelBuffer, at ms: UInt64, repeated: Bool = false,
              damage: [CGRect]? = nil) throws -> [TilePatch] {
        let (holder, source) = try textures.wrap(frame)
        defer { withExtendedLifetime(holder) {} }
        try commitAndWait(tiles.scan(source, options, repeated: repeated, dirtyRects: damage, nowMS: ms))
        let result = try tiles.render(source)
        if let command = result.command { try commitAndWait(command) }
        return result.patches
    }
    let lines = try syntheticFrame(target, lines: true)
    let hold = UInt64(MotionMask.holdMS)
    guard try step(lines, at: 0).isEmpty, try step(lines, at: hold - 1, repeated: true).isEmpty
    else { throw Failure("Tiles appeared before the motion hold elapsed") }
    let added = try step(lines, at: hold, repeated: true)
    let surfaces = added.compactMap(\.surface)
    let bytes = surfaces.reduce(0) { $0 + IOSurfaceGetAllocSize($1) }
    guard added.count == 4, surfaces.count == 4, bytes > 0, bytes < target.width * target.height * 4
    else { throw Failure("Expected four small correction surfaces, got \(surfaces.count) using \(bytes) bytes") }
    guard try step(lines, at: hold + 1).isEmpty else { throw Failure("Unchanged tiles were rewritten") }
    // At width 513, pixel 256 belongs to the right half. Both right-side
    // surfaces must survive a split toggle, but not a simultaneous shift edit.
    options.split = 1
    let hidden = try step(lines, at: hold + 1, repeated: true)
    options.split = 0
    let shown = try step(lines, at: hold + 1, repeated: true)
    guard Set(hidden.map(\.index)) == [0, 3], hidden.allSatisfy({ $0.surface == nil }),
          Set(shown.map(\.index)) == [0, 3], shown.allSatisfy({ $0.surface != nil })
    else { throw Failure("Split view rewrote unchanged right-side tiles or left stale tiles") }
    options.split = 1
    options.offset = 0.17
    let changed = try step(lines, at: hold + 1, repeated: true)
    guard changed.count == 4, changed.compactMap(\.surface).count == 2
    else { throw Failure("Simultaneous split and shift changes left stale tiles") }
    options.split = 0
    options.offset = 0.14
    _ = try step(lines, at: hold + 1, repeated: true)
    print("PASS: split changes retain the right half unless the correction also changes")
    let removed = try step(syntheticFrame(target), at: hold + 2)
    guard Set(removed.map(\.index)) == Set(added.map(\.index)), removed.allSatisfy({ $0.surface == nil })
    else { throw Failure("Tile removals did not match the previous output") }
    print("PASS: four sparse correction tiles (\(bytes) bytes), stable reuse and removal")

    let area = [CGRect(x: 224, y: 224, width: 64, height: 64)]
    let textHold = UInt64(MotionMask.textHoldMS)
    guard textHold == 100, hold == 250, try step(lines, at: 260, damage: area).isEmpty,
          try step(lines, at: 260 + textHold - 1, repeated: true).isEmpty,
          try step(lines, at: 260 + textHold, repeated: true).count == 4
    else { throw Failure("Text did not settle at 100 ms across the four tile edges") }
    for (time, background) in [(UInt64(400), Backdrop.color), (UInt64(680), .gradient)] {
        let image = try syntheticFrame(target, lines: true, backdrop: background)
        let hidden = try step(image, at: time, damage: area)
        guard hidden.count == 4, hidden.allSatisfy({ $0.surface == nil }),
              try step(image, at: time + hold - 1, repeated: true).isEmpty,
              try step(image, at: time + hold, repeated: true).count == 4
        else { throw Failure("Video hold ended early or failed to restore") }
    }

    let blockCount = 17 * 13
    func scanned(_ rects: [CGRect]?, at time: UInt64) -> Int {
        tiles.damage.update(rects, nowMS: time)
        let bytes = tiles.damage.buffer.contents().assumingMemoryBound(to: UInt8.self)
        return (0..<blockCount).reduce(0) { $0 + Int(bytes[$1]) }
    }
    let dot = CGRect(x: 512, y: 384, width: 1, height: 1)
    let raw = dot.dictionaryRepresentation
    guard DamageMap.rectangles([raw]) == [dot], DamageMap.rectangles([dot]) == [dot],
          DamageMap.rectangles([raw, ["X": 0]] as [Any]) == nil,
          DamageMap.rectangles(Array(repeating: raw, count: 257)) == nil
    else { throw Failure("Incorrect capture metadata decoding") }
    guard scanned(nil, at: 660) == blockCount, scanned(area, at: 661) == 4,
          scanned([dot, dot], at: 662) == 1,
          scanned([CGRect(x: 31.5, y: 31.5, width: 1, height: 1)], at: 663) == 4,
          scanned([dot], at: 1660) == blockCount, scanned([], at: 1661) == blockCount,
          scanned([dot, .null], at: 1662) == blockCount,
          scanned([CGRect(x: -1, y: 0, width: 1, height: 1)], at: 1663) == blockCount
    else { throw Failure("Bad partial, overlapping, clipped or fallback damage map") }
    print("PASS: targeted blocks, safe full scans and adaptive 100/250 ms holds")
}

@MainActor private func events(_ seconds: Double) {
    let until = Date(timeIntervalSinceNow: seconds)
    while Date() < until {
        if let event = NSApp.nextEvent(matching:.any, until:until, inMode:.default, dequeue:true) { NSApp.sendEvent(event) }
        NSApp.updateWindows()
    }
}

// Tile publication runs on the main queue, including when a blank frame clears
// the last tile. Never block that queue while waiting for the whole feed.
@MainActor private func waitForPanel(_ message: String, until ready: () -> Bool) throws {
    let deadline = DispatchTime.now() + .seconds(3)
    while !ready() {
        guard DispatchTime.now() < deadline else { throw Failure(message) }
        events(0.01)
    }
}

// Coalescing must preserve changes introduced by a frame that never reached
// Metal. The replacement carries a small damage list far from the text.
@MainActor private func checkPending(_ feed: Feed, _ layer: CALayer, _ target: Target, _ blank: CVPixelBuffer) throws {
    weak var newest: NSObject?
    let first: MTLCommandBuffer = try feed.work.sync {
        var held: [MTLCommandBuffer] = []
        feed.receive(blank) { held.append($0) }
        weak var dropped: NSObject?
        try autoreleasepool {
            let token = NSObject()
            dropped = token
            feed.receive(try syntheticFrame(target, lines: true, token: token)) { held.append($0) }
        }
        guard dropped != nil else { throw Failure("Second frame was not queued") }
        try autoreleasepool {
            let token = NSObject()
            newest = token
            // The skipped pending capture already contained the lines. A
            // missing full rescan would leave the newly visible text blank.
            feed.receive(try syntheticFrame(target, lines: true, token: token),
                         dirtyRects: [CGRect(x: 0, y: 0, width: 1, height: 1)]) { held.append($0) }
        }
        guard held.count == 1, dropped == nil, newest != nil else { throw Failure("Pending frame was not replaced") }
        return held[0]
    }
    first.commit()
    try waitForPanel("Missing settled tiles for the newest pending input") {
        !(layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }
    guard newest != nil, let tiles = layer.sublayers, tiles.allSatisfy({
        $0.contents != nil && !$0.frame.isEmpty && $0.frame.width * $0.frame.height < layer.bounds.width * layer.bounds.height
    }) else { throw Failure("Missing idle input or invalid tile content or size") }

    // Even without another capture, the final edit in a burst must win.
    for i in 1...60 {
        feed.update(Options(offset: Float(i % 35 + 1) / 100, pixels: Float(target.scale), overlay: 1))
    }
    feed.update(Options(offset: 0, pixels: Float(target.scale), overlay: 1))
    try waitForPanel("Last slider edit did not clear the idle overlay") {
        (layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }
    feed.update(Options(offset: 0.14, pixels: Float(target.scale), overlay: 1))
    try waitForPanel("Last slider edit did not restore the idle overlay") {
        !(layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }
    print("PASS: rapid edits apply the final correction on a static screen")

    // Replacing the idle input must free its capture token immediately. A
    // running scan can still need its source for a second pass on the work queue.
    weak var current: NSObject?
    weak var waiting: NSObject?
    try feed.work.sync {
        var command: MTLCommandBuffer?
        try autoreleasepool {
            let token = NSObject()
            current = token
            feed.receive(try syntheticFrame(target, token: token)) { command = $0 }
        }
        guard let command, newest == nil, current != nil else { throw Failure("Idle input retained after replacement") }
        try autoreleasepool {
            let token = NSObject()
            waiting = token
            feed.receive(try syntheticFrame(target, token: token))
        }
        guard current != nil, waiting != nil else { throw Failure("Missing in-flight or pending input") }
        try commitAndWait(command)
        guard waiting != nil else { throw Failure("Pending frame lost while capture queue was busy") }
    }
    try waitForPanel("Blank input did not remove the settled tiles") {
        (layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }
    guard current == nil, waiting != nil else { throw Failure("Unexpected capture input retained at idle") }
    feed.end()
    feed.work.sync {}
    guard waiting == nil else { throw Failure("Idle redraw input retained after shutdown") }
    print("PASS: sparse tiles settled and cleared, pending input replaced, capture inputs released on time")
}

// Test a transparent, click-through panel with synthetic pixels only.
@MainActor func testPanel() throws {
    NSApp.setActivationPolicy(.accessory)
    NSApp.finishLaunching()
    let available = Target.available()
    guard available.count == 1, let t = available.first, let screen = Target.screen(for: t.id)
    else { throw Failure("Panel test requires exactly one eligible external display") }
    let gpu = try Renderer()
    let layer = gpu.makeOverlayLayer()
    let panel = Glass(t, layer: layer)
    layer.drawableSize = CGSize(width: t.width, height: t.height)
    defer { panel.orderOut(nil); panel.close() }
    panel.orderFrontRegardless()
    try waitForPanel("The panel never became visible on the selected display.") {
        panel.isVisible && panel.occlusionState.contains(.visible) &&
        panel.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 == t.id
    }
    guard panel.collectionBehavior.contains([.canJoinAllSpaces, .transient, .fullScreenAuxiliary, .ignoresCycle]),
          !panel.collectionBehavior.contains(.stationary) else {
        throw Failure("The overlay must hide in Mission Control and follow normal and full-screen Spaces.")
    }
    guard panel.ignoresMouseEvents, !panel.canBecomeKey, !panel.canBecomeMain else {
        throw Failure("The correction panel can intercept mouse or keyboard input.")
    }
    guard panel.frame == t.frame, layer.drawableSize == CGSize(width: t.width, height: t.height) else {
        throw Failure("Unexpected overlay geometry \(panel.frame), \(layer.drawableSize) for \(t.frame) at \(t.scale)x.")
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
    let blank = try syntheticFrame(t)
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

    let previous = CALayer()
    previous.frame = CGRect(origin: .zero, size: t.frame.size)
    let old = Feed(gpu, previous, t, options) { _ in }
    try old.work.sync { old.receive(try syntheticFrame(t, lines: true)) }
    try waitForPanel("No tiles before hiding the overlay") {
        !(previous.sublayers ?? []).isEmpty && old.work.sync { !old.isDrawing }
    }
    let held: MTLCommandBuffer? = old.work.sync {
        var command: MTLCommandBuffer?
        old.receive(blank) { command = $0 }
        return command
    }
    guard let held else { throw Failure("No pre-occlusion command") }
    old.retire()
    guard (previous.sublayers ?? []).isEmpty else { throw Failure("Retired feed retained tiles") }
    panel.clearOverlay()
    try old.work.sync {
        var submitted = false
        weak var hidden: NSObject?
        try autoreleasepool {
            let token = NSObject()
            hidden = token
            old.receive(try syntheticFrame(t, token: token)) { _ in submitted = true }
        }
        guard !submitted, hidden == nil else { throw Failure("Hidden frame submitted or retained") }
    }
    guard old.beginReplacement(), old.finishReplacement() else {
        throw Failure("The old feed could not be retired")
    }
    let freshLayer = CALayer()
    panel.install(freshLayer, for: t)
    defer { freshLayer.sublayers = nil }
    try commitAndWait(held)
    events(0.1)
    guard panel.contentView?.layer === freshLayer, (previous.sublayers ?? []).isEmpty else {
        throw Failure("Old tiles survived exposure")
    }
    let restored = DispatchSemaphore(value: 0)
    let failed = DispatchSemaphore(value: 0)
    let feed = Feed(gpu, freshLayer, t, options) { error in
        if error == nil { restored.signal() } else { failed.signal() }
    }
    defer { feed.end() }
    feed.work.sync { feed.receive(blank) }
    try waitForPanel("No ready event after a fresh blank input") {
        restored.wait(timeout: .now()) == .success
    }
    try waitForPanel("The fresh feed did not finish its first redraw") {
        feed.work.sync { !feed.isDrawing }
    }
    guard (freshLayer.sublayers ?? []).isEmpty else { throw Failure("Blank input created tiles") }
    print("PASS: retired feed, Stop Sharing, and a clean blank frame after exposure")
    try checkPending(feed, freshLayer, t, blank)
    guard failed.wait(timeout: .now()) != .success else { throw Failure("Tile feed reported an error") }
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
        for command in commands { try commitAndWait(command) }
        events(0.025)
    }
    print("PASS: 20 shutdowns, one late Metal completion with and without pending frames, no live Feed retained")
}
