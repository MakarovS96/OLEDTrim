import AppKit
import CoreMedia
import IOSurface
import Metal
import ScreenCaptureKit

@main @MainActor
struct RendererChecks {
    static func main() {
        _ = NSApplication.shared
        do {
            switch Array(CommandLine.arguments.dropFirst()) {
            case [], ["--self-test"]:
                try runTests()
                print("PASS: renderer, calibration and display checks on synthetic frames")
            case ["--panel-test"]:
                try testPanel()
                print("PASS: panel presentation, pending frames and overlay cleanup")
            default:
                fputs("Usage: bash Tools/check-renderer.sh [--self-test | --panel-test]\n", stderr)
                exit(2)
            }
        } catch {
            fputs("FAIL: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}

// Submit real Metal passes, but only over generated pixels. Odd dimensions
// exercise partial threadgroups at the right and bottom of the display.
private func checkMotion(_ gpu: Renderer, horizontal: Bool = false) throws {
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
                               motion: mask, previous: previous, nowUS: ms * 1_000)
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
}

private func expect(_ result: Bool, _ reason: String) throws {
    if !result { throw Failure(reason) }
}

@MainActor private func runTests() throws {
    try checkDisplayRules()
    try checkCalibration()
    try checkOverlayVisibility()

    let gpu = try Renderer()
    try checkAxes(gpu)
    try checkMotion(gpu)
    try checkMotion(gpu, horizontal: true)
    try checkColorEdges(gpu)
    try checkCoveragePacking()
    try checkMotionCadence()
    try checkTimerExperiments(gpu)
    try checkSkippedReleases(gpu)
    try checkSubmissionWindow()
    try checkSettleTimer()
    try checkVideoScanWindow()
    try checkVerification()
    try checkDamageMap(gpu)
    try checkTileReuse()
    try checkTiles(gpu)
    try checkEdgeTiming(gpu)
    try checkVideoBatching(gpu)
    try checkLastCapture(gpu)
    try checkZeroProfile(gpu)
    try checkPreviews(gpu)
    try checkCaptureTexture(gpu)
}

@MainActor private func checkDisplayRules() throws {
    try expect(Target.refreshRate(modeHz: 59.94, maximum: 144) == 60 &&
               Target.refreshRate(modeHz: 0, maximum: 240) == 240 &&
               Target.refreshRate(modeHz: 144, maximum: 240) == 144,
               "Use the selected display mode and fall back on variable refresh")
    try expect(Live.captureInterval(for: 60) == .zero, "Native capture at 60 Hz")
    try expect(Live.captureInterval(for: 120) == .zero, "Native capture at 120 Hz")
    try expect(Live.captureInterval(for: 144) == CMTime(value: 1, timescale: 120), "120 fps cap above 120 Hz")

    try expect(Target.eligible(builtin: false, mirrored: false, active: true, rotation: 0), "external display")
    try expect(!Target.eligible(builtin: true, mirrored: false, active: true, rotation: 0), "built-in guard")
    try expect(!Target.eligible(builtin: false, mirrored: true, active: true, rotation: 0), "mirror guard")
    try expect(!Target.eligible(builtin: false, mirrored: false, active: false, rotation: 0), "inactive guard")
    for rotation: Double in [90, 180, 270] {
        try expect(!Target.eligible(builtin: false, mirrored: false, active: true, rotation: rotation), "rotation guard")
    }
}

private func checkCalibration() throws {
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
}

private func checkColorEdges(_ gpu: Renderer) throws {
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
}

private func checkOverlayVisibility() throws {
    var visibility = OverlayVisibility()
    let beforeHide = visibility.generation
    try expect(visibility.permits(beforeHide) && visibility.change(to: true) == nil, "Duplicate exposure")
    guard let hidden = visibility.change(to: false) else { throw Failure("Missed occlusion") }
    try expect(!visibility.permits(beforeHide) && !visibility.permits(hidden), "Drawing while occluded")
    guard let restored = visibility.change(to: true) else { throw Failure("Missed exposure") }
    try expect(visibility.permits(restored) && !visibility.permits(beforeHide), "Stale callback after exposure")
}

@MainActor private func checkPreviews(_ gpu: Renderer) throws {
    for scale in [1, 2] {
        let image = TestStrip(scale: CGFloat(scale))
        try expect(image.pixelWidth == Int(TestStrip.size.width) * scale &&
                   image.pixelHeight == Int(TestStrip.size.height) * scale, "calibration image resolution")
        let test = try gpu.sample(image.original, image.pixelWidth, image.pixelHeight,
                                  Options(offset: 0.14, pixels: Float(scale)))
        let count = zip(test, image.original).filter { abs(Int($0.0)-Int($0.1)) > 3 }.count
        try expect(count > 250 * scale * scale && count < test.count/2, "calibration text: too little or too much change")
    }
}

// Verify Core Video texture mapping. Timing belongs in Tools/benchmark.sh.
private func checkCaptureTexture(_ gpu: Renderer) throws {
    let width = 4096, height = 2560
    let attributes: [String: Any] = [
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
    ]
    var buffer: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                              attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer
    else { throw Failure("Could not allocate the test pixel buffer") }
    let textures = try CaptureTextures(gpu.device)
    let (holder, source) = try textures.wrap(buffer)
    let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,
                                                        width: width, height: height, mipmapped: false)
    spec.usage = .shaderWrite
    spec.storageMode = .private
    guard let output = gpu.device.makeTexture(descriptor: spec) else { throw Failure("Metal output unavailable") }
    try withExtendedLifetime((textures, holder, buffer)) {
        try commitAndWait(gpu.draw(source, to: output, Options(offset: 0.14, overlay: 1)))
    }
}

private enum Backdrop { case plain, color, gradient }

private func syntheticFrame(_ target: Target, lines: Bool = false, backdrop: Backdrop = .plain,
                            token: NSObject? = nil, rowAlignment: Int? = nil) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    var attrs: [String:Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                               kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String:Any]]
    if let rowAlignment { attrs[kCVPixelBufferBytesPerRowAlignmentKey as String] = rowAlignment }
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

@MainActor private func checkTileReuse() throws {
    for (count, cpus, expected) in [(1, 10, 1), (15, 8, 1), (16, 8, 2), (50, 14, 4),
                                    (90, 6, 6), (160, 14, 10), (160, 1, 1)] {
        try expect(TileRenderer.workerCount(for: count, processors: cpus) == expected,
                   "Wrong allocation parallelism for tile count \(count) on \(cpus) CPUs")
    }

    func surface(_ size: Int) throws -> IOSurfaceRef {
        var buffer: CVPixelBuffer?
        let properties = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        guard CVPixelBufferCreate(nil, size, size, kCVPixelFormatType_32BGRA,
                                  properties as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer, let image = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        else { throw Failure("Failed to create a test surface") }
        return image
    }

    let pool = TilePool()
    let first = try surface(64)
    pool.recycle([first])
    try expect(pool.take(width: 64, height: 32) == nil, "Reused an incorrectly sized tile")
    IOSurfaceIncrementUseCount(first)
    let busy = pool.take(width: 64, height: 64)
    IOSurfaceDecrementUseCount(first)
    try expect(busy == nil, "Reused a busy compositor surface")
    try expect(pool.take(width: 64, height: 64) === first, "Free surface was not reused")
    try expect(pool.take(width: 64, height: 64) == nil, "Reused the same surface twice")

    for size in [32, 256] {
        let images = try (0...TilePool.countLimit).map { _ in try surface(size) }
        pool.recycle(images)
        var count = 0
        while pool.take(width: size, height: size) != nil { count += 1 }
        let expected = min(TilePool.countLimit, TilePool.byteLimit / IOSurfaceGetAllocSize(images[0]))
        try expect(count == expected, "Tile pool exceeded its bounds or discarded reusable surfaces")
    }

    let pools = [pool, TilePool(), TilePool()]
    for _ in 0..<2 {
        for display in pools {
            display.recycle(try (0...TilePool.countLimit).map { _ in try surface(256) })
        }
        for display in pools {
            var count = 0
            let sample = try surface(256)
            while display.take(width: 256, height: 256) != nil { count += 1 }
            let limit = min(TilePool.countLimit, TilePool.byteLimit / IOSurfaceGetAllocSize(sample))
            try expect(count == limit, "Display pool failed to respect its fixed budget")
        }
    }
}

private func checkCoveragePacking() throws {
    // All 3^8 combinations of moving, empty and ink blocks.
    for pattern in 0..<6561 {
        var remaining = pattern
        var word: UInt64 = 0
        var expected: UInt8 = 0
        for i in 0..<8 {
            let flag = remaining % 3
            word |= UInt64(flag) << (i * 8)
            if flag == 2 { expected |= 1 << i }
            remaining /= 3
        }
        try expect(TileRenderer.packInk(word.littleEndian) == expected, "Coverage mask mismatch")
    }
}

// Three independent edits release nine blocks each. Skip the first two
// deadlines, then compare the next GPU work with an uninterrupted renderer.
private func checkSkippedReleases(_ gpu: Renderer) throws {
    let screen = Target(id: 0, frame: CGRect(x: 0, y: 0, width: 513, height: 97), scale: 1,
                        refresh: 120, name: "Synthetic", vendor: 0, model: 0, serial: 0)
    let textures = try CaptureTextures(gpu.device)
    let stock = try TileRenderer(gpu, width: screen.width, height: screen.height)
    let trial = try TileRenderer(gpu, width: screen.width, height: screen.height)
    let options = Options(offset: 0.14, pixels: 1, overlay: 1)
    func dots(_ xs: [Int]) throws -> CVPixelBuffer {
        let frame = try syntheticFrame(screen)
        guard CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess else { throw Failure("Lock failed") }
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { throw Failure("Missing test pixels") }
        for x in xs { memset(base + 45 * CVPixelBufferGetBytesPerRow(frame) + x * 4, 255, 4) }
        return frame
    }
    func scan(_ frame: CVPixelBuffer, _ ms: UInt64, repeated: Bool = false, stockOnly: Bool = false) throws {
        let (holder, source) = try textures.wrap(frame)
        defer { withExtendedLifetime((holder, frame)) {} }
        for grid in stockOnly ? [stock] : [stock, trial] {
            try commitAndWait(grid.scan(source, options, repeated: repeated, nowUS: ms * 1_000))
            let result = try grid.render(source)
            if let command = result.command { try commitAndWait(command) }
            if stockOnly { try expect(result.patches.isEmpty, "Skipped release needed a visible update") }
        }
        if !stockOnly {
            try expect(stock.nextReleaseUS == trial.nextReleaseUS && stock.lastReleaseUS == trial.lastReleaseUS &&
                       stock.visibleRegions() == trial.visibleRegions(), "Timer or ink changed after a CPU release")
        }
    }
    let all = try dots([48, 208, 368])
    let blank = try dots([])
    try scan(all, 0)
    try scan(all, 250, repeated: true)
    try scan(dots([208, 368]), 300)
    try scan(dots([368]), 310)
    try scan(blank, 320)
    let changed = Options(offset: 0.15, pixels: 1, overlay: 1)
    try expect(trial.skipEmptyRelease(blank, options: options, at: 349_999) == nil &&
               trial.skipEmptyRelease(all, options: options, at: 350_000) == nil &&
               trial.skipEmptyRelease(blank, options: changed, at: 350_000) == nil,
               "Skipped early, ignored a pixel, or lost a settings change")
    for ms: UInt64 in [350, 360] {
        try scan(blank, ms, repeated: true, stockOnly: true)
        let skip = trial.skipEmptyRelease(blank, options: options, at: ms * 1_000 + 300)
        try expect(skip?.blocks == 9 && skip?.advanceUS == 10_000 && stock.nextReleaseUS == 10_000 &&
                   trial.nextReleaseUS == Int(ms - 320 + 10) * 1_000 &&
                   trial.visibleRegions() == stock.visibleRegions(), "Skipped releases drifted or lost ink")
    }
    try expect(trial.skipEmptyRelease(blank, options: options, at: 370_000) == nil,
               "The last release must run on the GPU")
    try scan(blank, 370, repeated: true)
    try expect(trial.nextReleaseUS == nil && trial.inkBlockCount == 9, "A skipped block was scanned twice")
    try scan(all, 401)
    try scan(all, 501, repeated: true)
    try expect(!trial.visibleRegions().isEmpty, "New ink never returned after a CPU release")
}

private func checkTimerExperiments(_ gpu: Renderer) throws {
    for (hz, cap) in [(60, 2_000), (120, 2_000), (144, 1_736), (240, 1_041), (360, 694)] {
        for budget in [0, 1, cap - 1, cap, 4_000] {
            try expect(TimerExperiment.earlyWindow(budget, refresh: hz) == min(budget, cap),
                       "Incorrect release cap at \(hz) Hz")
        }
    }
    let mask: [UInt32] = [0, 2, 3, 0, 1, 99]
    try expect(TimerExperiment.releases(mask, count: mask.count, elapsed: 2, limit: 2) == [1, 4] &&
               TimerExperiment.releases(mask, count: mask.count, elapsed: 3, limit: 2) == nil,
               "A repeat missed a release boundary or truncated the list")
    for (n, limit) in [(0, 256), (1, 16), (16, 16), (17, 32), (32, 32), (33, 256)] {
        try expect(TimerExperiment.workerCount(n) == limit, "Worker selection lost the bulk fallback")
    }
    // The live panel rarely releases 17–32 blocks together. Exercise the
    // middle pool as well as the small and bulk paths on a real GPU.
    let textures = try CaptureTextures(gpu.device)
    for (width, height, groups) in [(127, 127, 16), (255, 127, 32), (511, 511, 256)] {
        let size = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        let screen = Target(id: 0, frame: size, scale: 1, refresh: 120, name: "Synthetic",
                            vendor: 0, model: 0, serial: 0)
        let blank = try syntheticFrame(screen)
        let (holder, source) = try textures.wrap(blank)
        defer { withExtendedLifetime((holder, blank)) {} }
        let grid = try TileRenderer(gpu, width: width, height: height)
        let options = Options(offset: 0.14, pixels: 1, overlay: 1)
        let end = UInt64(MotionMask.holdUS)
        let counter = "timer49.workers\(groups)"
        let prior = ProbeTiming.shared.value(counter)
        try commitAndWait(grid.scan(source, options, repeated: false, nowUS: 0))
        try commitAndWait(grid.scan(source, options, repeated: true, nowUS: end - 1))
        try expect(grid.nextReleaseUS == 1 && grid.inkBlockCount == 0, "Released a block early")
        try commitAndWait(grid.scan(source, options, repeated: true, nowUS: end))
        try expect(grid.nextReleaseUS == nil && grid.inkBlockCount == groups &&
                   grid.visibleRegions().isEmpty, "Missed an expiring block at the frame edge")
        if TimerExperiment.active == .workers {
            try expect(ProbeTiming.shared.value(counter) == prior + 1, "Worker pool was not exercised")
        }
    }
    let target = Target(id: 0, frame: CGRect(x: 0, y: 0, width: 67, height: 35), scale: 1,
                        refresh: 120, name: "Synthetic", vendor: 0, model: 0, serial: 0)
    let frame = try syntheticFrame(target, rowAlignment: 512)
    try expect(TileRenderer.uniform(frame, indices: [0, 1, 5]) &&
               !TileRenderer.uniform(frame, indices: [6]),
               "Uniform check ignored partial blocks or row stride")
    guard CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess else { throw Failure("Lock failed") }
    do {
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { throw Failure("Missing test pixels") }
        base.storeBytes(of: UInt32(0xffffff), toByteOffset: 32 * CVPixelBufferGetBytesPerRow(frame) + 32 * 4,
                        as: UInt32.self)
    }
    try expect(!TileRenderer.uniform(frame, indices: [0]) &&
               !TileRenderer.uniform(frame, indices: [0, 5]) &&
               TileRenderer.uniform(frame, indices: [5]),
               "Shadow prediction missed a diagonal one-pixel border")
}

private func checkSubmissionWindow() throws {
    let arrival = DispatchTime(uptimeNanoseconds: 1_000_000_000)
    var policy = AdaptiveSubmission()
    policy.record(durationUS: 201, at: 950_000)
    policy.record(durationUS: 200, at: 960_000)
    try expect(policy.wake(arrival: arrival, refresh: 120, required: nil) == nil,
               "One slow scan triggered submission backoff")
    for time: UInt64 in [970_000, 980_000, 990_000, 995_000] {
        policy.record(durationUS: 400, at: time)
    }
    for (hz, delay) in [(60, 500), (120, 500), (240, 260), (360, 173)] {
        let wake = arrival + .microseconds(delay)
        try expect(policy.wake(arrival: arrival, refresh: hz, required: nil) == wake &&
                   policy.wake(arrival: arrival, refresh: hz, required: wake) == nil &&
                   policy.wake(arrival: arrival + .milliseconds(110), refresh: hz, required: nil) == nil,
                   "Adaptive submission violated a display or release constraint")
    }
    var restarted = policy
    restarted.record(durationUS: 500, at: 1_110_000)
    try expect(restarted.wake(arrival: arrival + .milliseconds(111), refresh: 120, required: nil) == nil,
               "A new motion burst inherited an old backoff")
    for i in 0..<8 { policy.record(durationUS: 40, at: 996_000 + UInt64(i)) }
    try expect(policy.wake(arrival: arrival, refresh: 120, required: nil) == nil, "Backoff failed to decay")
}

private func checkVideoScanWindow() throws {
    let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
    let limit = start + .milliseconds(48)
    let text = start + .milliseconds(32)
    let earlier = start + .milliseconds(12)
    var cadence = CaptureCadence()
    for us: UInt64 in [1_000_000, 1_008_333, 1_016_666] { cadence.arrived(at: us) }
    try expect(cadence.periodUS == 8_333, "Missed steady video callbacks")
    let nominal = VideoScanWindow(start: start, refresh: 120, hasTextDeadline: false)
    let fourth = start + .microseconds(33_332)
    try expect(!nominal.acceptsUncertainFrame(at: start + .milliseconds(31), nextRelease: nil, periodUS: nil) &&
               nominal.acceptsUncertainFrame(at: start + .milliseconds(32), nextRelease: nil, periodUS: nil) &&
               nominal.acceptsUncertainFrame(at: fourth, nextRelease: nil, periodUS: 16_667) &&
               !nominal.acceptsUncertainFrame(at: fourth, nextRelease: nil, periodUS: 8_333) &&
               !nominal.acceptsUncertainFrame(at: fourth, nextRelease: text, periodUS: nil) &&
               !nominal.acceptsUncertainFrame(at: limit, nextRelease: nil, periodUS: nil),
               "An uncertain frame displaced a steady capture or a mandatory deadline")
    let early = nominal.deferredUntil(at: fourth, nextRelease: nil, periodUS: cadence.periodUS)
    try expect(early == start + .milliseconds(46) &&
               nominal.deferredUntil(at: fourth, nextRelease: nil, periodUS: 16_667) == limit &&
               nominal.deferredUntil(at: start + .milliseconds(25), nextRelease: nil, periodUS: 8_333) == limit &&
               nominal.deferredUntil(at: fourth, nextRelease: text, periodUS: 8_333) == nil &&
               nominal.deferredUntil(at: fourth, nextRelease: start + .milliseconds(37),
                                      periodUS: 8_333) == start + .milliseconds(37) &&
               nominal.deferredUntil(at: start + .milliseconds(41), nextRelease: early,
                                      periodUS: 8_333) == nil,
               "Video fallback displaced an earlier release or duplicated a fresh scan")
    // An uncertain arrival invalidates the previous prediction. Recovery
    // always uses the original window, including when the stream stops.
    let uncertain = start + .milliseconds(35)
    try expect(nominal.deferredUntil(at: uncertain, nextRelease: nil) == limit &&
               nominal.deferredUntil(at: uncertain, nextRelease: early) == early &&
               nominal.deferredUntil(at: start + .milliseconds(36), nextRelease: nil) == nil &&
               nominal.deferredUntil(at: start + .milliseconds(36), nextRelease: nil, periodUS: 8_333) == nil &&
               nominal.deferredUntil(at: start + .milliseconds(34), nextRelease: nil, periodUS: 8_333) != nil,
               "Unstable video extended a required wake or forced a steady fourth-frame scan")
    cadence.arrived(at: 1_033_333)
    try expect(cadence.periodUS == nil, "Used unstable capture intervals")
    cadence.arrived(at: 1_050_000)
    try expect(cadence.periodUS == 16_667, "Ignored slower playback")
    cadence.arrived(at: 2_000_000)
    try expect(cadence.periodUS == nil, "Kept cadence through pause")
    for (hz, firstUS) in [(0, 32_000), (24, 32_000), (60, 32_000),
                          (90, 36_889), (120, 39_667), (144, 39_667),
                          (240, 39_667), (360, 39_667)] {
        let video = VideoScanWindow(start: start, refresh: hz, hasTextDeadline: false)
        let first = start + .microseconds(firstUS)
        try expect(!video.acceptsUncertainFrame(at: text - .microseconds(1), nextRelease: nil, periodUS: nil) &&
                   video.acceptsUncertainFrame(at: text, nextRelease: nil, periodUS: nil) == (first > text),
                   "Uncertain video ignored the capture rate at \(hz) Hz")
        try expect(video.deferredUntil(at: start + .milliseconds(31), nextRelease: nil) == limit &&
                   video.deferredUntil(at: first - .microseconds(1), nextRelease: nil, periodUS: 1_000) != nil &&
                   video.deferredUntil(at: first, nextRelease: nil) == nil &&
                   video.deferredUntil(at: limit, nextRelease: nil) == nil,
                   "Wrong capture window at \(hz) Hz")
        try expect(video.deferredUntil(at: start, nextRelease: earlier) == earlier &&
                   video.deferredUntil(at: earlier, nextRelease: earlier) == nil &&
                   video.deferredUntil(at: start, nextRelease: limit + .microseconds(1_000)) == limit,
                   "A video capture moved a pending release at \(hz) Hz")
        let mixed = VideoScanWindow(start: start, refresh: hz, hasTextDeadline: true)
        try expect(mixed.deferredUntil(at: start + .milliseconds(31), nextRelease: limit) == text &&
                   mixed.deferredUntil(at: text, nextRelease: nil) == nil,
                   "The mixed-content deadline changed at \(hz) Hz")
    }
}

private func checkSettleTimer() throws {
    let queue = DispatchQueue(label: "OLEDTrim.test.settle")
    let fired = DispatchSemaphore(value: 0)
    var events: [DispatchTime] = []
    let timer = SettleTimer(queue: queue) { due in
        events.append(due)
        fired.signal()
    }
    // Hold the queue while replacing an already due wake. Only the
    // final request may reach paint, even if a callback is queued.
    let final = queue.sync { () -> DispatchTime in
        let now = DispatchTime.now()
        let due = now + .milliseconds(20)
        timer.schedule(now)
        timer.schedule(now + .milliseconds(40))
        timer.schedule(due)
        timer.schedule(due)
        return due
    }
    try expect(fired.wait(timeout: .now() + .seconds(1)) == .success && .now() >= final,
               "A replacement wake was lost or delivered early")
    try queue.sync {
        try expect(events == [final] && timer.deadline == nil, "A stale wake reached paint")
        timer.schedule(.now())
        timer.schedule(nil)
    }
    try expect(fired.wait(timeout: .now() + .milliseconds(60)) == .timedOut,
               "A cancelled or repeated timer reached paint")
    queue.sync { timer.schedule(.now()) }
    try expect(fired.wait(timeout: .now() + .seconds(1)) == .success,
               "The timer could not restart after cancellation")
}

private func checkMotionCadence() throws {
    for hz in [24, 30, 60, 75, 90, 120, 144, 165, 240, 360] {
        var stream = MotionCadence(refresh: hz)
        for tick in 0...12 {
            let now = UInt64(tick * 1_000_000 / hz)
            stream.capture(at: now)
            if tick >= 4 { try expect(stream.isMoving(at: now), "Lost display cadence at \(hz) Hz") }
        }
        try expect(!stream.isMoving(at: 1_000_000), "Motion survived a pause")
    }
    for hz in [120, 240] {
        var stream = MotionCadence(refresh: hz)
        for t: UInt64 in [0, 8, 33, 49, 74] { stream.capture(at: t * 1_000) }
        try expect(stream.isMoving(at: 75_000) && !stream.canMerge(releaseUS: 25_000),
                   "Uneven movement must not predict the next wake-up")
        stream.capture(at: 120_000)
        try expect(!stream.isMoving(at: 120_000), "A long gap must reset the streak")
        for t: UInt64 in [153, 187, 220, 253] { stream.capture(at: t * 1_000) }
        try expect(stream.isMoving(at: 253_000), "Lost 30 fps content on a fast display")
    }
    // One 240 Hz tick must count on a 240 Hz display. On a 120 Hz
    // display two callbacks 4 ms apart are too close to predict a release.
    for (hz, gap, tolerance) in [(60, 16_667, 4_000), (120, 8_333, 4_000), (240, 4_167, 2_083)] {
        var stream = MotionCadence(refresh: hz)
        for tick in 0...4 { stream.capture(at: UInt64(tick * gap)) }
        try expect(stream.canMerge(releaseUS: gap + tolerance) &&
                   !stream.canMerge(releaseUS: gap + tolerance + 1),
                   "Wake tolerance must follow the display at \(hz) Hz")
        stream.capture(at: UInt64(4 * gap + gap / 2))
        try expect(!stream.isMoving(at: UInt64(5 * gap)), "A short burst kept an old cadence")
    }
    for (hz, windowUS) in [(60, 1_000), (120, 1_000), (144, 868),
                           (240, 520), (360, 347)] {
        var stream = MotionCadence(refresh: hz)
        let now = DispatchTime(uptimeNanoseconds: 1_000_900_000)
        let due = now + .microseconds(windowUS)
        let late = due + .microseconds(1)
        stream.capture(at: 934_000)
        try expect(stream.releaseAction(arrival: now, due: due, wake: due) == .scanNow,
                   "Joined an isolated edit")
        stream.capture(at: 967_000)
        stream.capture(at: 1_000_000)
        let afterPause = due + .milliseconds(60)
        try expect(stream.releaseAction(arrival: now, due: due, wake: due) == .reuse &&
                   stream.releaseAction(arrival: now, due: late, wake: late) == .scanNow &&
                   stream.releaseAction(arrival: due, due: due, wake: due) == .scanNow &&
                   stream.releaseAction(arrival: now + .milliseconds(60), due: afterPause, wake: afterPause) == .scanNow,
                   "Early capture window violated a release deadline at \(hz) Hz")
        try expect(stream.releaseAction(arrival: now, due: due, wake: nil) == .scanNow &&
                   stream.releaseAction(arrival: now, due: due, wake: now) == .scanNow &&
                   stream.releaseAction(arrival: now, due: due, wake: due + .microseconds(4_000)) == .advanceWake,
                   "A capture waited without a matching release timer")
        try expect(TileRenderer.needsTimeToRelease(at: now, due: due) &&
                   TileRenderer.needsTimeToRelease(at: due - .microseconds(1), due: due) &&
                   !TileRenderer.needsTimeToRelease(at: due, due: due) &&
                   !TileRenderer.needsTimeToRelease(at: late, due: due),
                   "A capture waited for a release the renderer could already process")
    }
    for (hz, maxWait) in [(60, 4_000), (120, 4_000), (144, 3_472), (240, 2_083), (360, 1_388)] {
        var stream = MotionCadence(refresh: hz)
        let tick = 1_000_000 / hz
        let steps = max(2, hz / 60)
        let mean = steps * tick
        var time: UInt64 = 0
        stream.capture(at: time)
        for index in 0..<4 {
            time += UInt64(mean + (index.isMultiple(of: 2) ? -tick : tick))
            stream.capture(at: time)
            if index < 3 {
                try expect(!stream.canMerge(releaseUS: mean), "Trusted a single jittery pair")
            }
        }
        if hz == 60 { // A three-tick gap at 60 Hz exceeds the motion horizon.
            try expect(!stream.canMerge(releaseUS: mean), "Carried cadence across a 50 ms pause")
            continue
        }
        try expect(stream.lateWindowUS(releaseUS: mean, lastReleaseUS: mean + 10_000) == maxWait &&
                   stream.lateWindowUS(releaseUS: mean, lastReleaseUS: mean + 1) == 1 &&
                   stream.lateWindowUS(releaseUS: mean, lastReleaseUS: mean) == 0 &&
                   !stream.canMerge(releaseUS: mean + maxWait + 1),
                   "Incorrect merge budget or a delayed final release at \(hz) Hz")
        let start = DispatchTime.now()
        var check = MotionVerification()
        _ = check.postpone(at: start, moving: true, moreReleases: true)
        try expect(check.wake(by: start + .microseconds(80_000 + maxWait)) == start + .milliseconds(80),
                   "A merge postponed verification")
        stream.capture(at: time + 80_000)
        try expect(!stream.canMerge(releaseUS: mean), "Stale pair survived an idle gap")
    }
    for interval in [8_333, 16_667, 33_333] {
        var cadence = MotionCadence()
        cadence.capture(at: 0)
        cadence.capture(at: UInt64(interval))
        try expect(!cadence.canMerge(releaseUS: interval), "Merged an isolated capture")
        cadence.capture(at: UInt64(interval * 2))
        try expect(cadence.canMerge(releaseUS: interval - 1), "Missed the next capture")
        try expect(!cadence.canMerge(releaseUS: interval - 5_000) && !cadence.canMerge(releaseUS: 50_000),
                   "Extended a deadline outside the coalescing window")
        cadence.capture(at: 500_000)
        try expect(!cadence.canMerge(releaseUS: interval), "Carried motion across an idle period")
    }
}

private func checkVerification() throws {
    let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
    let limit = start + .milliseconds(80)
    var check = MotionVerification()
    try expect(!check.postpone(at: start, moving: false, moreReleases: true) &&
               !check.postpone(at: start, moving: true, moreReleases: false) && check.deadline == nil,
               "An isolated edit or final release deferred verification")
    for tick in [0, 16, 33, 67, 79] {
        try expect(check.postpone(at: start + .milliseconds(tick), moving: true, moreReleases: true) &&
                   check.deadline == limit, "Continuous movement extended the verification budget")
    }
    try expect(check.wake(by: nil) == limit && check.wake(by: start) == start &&
               check.wake(by: limit + .microseconds(1_000)) == limit,
               "A timer displaced the earliest release or lost the final check")
    try expect(!check.postpone(at: limit, moving: true, moreReleases: true) &&
               !check.postpone(at: start + .milliseconds(79), moving: true, moreReleases: false),
               "An expired or final check was deferred")
    var cadence = MotionCadence()
    for time: UInt64 in [900, 933, 966] { cadence.capture(at: time * 1_000) }
    try expect(cadence.isMoving(at: 1_000_000) && !cadence.isMoving(at: 1_010_000) &&
               !cadence.reaches(limit, from: start) && cadence.reaches(limit, from: start + .milliseconds(50)),
               "The capture forecast failed to respect the verification limit")

    for hz in [24, 30, 60, 75, 90, 120, 144, 165, 240, 360] {
        var stream = MotionVerification()
        for tick in 0...hz / 10 + 1 {
            let now = start + .microseconds(tick * 1_000_000 / hz)
            let deferred = stream.postpone(at: now, moving: true, moreReleases: true)
            try expect(deferred == (now < limit) && stream.wake(by: nil) == limit,
                       "Verification moved with display frequency at \(hz) Hz")
        }
    }

    // One-pixel borders overlap at row boundaries. Compare an independent
    // rasterization of the original union and the exact disjoint bands.
    let runs = [CGRect(x: 0, y: 0, width: 33, height: 33),
                CGRect(x: 63, y: 0, width: 34, height: 33),
                CGRect(x: 31, y: 31, width: 34, height: 34),
                CGRect(x: 31, y: 63, width: 66, height: 34),
                CGRect(x: 0, y: 127, width: 33, height: 2)]
    let bands = TileRenderer.disjointBands(runs)
    for y in 0..<129 {
        for x in 0..<97 {
            let pixel = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
            let expected = runs.contains { $0.contains(pixel) } ? 1 : 0
            let visits = bands.reduce(0) { $0 + ($1.contains(pixel) ? 1 : 0) }
            try expect(visits == expected, "Verification missed or duplicated a pixel")
        }
    }
}

private func checkDamageMap(_ gpu: Renderer) throws {
    // Odd dimensions leave a single pixel in the bottom-right block.
    let groups = MTLSize(width: 17, height: 13, depth: 1)
    let damage = try DamageMap(gpu.device, width: 513, height: 385, groups: groups)
    let blockCount = groups.width * groups.height
    let area = [CGRect(x: 224, y: 224, width: 64, height: 64)]
    let dot = CGRect(x: 512, y: 384, width: 1, height: 1)

    func expectScan(_ rects: [CGRect]?, at time: UInt64, blocks: Int, sparse: Bool) throws {
        damage.update(rects, nowUS: time * 1_000)
        let bytes = damage.buffer.contents().assumingMemoryBound(to: UInt8.self)
        let marked = (0..<blockCount).reduce(0) { $0 + Int(bytes[$1]) }
        try expect(marked == blocks, "At \(time) ms expected \(blocks) dirty blocks, got \(marked)")
        try expect(damage.markedBlocks == blocks && damage.sparse == sparse,
                   "Incorrect dispatch size or scan mode at \(time) ms")
    }

    let raw = dot.dictionaryRepresentation
    try expect(DamageMap.rectangles([raw]) == [dot], "Could not decode a rectangle dictionary")
    try expect(DamageMap.rectangles([dot]) == [dot], "Could not decode a bridged rectangle")
    try expect(DamageMap.rectangles([raw, ["X": 0]] as [Any]) == nil, "Accepted a corrupted damage list")
    try expect(DamageMap.rectangles(Array(repeating: raw, count: 257)) == nil, "Accepted too many hints")

    let merged = DamageMap.merging(area, [dot])
    try expect(DamageMap.merging(area, area) == area, "Duplicated a repeated video viewport")
    let invalid = CGRect(x: 288, y: 224, width: -64, height: 64)
    try expect(DamageMap.merging(area, [invalid])?.count == 2, "Dropped invalid damage during merging")
    try expect(merged == area + [dot], "Lost damage when replacing a pending capture")
    for gap: [CGRect]? in [nil, []] {
        try expect(DamageMap.merging(gap, area) == nil, "Skipped a missing first interval")
        try expect(DamageMap.merging(area, gap) == nil, "Skipped a missing second interval")
    }
    let atLimit = DamageMap.merging(Array(repeating: dot, count: 255), area)
    try expect(atLimit?.count == 256, "Rejected a valid list at the damage limit")
    try expect(DamageMap.merging(atLimit, area) == nil, "Exceeded the damage limit")

    try expect(damage.needsFullScan(at: 0), "Skipped the initial scan")
    try expect(damage.canCompare(area + [dot]), "Rejected small damage at the display edge")
    let large = CGRect(x: 0, y: 0, width: 192, height: 192)
    for unsafe in [[], [.null], [.zero], [dot.offsetBy(dx: 0.1, dy: 0)], [large, large],
                   Array(repeating: dot, count: 17)] {
        try expect(!damage.canCompare(unsafe), "Unsafe or excessive CPU comparison")
    }
    try expectScan(nil, at: 3000, blocks: blockCount, sparse: false)
    try expect(!damage.needsFullScan(at: 3_999_000) && damage.needsFullScan(at: 4_000_000) &&
               damage.needsFullScan(at: 2_999_000), "Incorrect refresh deadline for unchanged frames")
    try expectScan(merged, at: 3001, blocks: 5, sparse: true)
    try expectScan(DamageMap.merging([.null], area), at: 3002, blocks: blockCount, sparse: false)
    let dense = CGRect(x: 0, y: 0, width: 500, height: 300)
    try expectScan([dense], at: 3003, blocks: 160, sparse: false)

    // Even hundreds of overlapping hints must dispatch each dirty block once.
    let repeated = Array(repeating: dot, count: 256)
    try expectScan(repeated, at: 3004, blocks: 1, sparse: true)
    try expectScan(repeated + [dot], at: 3005, blocks: blockCount, sparse: false)
    damage.update(repeated + area, nowUS: 3_006_000, verifying: true)
    try expect(damage.markedBlocks == 5 && damage.sparse,
               "Fragmented verification unexpectedly covered the display")

    // An intervening capture overwrites the shared buffer. A cache hit
    // must restore every byte, even when a new mask has the same area.
    let first = [CGRect(x: 0, y: 0, width: 1, height: 1)]
    let last = [dot]
    let bytes = damage.buffer.contents().assumingMemoryBound(to: UInt8.self)
    damage.update(first, nowUS: 3_007_000, verifying: true)
    damage.update(last, nowUS: 3_008_000)
    damage.update(first, nowUS: 3_009_000, verifying: true)
    try expect(bytes[0] == 1 && bytes[blockCount - 1] == 0 && damage.markedBlocks == 1,
               "A cached map lost its first block")
    damage.update(last, nowUS: 3_010_000, verifying: true)
    try expect(bytes[0] == 0 && bytes[blockCount - 1] == 1 && damage.markedBlocks == 1,
               "Verification reused a different mask with the same area")
    damage.update(last, nowUS: 4_005_000, verifying: true)
    try expect(!damage.partial && damage.markedBlocks == blockCount,
               "Cached verification bypassed periodic refresh")

    // Moving the clock backwards forces a fresh baseline.
    let reasons = ["initial", "periodic", "noUsableHints", "invalidBounds", "allDirty"]
    let before = reasons.map { ProbeTiming.shared.value("scan.full." + $0) }
    try expectScan(nil, at: 660, blocks: blockCount, sparse: false)
    try expectScan(area, at: 661, blocks: 4, sparse: true)
    try expectScan([dot, dot], at: 662, blocks: 1, sparse: true)
    let crossing = CGRect(x: 31.5, y: 31.5, width: 1, height: 1)
    try expectScan([crossing], at: 663, blocks: 4, sparse: true)
    try expectScan([dot], at: 1660, blocks: blockCount, sparse: false)
    try expectScan([], at: 1661, blocks: blockCount, sparse: false)
    try expectScan([dot, .null], at: 1662, blocks: blockCount, sparse: false)
    let outside = CGRect(x: -1, y: 0, width: 1, height: 1)
    try expectScan([outside], at: 1663, blocks: blockCount, sparse: false)
    let full = CGRect(x: 0, y: 0, width: 513, height: 385)
    try expectScan([full], at: 1664, blocks: blockCount, sparse: false)
    try expect(!damage.needsFullScan(at: 2_663_000) && damage.needsFullScan(at: 2_664_000),
               "A scan covering every block did not reset the full-scan deadline")
    for (i, reason) in reasons.enumerated() {
        let expected = reason == "invalidBounds" ? 2 : 1
        try expect(ProbeTiming.shared.value("scan.full." + reason) == before[i] + expected,
                   "Wrong full scan count for " + reason)
    }
}

// Exercise the same coverage buffer as a live scan, including the one-pixel
// margin at a 32-pixel boundary. A single changed channel must be detected.
private func checkVisibleComparison(_ gpu: Renderer, _ tiles: TileRenderer, _ target: Target,
                                    _ textures: CaptureTextures, _ lines: CVPixelBuffer) throws {
    let (oldHolder, old) = try textures.wrap(lines)
    defer { withExtendedLifetime(oldHolder) {} }
    let padded = try syntheticFrame(target, lines: true, rowAlignment: 4096)
    try expect(CVPixelBufferGetBytesPerRow(padded) != CVPixelBufferGetBytesPerRow(lines),
               "Stride fixture did not produce different pitches")
    try expect(Feed.matchesVisible(lines, padded, tiles: tiles) && Feed.matchesVisible(padded, lines, tiles: tiles),
               "Different row strides changed the visible pixels")
    for (x, y, expected) in [(223, 239, false), (288, 273, false), (255, 256, false), (0, 0, true)] {
        let frame = try syntheticFrame(target, lines: true, rowAlignment: 4096)
        guard CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess else { throw Failure("Cannot lock fixture") }
        let pixel = CVPixelBufferGetBaseAddress(frame)! + y * CVPixelBufferGetBytesPerRow(frame) + x * 4
        pixel.storeBytes(of: pixel.load(as: UInt8.self) ^ 1, as: UInt8.self)
        CVPixelBufferUnlockBaseAddress(frame, [])
        try expect(Feed.matchesVisible(lines, frame, tiles: tiles) == expected, "CPU comparison failed at (\(x), \(y))")
        let (holder, texture) = try textures.wrap(frame)
        defer { withExtendedLifetime(holder) {} }
        guard let command = gpu.queue.makeCommandBuffer() else { throw Failure("Cannot create comparison") }
        try tiles.compareVisible(in: command, from: old, to: texture)
        try commitAndWait(command)
        try expect(tiles.visiblePixelsMatch == expected, "Incorrect comparison at (\(x), \(y))")
    }
}

private func checkTiles(_ gpu: Renderer) throws {
    let target = Target(id: 0, frame: CGRect(x: 0, y: 0, width: 513, height: 385), scale: 1,
                        refresh: 60, name: "Synthetic", vendor: 0, model: 0, serial: 0)
    let textures = try CaptureTextures(gpu.device)
    let tiles = try TileRenderer(gpu, width: target.width, height: target.height)
    var options = Options(offset: 0.14, pixels: 1, overlay: 1)
    func step(_ frame: CVPixelBuffer, at us: UInt64, repeated: Bool = false,
              damage: [CGRect]? = nil) throws -> [TilePatch] {
        let (holder, source) = try textures.wrap(frame)
        defer { withExtendedLifetime(holder) {} }
        try commitAndWait(tiles.scan(source, options, repeated: repeated, dirtyRects: damage, nowUS: us))
        let result = try tiles.render(source)
        if let command = result.command { try commitAndWait(command) }
        return result.patches
    }
    let lines = try syntheticFrame(target, lines: true)
    let hold = UInt64(MotionMask.holdUS)
    let skipped = ProbeTiming.shared.value("passes.skippedInk")
    guard try step(lines, at: 0).isEmpty, try step(lines, at: hold - 1, repeated: true).isEmpty
    else { throw Failure("Tiles appeared before the motion hold elapsed") }
    let added = try step(lines, at: hold, repeated: true)
    let regions = tiles.visibleRegions()
    try expect(regions.contains { $0.contains(CGPoint(x: 223, y: 239)) } &&
               regions.contains { $0.contains(CGPoint(x: 288, y: 273)) } &&
               !regions.contains { $0.contains(CGPoint(x: 0, y: 0)) },
               "Verification must cover the one-pixel halo and skip distant blank blocks")
    try expect(!tiles.comparisonBands(oldStride: 2112, newStride: 2176).isEmpty && tiles.visibleRegions() == regions,
               "Failed to reuse visible text regions")
    let first = tiles.comparisonBands(oldStride: 2112, newStride: 2176)
    let swapped = tiles.comparisonBands(oldStride: 2176, newStride: 2112)
    try expect(first.count == swapped.count && first[0].oldOffset != first[0].newOffset &&
               zip(first, swapped).allSatisfy { $0.oldOffset == $1.newOffset && $0.newOffset == $1.oldOffset },
               "A pitch change reused stale byte offsets")
    try checkVisibleComparison(gpu, tiles, target, textures, lines)
    let surfaces = added.compactMap(\.surface)
    let bytes = surfaces.reduce(0) { $0 + IOSurfaceGetAllocSize($1) }
    guard added.count == 4, surfaces.count == 4, bytes > 0, bytes < target.width * target.height * 4
    else { throw Failure("Expected four small correction surfaces, got \(surfaces.count) using \(bytes) bytes") }
    guard try step(lines, at: hold + 1).isEmpty else { throw Failure("Unchanged tiles were rewritten") }
    try expect(ProbeTiming.shared.value("passes.skippedInk") == skipped + 2,
               "Expected to skip the ink pass before release and on unchanged input")
    // An unchanged overlapping report must neither dispatch the whole
    // screen nor rewrite any of the four previously published tiles.
    let one = CGRect(x: 224, y: 240, width: 1, height: 1)
    let duplicate = try step(lines, at: hold + 1, damage: Array(repeating: one, count: 200))
    try expect(tiles.damage.markedBlocks == 1 && tiles.damage.sparse &&
               tiles.inkBlockCount == 0 && duplicate.isEmpty,
               "Local duplicate damage caused a full scan or tile redraw")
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
    let removed = try step(syntheticFrame(target), at: hold + 2)
    try expect(tiles.visibleRegions().isEmpty && tiles.comparisonBands(oldStride: 2112, newStride: 2176).isEmpty,
               "Cached text regions survived removal")
    guard Set(removed.map(\.index)) == Set(added.map(\.index)), removed.allSatisfy({ $0.surface == nil })
    else { throw Failure("Tile removals did not match the previous output") }

    let area = [CGRect(x: 224, y: 224, width: 64, height: 64)]
    let textHold = UInt64(MotionMask.textHoldUS)
    guard textHold == 100_000, hold == 250_000, try step(lines, at: 260_000, damage: area).isEmpty,
          try step(lines, at: 260_000 + textHold - 1, repeated: true).isEmpty,
          try step(lines, at: 260_000 + textHold, repeated: true).count == 4
    else { throw Failure("Text did not settle at 100 ms across the four tile edges") }
    for (time, background) in [(UInt64(400_000), Backdrop.color), (UInt64(680_000), .gradient)] {
        let image = try syntheticFrame(target, lines: true, backdrop: background)
        let hidden = try step(image, at: time, damage: area)
        guard hidden.count == 4, hidden.allSatisfy({ $0.surface == nil }),
              try step(image, at: time + hold - 1, repeated: true).isEmpty,
              try step(image, at: time + hold, repeated: true).count == 4
        else { throw Failure("Video hold ended early or failed to restore") }
    }

    // Clear the chart and let the region go quiet. A single new edit should
    // settle on an idle desktop, even if a clean capture arrives in between.
    let blank = try syntheticFrame(target)
    let fast = UInt64(MotionMask.isolatedTextUS)
    let unrelated = [CGRect(x: 1, y: 1, width: 1, height: 1)]
    guard fast == 50_000, try step(blank, at: 1_000_000).count == 4,
          try step(lines, at: 1_150_000, damage: area).isEmpty, tiles.nextReleaseUS == 50_000,
          try step(lines, at: 1_175_123, damage: unrelated).isEmpty, tiles.nextReleaseUS == 24_877,
          try step(lines, at: 1_150_000 + fast - 1, repeated: true).isEmpty, tiles.nextReleaseUS == 1,
          try step(lines, at: 1_150_000 + fast, repeated: true).count == 4, tiles.nextReleaseUS == nil
    else { throw Failure("An isolated text edit missed the fast deadline") }

    // Changes 70 ms apart must still count as motion after the short mask
    // has expired. Clean frames and timer callbacks must not reset it.
    guard try step(blank, at: 1_220_000, damage: area).count == 4,
          try step(lines, at: 1_290_000, damage: area).isEmpty, tiles.nextReleaseUS == 100_000,
          try step(lines, at: 1_340_000, repeated: true).isEmpty,
          try step(lines, at: 1_389_000, damage: unrelated).isEmpty,
          try step(lines, at: 1_390_000, repeated: true).count == 4
    else { throw Failure("Repeated changes bypassed the scrolling hold") }

    let video = try syntheticFrame(target, lines: true, backdrop: .gradient)
    guard try step(video, at: 1_500_000).count == 4,
          try step(lines, at: 1_550_000).isEmpty, tiles.nextReleaseUS == 200_000,
          try step(lines, at: 1_749_000, repeated: true).isEmpty,
          try step(lines, at: 1_750_000, repeated: true).count == 4
    else { throw Failure("A text edit shortened an active video hold") }

    // A recycled tile with two opposite corners must lose its old center.
    func dots(_ coordinates: [Int]) throws -> CVPixelBuffer {
        let frame = try syntheticFrame(target)
        guard CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess else { throw Failure("Lock failed") }
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { throw Failure("Missing test pixels") }
        for p in coordinates { memset(base + p * CVPixelBufferGetBytesPerRow(frame) + 4 * p, 255, 4) }
        return frame
    }
    func hasInk(_ surface: IOSurfaceRef, near p: Int) throws -> Bool {
        guard IOSurfaceLock(surface, .readOnly, nil) == 0 else { throw Failure("Tile lock failed") }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        for y in (p-1)...(p+1) {
            let pixel = IOSurfaceGetBaseAddress(surface) + y * IOSurfaceGetBytesPerRow(surface) + 4 * p
            if pixel.load(as: UInt32.self) != 0 { return true }
        }
        return false
    }
    let filled = try dots([8, 120, 240])
    _ = try step(filled, at: 2_000_000)
    guard let used = try step(filled, at: 2_250_000, repeated: true).first?.surface,
          IOSurfaceGetWidth(used) == 256, try hasInk(used, near: 120)
    else { throw Failure("Expected a full tile with ink in the center") }
    _ = try step(blank, at: 2_300_000)
    let reusedBefore = ProbeTiming.shared.value("surfaces.reused")
    let emptyBefore = ProbeTiming.shared.value("blocks.empty")
    tiles.pool.recycle([used])
    let corners = try dots([8, 240])
    _ = try step(corners, at: 2_600_000, damage: [CGRect(x: 8, y: 8, width: 1, height: 1),
                                          CGRect(x: 240, y: 240, width: 1, height: 1)])
    guard let reused = try step(corners, at: 2_650_000, repeated: true).first?.surface,
          used === reused, try hasInk(reused, near: 8), try hasInk(reused, near: 240),
          try !hasInk(reused, near: 120)
    else { throw Failure("A recycled sparse tile lost ink or retained its old center") }

    try expect(ProbeTiming.shared.value("surfaces.reused") == reusedBefore + 1 &&
               ProbeTiming.shared.value("blocks.empty") == emptyBefore + 62,
               "Expected 62 transparent blocks on one recycled tile")

    // Moving a single pixel must not replace a separate stationary tile,
    // even when many captures overlap or a full refresh becomes due.
    let original = try dots([80, 336])
    let shifted = try dots([81, 336])
    _ = try step(original, at: 3_000_000)
    let stationary = try step(original, at: 3_250_000, repeated: true)
    try expect(Set(stationary.map(\.index)) == [0, 4], "Expected two separate tiles")
    let stroke = CGRect(x: 80, y: 80, width: 2, height: 2)
    let moved = try step(shifted, at: 3_400_000, damage: Array(repeating: stroke, count: 256))
    guard tiles.damage.markedBlocks == 1, moved.map(\.index) == [0], moved[0].surface == nil,
          try step(shifted, at: 3_449_000, repeated: true).isEmpty
    else { throw Failure("A single-pixel move touched another tile or settled too soon") }
    try expect(tiles.hasLaterRelease(at: 3_449_000) && !tiles.hasLaterRelease(at: 3_450_000),
               "Final release was treated as an intermediate timer")
    let halo = CGRect(x: 319, y: 336, width: 1, height: 1)
    try expect(tiles.isSparseChange([stroke]) && !tiles.isSparseChange([target.frame]) &&
               !tiles.isSparseChange([]), "Adaptive delay accepted dense or missing damage")
    try expect(tiles.canWaitForRelease([stroke], at: 3_449_000) &&
               !tiles.canWaitForRelease([stroke], at: 3_450_000) &&
               !tiles.canWaitForRelease([stroke, halo], at: 3_449_000) &&
               !tiles.canWaitForRelease([.null], at: 3_449_000) &&
               !tiles.canWaitForRelease([], at: 3_449_000),
               "Waiting for a release could hide a changed correction or defer the last scan")
    let restored = try step(shifted, at: 3_450_000, repeated: true)
    guard restored.map(\.index) == [0], restored[0].surface != nil,
          try step(shifted, at: 4_000_000, damage: [stroke]).isEmpty, !tiles.damage.partial
    else { throw Failure("A local edit or periodic scan rewrote stationary text") }
}

// The same edit on a full block and a partial block should use the same
// timer. A 4K screen ends in a 16-pixel row. Also exercise odd corners.
private func checkEdgeTiming(_ gpu: Renderer) throws {
    func check(_ w: Int, _ h: Int, x: Int, y: Int, expected: Int, gradient: Bool = false) throws {
        let renderer = try TileRenderer(gpu, width: w, height: h)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,
                                                            width: w, height: h, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let image = gpu.device.makeTexture(descriptor: desc) else { throw Failure("No edge texture") }
        let options = Options(offset: 0.14, pixels: 1, overlay: 1)
        let region = MTLRegionMake2D(x, y, min(32, w-x), min(32, h-y))
        func upload(_ pixels: [UInt32], to area: MTLRegion) {
            pixels.withUnsafeBytes {
                image.replace(region: area, mipmapLevel: 0, withBytes: $0.baseAddress!,
                              bytesPerRow: area.size.width * 4)
            }
        }
        upload(Array(repeating: 0xff000000, count: w*h), to: MTLRegionMake2D(0, 0, w, h))
        try commitAndWait(renderer.scan(image, options, repeated: false, nowUS: 0))
        var pixels = [UInt32](repeating: 0xff000000, count: region.size.width * region.size.height)
        if gradient {
            for i in pixels.indices { pixels[i] |= UInt32(20 + (i % region.size.width) % 16) * 0x010101 }
        } else {
            pixels[pixels.count-1] = 0xffffffff
        }
        upload(pixels, to: region)
        let hint = CGRect(x: x, y: y, width: region.size.width, height: region.size.height)
        try commitAndWait(renderer.scan(image, options, repeated: false, dirtyRects: [hint], nowUS: 300_000))
        try expect(renderer.nextReleaseUS == expected * 1_000, "Incorrect hold at \(x),\(y) on \(w)x\(h)")
        try commitAndWait(renderer.scan(image, options, repeated: true, nowUS: UInt64(300 + expected) * 1_000))
        try expect(renderer.nextReleaseUS == nil, "Edge hold did not expire")
        if expected == 50 {
            pixels[pixels.count-1] = 0xff000000
            upload(pixels, to: region)
            try commitAndWait(renderer.scan(image, options, repeated: false, nowUS: 370_000))
            try expect(renderer.nextReleaseUS == 100_000, "Repeated edge changes bypassed the scroll hold")
        }
    }
    try check(160, 128, x: 64, y: 64, expected: 50)
    try check(3840, 2160, x: 1920, y: 2144, expected: 50)
    try check(145, 128, x: 128, y: 32, expected: 50)
    try check(145, 111, x: 128, y: 96, expected: 50)
    try check(145, 111, x: 128, y: 96, expected: 250, gradient: true)
    try check(160, 112, x: 64, y: 96, expected: 250, gradient: true)
    try check(129, 128, x: 128, y: 32, expected: 250)
    try check(133, 101, x: 128, y: 96, expected: 250)
}

// Replace most of the picture with saturated pixels while a stationary
// mark is visible. Only damage clear of the mark may be deferred.
@MainActor private func checkVideoBatching(_ gpu: Renderer) throws {
    let target = Target(id: 0, frame: CGRect(x: 0, y: 0, width: 512, height: 384), scale: 1,
                        refresh: 120, name: "Synthetic", vendor: 0, model: 0, serial: 0)
    let options = Options(offset: 0.14, pixels: 1, overlay: 1, adaptive: 1)
    func frame(_ color: UInt32, mark: Bool) throws -> CVPixelBuffer {
        let image = try syntheticFrame(target)
        guard CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else { throw Failure("Lock failed") }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let base = CVPixelBufferGetBaseAddress(image) else { throw Failure("Missing video pixels") }
        let pitch = CVPixelBufferGetBytesPerRow(image)
        for y in 0..<target.height {
            let row = (base + y * pitch).assumingMemoryBound(to: UInt32.self)
            row.update(repeating: color, count: 384)
        }
        if mark { (base + 80 * pitch + 480 * 4).storeBytes(of: UInt32.max, as: UInt32.self) }
        return image
    }

    let red = try frame(0xffff3030, mark: true)
    let blue = try frame(0xff3030ff, mark: true)
    let clear = try frame(0xff3030ff, mark: false)
    let tiles = try TileRenderer(gpu, width: target.width, height: target.height)
    let textures = try CaptureTextures(gpu.device)
    @discardableResult
    func step(_ image: CVPixelBuffer, at ms: UInt64) throws -> [TilePatch] {
        let (holder, source) = try textures.wrap(image)
        defer { withExtendedLifetime(holder) {} }
        try commitAndWait(tiles.scan(source, options, repeated: false, nowUS: ms * 1_000))
        _ = tiles.nextReleaseUS
        let update = try tiles.render(source)
        if let write = update.command { try commitAndWait(write) }
        return update.patches
    }
    try step(red, at: 0)
    try step(red, at: 250)
    try step(blue, at: 270)
    let strip = CGRect(x: 0, y: 0, width: 384, height: target.height)
    let edge = CGRect(x: 0, y: 0, width: 480, height: target.height)
    let dot = CGRect(x: 480, y: 80, width: 1, height: 1)
    try expect(!tiles.canWaitForRelease([strip], at: 271_000), "Joined active video to a text timer")
    try expect(tiles.canBatchVideo([strip]), "Static text outside a video blocked batching")
    try expect(!tiles.canBatchVideo([target.frame]) && !tiles.canBatchVideo([strip, dot]) &&
               !tiles.canBatchVideo([edge]) && !tiles.canBatchVideo([dot]) &&
               !tiles.canBatchVideo([strip, .null]) && !tiles.canBatchVideo([]),
               "Unsafe damage was deferred")
    let caption = CGRect(x: 448.5, y: 64, width: 32, height: 32)
    let margin = CGRect(x: 420, y: 0, width: 4, height: 4)
    try expect(Feed.matches(red, blue, in: [margin, caption]), "Unchanged areas did not match")
    try expect(!Feed.matches(blue, clear, in: [margin, caption]), "Missed a changed pixel in the last rectangle")
    try expect(tiles.canBatchVideo([strip, caption]) { Feed.matches(red, blue, in: [$0]) },
               "A redundant caption report blocked batching")
    try expect(!tiles.canBatchVideo([strip, caption]) { Feed.matches(blue, clear, in: [$0]) },
               "A one-pixel change in the caption was deferred")
    try expect(!tiles.canBatchVideo([target.frame]) { _ in true }, "Compared an entire frame on the CPU")
    let removals = try step(clear, at: 280)
    try expect(removals.contains { $0.surface == nil }, "Empty video left a caption behind")
    try expect(tiles.canBatchVideo([target.frame]) && tiles.nextReleaseUS == 50_000, "Lost the shorter text deadline during video")
    try expect(!tiles.canBatchVideo([target.frame, .null]), "Empty video accepted invalid damage")
    let repeated = try step(clear, at: 281)
    try expect(repeated.isEmpty, "Repainted an empty video frame")
    try step(clear, at: 430)
    try expect(!tiles.canBatchVideo([target.frame]), "A short remaining hold was mistaken for active video")

    // Feed a burst and pause on text. There is no extra capture to rescue
    // a dropped last frame or a forgotten timer.
    let layer = CALayer()
    layer.frame = target.frame
    let ready = DispatchSemaphore(value: 0)
    let feed = Feed(gpu, layer, target, options) { error in if error == nil { ready.signal() } }
    defer { feed.end() }
    let blank = try syntheticFrame(target)
    let lines = try syntheticFrame(target, lines: true)
    feed.work.sync { feed.receive(blank) }
    try waitForPanel("Video fixture did not start") { ready.wait(timeout: .now()) == .success }
    let duplicate = try syntheticFrame(target)
    try feed.work.sync {
        let skipped = ProbeTiming.shared.value("captures.unchanged")
        var submitted = false
        feed.receive(duplicate, dirtyRects: [dot, caption]) { command in
            submitted = true
            command.commit()
        }
        try expect(!submitted && ProbeTiming.shared.value("captures.unchanged") == skipped + 1,
                   "Unchanged damage submitted a Metal command")
    }
    // Keep two frames pending until the scan completes. Only the newly
    // published coverage can tell us whether this burst is safe to defer.
    let rebatched = ProbeTiming.shared.value("captures.rebatched")
    try feed.work.sync {
        var held: MTLCommandBuffer?
        feed.receive(clear) { held = $0 }
        guard let held else { throw Failure("Could not hold the first video scan") }
        feed.receive(blank, dirtyRects: [strip])
        feed.receive(clear, dirtyRects: [strip])
        held.commit()
    }
    try waitForPanel("A busy video burst did not reuse the new coverage") {
        ProbeTiming.shared.value("captures.rebatched") > rebatched
    }
    let before = ProbeTiming.shared.value("captures.deferred")
    for i in 0..<14 {
        feed.work.sync { feed.receive(i.isMultiple(of: 2) ? clear : blank, dirtyRects: [target.frame]) }
        events(0.006)
    }
    feed.work.sync { feed.receive(lines, dirtyRects: [target.frame]) }
    try expect(ProbeTiming.shared.value("captures.deferred") > before, "No video analysis was deferred")
    try waitForPanel("Correction did not return on the last frame after pause") {
        layer.sublayers?.count == 4 && feed.work.sync { !feed.isDrawing }
    }
    try feed.work.sync {
        var submitted = false
        feed.receive(blank, dirtyRects: [target.frame]) { command in
            submitted = true
            command.commit()
        }
        try expect(submitted, "A visible correction survived the next large edit")
    }
    try waitForPanel("Resumed video left stale pixels") { (layer.sublayers ?? []).isEmpty }
}

@MainActor private func checkZeroProfile(_ gpu: Renderer) throws {
    let target = Target(id: 0, frame: CGRect(x: 0, y: 0, width: 512, height: 384), scale: 1,
                        refresh: 120, name: "Synthetic", vendor: 0, model: 0, serial: 0)
    let layer = CALayer()
    layer.frame = target.frame
    let zero = Options(offset: 0, pixels: 1, overlay: 1, split: 1, adaptive: 1)
    try expect(!zero.hasCorrection && Options(offset: 0, horizontal: 0.1).hasCorrection &&
               Options(offset: 0, red: SIMD2(0, -0.1)).hasCorrection &&
               Options(offset: 0, blue: SIMD2(0.1, 0)).hasCorrection, "Incorrect zero profile")
    let ready = DispatchSemaphore(value: 0)
    let interrupted = DispatchSemaphore(value: 0)
    let skips = ProbeTiming.shared.value("captures.bypassed")
    let feed = Feed(gpu, layer, target, zero) { error in
        if error == nil { ready.signal() } else { interrupted.signal() }
    }
    defer { feed.end() }
    let blank = try syntheticFrame(target)
    let lines = try syntheticFrame(target, lines: true)
    func send(_ image: CVPixelBuffer) throws {
        try feed.work.sync {
            var submitted = false
            feed.receive(image) { _ in submitted = true }
            try expect(!submitted, "Zero profile submitted a GPU scan")
        }
    }
    try send(blank)
    try waitForPanel("Zero profile did not confirm startup") { ready.wait(timeout: .now()) == .success }
    try send(lines)
    // A channel-only edit must restore the latest image without a new capture.
    let rgb = Options(offset: 0, pixels: 1, overlay: 1, green: SIMD2(0, 0.14))
    feed.update(rgb)
    events(0.08)
    try expect((layer.sublayers ?? []).isEmpty, "Returning from zero skipped the startup hold")
    try waitForPanel("RGB trim did not restore the latest image") {
        layer.sublayers?.count == 4 && feed.work.sync { !feed.isDrawing }
    }
    // Turn off while a scan is still queued. The old result must drain
    // without leaving either its tiles or a pending motion timer on screen.
    let pending: MTLCommandBuffer = try feed.work.sync {
        var scan: MTLCommandBuffer?
        feed.receive(lines) { scan = $0 }
        guard let scan else { throw Failure("Expected an active scan before switching to zero") }
        return scan
    }
    feed.update(zero)
    feed.work.sync { pending.commit() }
    try waitForPanel("Zero profile did not clear old output") {
        (layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }
    try send(blank)
    try send(lines)
    try expect(ProbeTiming.shared.value("captures.bypassed") == skips + 4, "Wrong bypass count")
    try expect(ready.wait(timeout: .now()) != .success, "Duplicate startup confirmation")
    feed.work.sync { feed.stoppedFrame() }
    feed.stoppedWithError(NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userStopped.rawValue))
    try expect(interrupted.wait(timeout: .now()) == .success && feed.end() == .userStopped,
               "Zero profile lost the capture interruption")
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

// No physical panel or new capture is needed to clear the last overlay.
@MainActor private func checkLastCapture(_ gpu: Renderer) throws {
    let target = Target(id: 0, frame: CGRect(x: 0, y: 0, width: 512, height: 512), scale: 1,
                        refresh: 120, name: "Synthetic", vendor: 0, model: 0, serial: 0)
    let layer = CALayer()
    layer.frame = target.frame
    let ready = DispatchSemaphore(value: 0)
    let options = Options(offset: 0.14, pixels: 1, overlay: 1)
    let feed = Feed(gpu, layer, target, options) { error in if error == nil { ready.signal() } }
    defer { feed.end() }
    let blank = try syntheticFrame(target)
    let lines = try syntheticFrame(target, lines: true)
    feed.work.sync { feed.receive(blank) }
    try waitForPanel("Idle fixture did not start") { ready.wait(timeout: .now()) == .success }
    feed.work.sync { feed.receive(lines) }
    try waitForPanel("Text did not settle before last capture") {
        layer.sublayers?.count == 4 && feed.work.sync { !feed.isDrawing }
    }
    let dot = CGRect(x: 0, y: 0, width: 1, height: 1)
    let identical = ProbeTiming.shared.value("checks.identical")
    let fallback = ProbeTiming.shared.value("checks.fallback")
    let changed = ProbeTiming.shared.scanCount(trigger: "fallback.changed")
    weak var baseline: NSObject?
    try feed.work.sync {
        try autoreleasepool {
            let token = NSObject()
            baseline = token
            for _ in 0..<8 {
                feed.receive(try syntheticFrame(target, lines: true, token: token), dirtyRects: [dot])
            }
        }
    }
    try waitForPanel("Duplicate burst was not checked") {
        ProbeTiming.shared.value("checks.identical") == identical + 1
    }
    // Too large for the quick comparison. The initial sparse GPU scan
    // finds no motion, so no separate settle command is due.
    let large = CGRect(x: 0, y: 0, width: 512, height: 144)
    let unchanged = try syntheticFrame(target, lines: true)
    let another = try syntheticFrame(target, lines: true)
    let bytes = ProbeTiming.shared.value("checks.bytes")
    func burst(endingWith last: CVPixelBuffer) throws {
        feed.work.sync { feed.receive(unchanged, dirtyRects: [large]) }
        try waitForPanel("First report did not finish") { feed.work.sync { !feed.isDrawing } }
        feed.work.sync { feed.receive(last, dirtyRects: [large]) }
    }
    try burst(endingWith: another)
    try waitForPanel("Two unchanged large reports lost their reference") {
        ProbeTiming.shared.value("checks.identical") == identical + 2
    }
    feed.work.sync {}
    try expect(ProbeTiming.shared.value("checks.fallback") == fallback && baseline == nil,
               "Duplicate damage woke Metal again or retained the previous buffer")
    let compared = ProbeTiming.shared.value("checks.bytes") - bytes
    try expect(compared > 0 && compared < 2 * target.width * target.height * 4,
               "Quiet verification must inspect visible regions without comparing two whole images")
    let before = ProbeTiming.shared.value("captures.unchanged")
    // The final frame removes all text, but reports only an unchanged corner.
    feed.work.sync { feed.receive(blank, dirtyRects: [dot]) }
    try expect(ProbeTiming.shared.value("captures.unchanged") == before + 1, "Did not exercise duplicate path")
    try waitForPanel("A partial final report left stale layers at idle") {
        (layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }

    try expect(ProbeTiming.shared.value("checks.fallback") == fallback + 1,
               "An omitted change should require exactly one fallback scan")

    // Also exercise a real partial scan. The reported corner changes, but
    // the text disappears outside the reported rectangle.
    let corner = try syntheticFrame(target)
    guard CVPixelBufferLockBaseAddress(corner, []) == kCVReturnSuccess else { throw Failure("Lock failed") }
    CVPixelBufferGetBaseAddress(corner)?.storeBytes(of: UInt32(0xff3030ff), as: UInt32.self)
    CVPixelBufferUnlockBaseAddress(corner, [])
    feed.work.sync { feed.receive(lines) }
    try waitForPanel("Text did not return for the sparse scan") {
        layer.sublayers?.count == 4 && feed.work.sync { !feed.isDrawing }
    }
    let sparse = ProbeTiming.shared.value("scan.sparse")
    let merged = ProbeTiming.shared.value("checks.merged")
    feed.work.sync { feed.receive(corner, dirtyRects: [dot]) }
    try expect(ProbeTiming.shared.value("scan.sparse") == sparse + 1, "Did not exercise sparse scan")
    try waitForPanel("A sparse final scan left stale layers at idle") {
        (layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }
    try expect(ProbeTiming.shared.value("checks.merged") == merged + 1,
               "The motion deadline did not verify omitted damage")
    events(0.9)
    try expect(ProbeTiming.shared.value("checks.fallback") == fallback + 1 &&
               ProbeTiming.shared.value("checks.merged") == merged + 1,
               "A late scan woke Metal after motion settled")
    // No old correction is visible now. A partial update that introduces
    // text needs only a timer pass to release it. A later unreported removal
    // in the second frame of a burst must still clear that text.
    feed.work.sync { feed.receive(blank) }
    try waitForPanel("Blank capture did not settle") { feed.work.sync { !feed.isDrawing } }
    let timers = ProbeTiming.shared.scanCount(mode: "verify.timers")
    let area = CGRect(x: 224, y: 224, width: 64, height: 64)
    feed.work.sync { feed.receive(lines, dirtyRects: [area]) }
    try waitForPanel("Timer release did not restore text") {
        layer.sublayers?.count == 4 && feed.work.sync { !feed.isDrawing }
    }
    try expect(ProbeTiming.shared.scanCount(mode: "verify.timers") == timers + 1,
               "A settle without visible ink rescanned the image")
    let gpuHits = ProbeTiming.shared.value("checks.gpuMatch")
    try burst(endingWith: blank)
    try expect(ProbeTiming.shared.value("checks.gpuMatch") == gpuHits + 1,
               "The first stable capture did not reuse the scan for verification")
    try waitForPanel("The second report hid a removal outside its bounds") {
        (layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }
    try expect(ProbeTiming.shared.scanCount(trigger: "fallback.changed") == changed + 2 &&
               ProbeTiming.shared.value("checks.fallback") == fallback + 2,
               "A burst with omitted damage must trigger a single corrective scan")
    // A motion scan must break the no-motion chain, even if the newest
    // image returns to the exact pixels of the original reference.
    feed.work.sync { feed.receive(lines) }
    try waitForPanel("Missing initial text before reversion") {
        layer.sublayers?.count == 4 && feed.work.sync { !feed.isDrawing }
    }
    feed.work.sync { feed.receive(unchanged, dirtyRects: [large]) }
    try waitForPanel("Partial report did not drain") { feed.work.sync { !feed.isDrawing } }
    feed.work.sync { feed.receive(blank, dirtyRects: [area]) }
    try waitForPanel("The intermediate removal left visible text") {
        (layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }
    feed.work.sync { feed.receive(another, dirtyRects: [area]) }
    try waitForPanel("Returning to the reference failed to restore the four tiles") {
        layer.sublayers?.count == 4 && feed.work.sync { !feed.isDrawing }
    }
    try checkPending(feed, layer, target, blank)
}

// Coalescing must preserve changes introduced by a frame that never reached
// Metal. The replacement carries a small damage list far from the text.
@MainActor private func checkPending(_ feed: Feed, _ layer: CALayer, _ target: Target, _ blank: CVPixelBuffer) throws {
    // Each queued capture contributes a different half of the lines. The
    // second image includes both halves, so all four tiles must settle.
    let replacements = ProbeTiming.shared.value("captures.replaced")
    let both = try syntheticFrame(target, lines: true)
    let left = try syntheticFrame(target, lines: true)
    guard CVPixelBufferLockBaseAddress(left, []) == kCVReturnSuccess else { throw Failure("Lock failed") }
    if let base = CVPixelBufferGetBaseAddress(left) {
        for y in 224..<288 { memset(base + y * CVPixelBufferGetBytesPerRow(left) + 256 * 4, 0, 32 * 4) }
    }
    CVPixelBufferUnlockBaseAddress(left, [])
    try feed.work.sync {
        var held: MTLCommandBuffer?
        feed.receive(blank) { held = $0 }
        guard let held else { throw Failure("No initial pending scan") }
        feed.receive(left, dirtyRects: [CGRect(x: 224, y: 224, width: 32, height: 64)])
        feed.receive(both, dirtyRects: [CGRect(x: 256, y: 224, width: 32, height: 64)])
        held.commit()
    }
    try waitForPanel("Lost a pending damage interval") {
        layer.sublayers?.count == 4 && feed.work.sync { !feed.isDrawing }
    }
    feed.work.sync { feed.receive(blank) }
    try waitForPanel("Merged tiles were not removed") {
        (layer.sublayers ?? []).isEmpty && feed.work.sync { !feed.isDrawing }
    }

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

    try expect(ProbeTiming.shared.value("captures.replaced") == replacements + 2,
               "Replaced input count missed a capture interval")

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
}

// Test a transparent, click-through panel with synthetic pixels only.
@MainActor private func testPanel() throws {
    NSApp.setActivationPolicy(.accessory)
    NSApp.finishLaunching()
    let available = Target.available()
    guard available.count == 1, let t = available.first, Target.screen(for: t.id) != nil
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
}
