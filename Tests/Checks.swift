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
    try checkDamageMap(gpu)
    try checkTileReuse()
    try checkTiles(gpu)
    try checkEdgeTiming(gpu)
    try checkVideoBatching(gpu)
    try checkZeroProfile(gpu)
    try checkPreviews(gpu)
    try checkCaptureTexture(gpu)
}

@MainActor private func checkDisplayRules() throws {
    try expect(Live.captureInterval(for: 60) == CMTime(value: 1, timescale: 60), "60 Hz capture interval")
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

private func checkTileReuse() throws {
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

private func checkDamageMap(_ gpu: Renderer) throws {
    // Odd dimensions leave a single pixel in the bottom-right block.
    let groups = MTLSize(width: 17, height: 13, depth: 1)
    let damage = try DamageMap(gpu.device, width: 513, height: 385, groups: groups)
    let blockCount = groups.width * groups.height
    let area = [CGRect(x: 224, y: 224, width: 64, height: 64)]
    let dot = CGRect(x: 512, y: 384, width: 1, height: 1)

    func expectScan(_ rects: [CGRect]?, at time: UInt64, blocks: Int, sparse: Bool) throws {
        damage.update(rects, nowMS: time)
        let bytes = damage.buffer.contents().assumingMemoryBound(to: UInt8.self)
        let marked = (0..<blockCount).reduce(0) { $0 + Int(bytes[$1]) }
        try expect(marked == blocks, "At \(time) ms expected \(blocks) dirty blocks, got \(marked)")
        try expect(damage.sparse == sparse, "Unexpected scan mode at \(time) ms")
    }

    let raw = dot.dictionaryRepresentation
    try expect(DamageMap.rectangles([raw]) == [dot], "Could not decode a rectangle dictionary")
    try expect(DamageMap.rectangles([dot]) == [dot], "Could not decode a bridged rectangle")
    try expect(DamageMap.rectangles([raw, ["X": 0]] as [Any]) == nil, "Accepted a corrupted damage list")
    try expect(DamageMap.rectangles(Array(repeating: raw, count: 257)) == nil, "Accepted too many hints")

    let merged = DamageMap.merging(area, [dot])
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
    try expect(!damage.needsFullScan(at: 3999) && damage.needsFullScan(at: 4000) &&
               damage.needsFullScan(at: 2999), "Incorrect refresh deadline for unchanged frames")
    try expectScan(merged, at: 3001, blocks: 5, sparse: true)
    try expectScan(DamageMap.merging([.null], area), at: 3002, blocks: blockCount, sparse: false)
    let dense = CGRect(x: 0, y: 0, width: 500, height: 300)
    try expectScan([dense], at: 3003, blocks: 160, sparse: false)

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
    for (i, reason) in reasons.enumerated() {
        let expected = reason == "invalidBounds" ? 2 : 1
        try expect(ProbeTiming.shared.value("scan.full." + reason) == before[i] + expected,
                   "Wrong full scan count for " + reason)
    }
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
    let skipped = ProbeTiming.shared.value("passes.skippedInk")
    guard try step(lines, at: 0).isEmpty, try step(lines, at: hold - 1, repeated: true).isEmpty
    else { throw Failure("Tiles appeared before the motion hold elapsed") }
    let added = try step(lines, at: hold, repeated: true)
    let surfaces = added.compactMap(\.surface)
    let bytes = surfaces.reduce(0) { $0 + IOSurfaceGetAllocSize($1) }
    guard added.count == 4, surfaces.count == 4, bytes > 0, bytes < target.width * target.height * 4
    else { throw Failure("Expected four small correction surfaces, got \(surfaces.count) using \(bytes) bytes") }
    guard try step(lines, at: hold + 1).isEmpty else { throw Failure("Unchanged tiles were rewritten") }
    try expect(ProbeTiming.shared.value("passes.skippedInk") == skipped + 2,
               "Expected to skip the ink pass before release and on unchanged input")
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
    guard Set(removed.map(\.index)) == Set(added.map(\.index)), removed.allSatisfy({ $0.surface == nil })
    else { throw Failure("Tile removals did not match the previous output") }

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

    // Clear the chart and let the region go quiet. A single new edit should
    // settle on an idle desktop, even if a clean capture arrives in between.
    let blank = try syntheticFrame(target)
    let fast = UInt64(MotionMask.isolatedTextMS)
    let unrelated = [CGRect(x: 1, y: 1, width: 1, height: 1)]
    guard fast == 50, try step(blank, at: 1000).count == 4,
          try step(lines, at: 1150, damage: area).isEmpty, tiles.nextReleaseMS == 50,
          try step(lines, at: 1175, damage: unrelated).isEmpty, tiles.nextReleaseMS == 25,
          try step(lines, at: 1150 + fast - 1, repeated: true).isEmpty, tiles.nextReleaseMS == 1,
          try step(lines, at: 1150 + fast, repeated: true).count == 4, tiles.nextReleaseMS == nil
    else { throw Failure("An isolated text edit missed the fast deadline") }

    // Changes 70 ms apart must still count as motion after the short mask
    // has expired. Clean frames and timer callbacks must not reset it.
    guard try step(blank, at: 1220, damage: area).count == 4,
          try step(lines, at: 1290, damage: area).isEmpty, tiles.nextReleaseMS == 100,
          try step(lines, at: 1340, repeated: true).isEmpty,
          try step(lines, at: 1389, damage: unrelated).isEmpty,
          try step(lines, at: 1390, repeated: true).count == 4
    else { throw Failure("Repeated changes bypassed the scrolling hold") }

    let video = try syntheticFrame(target, lines: true, backdrop: .gradient)
    guard try step(video, at: 1500).count == 4,
          try step(lines, at: 1550).isEmpty, tiles.nextReleaseMS == 200,
          try step(lines, at: 1749, repeated: true).isEmpty,
          try step(lines, at: 1750, repeated: true).count == 4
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
    _ = try step(filled, at: 2000)
    guard let used = try step(filled, at: 2250, repeated: true).first?.surface,
          IOSurfaceGetWidth(used) == 256, try hasInk(used, near: 120)
    else { throw Failure("Expected a full tile with ink in the center") }
    _ = try step(blank, at: 2300)
    let reusedBefore = ProbeTiming.shared.value("surfaces.reused")
    let emptyBefore = ProbeTiming.shared.value("blocks.empty")
    tiles.pool.recycle([used])
    let corners = try dots([8, 240])
    _ = try step(corners, at: 2600, damage: [CGRect(x: 8, y: 8, width: 1, height: 1),
                                          CGRect(x: 240, y: 240, width: 1, height: 1)])
    guard let reused = try step(corners, at: 2650, repeated: true).first?.surface,
          used === reused, try hasInk(reused, near: 8), try hasInk(reused, near: 240),
          try !hasInk(reused, near: 120)
    else { throw Failure("A recycled sparse tile lost ink or retained its old center") }

    try expect(ProbeTiming.shared.value("surfaces.reused") == reusedBefore + 1 &&
               ProbeTiming.shared.value("blocks.empty") == emptyBefore + 62,
               "Expected 62 transparent blocks on one recycled tile")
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
        try commitAndWait(renderer.scan(image, options, repeated: false, nowMS: 0))
        var pixels = [UInt32](repeating: 0xff000000, count: region.size.width * region.size.height)
        if gradient {
            for i in pixels.indices { pixels[i] |= UInt32(20 + (i % region.size.width) % 16) * 0x010101 }
        } else {
            pixels[pixels.count-1] = 0xffffffff
        }
        upload(pixels, to: region)
        let hint = CGRect(x: x, y: y, width: region.size.width, height: region.size.height)
        try commitAndWait(renderer.scan(image, options, repeated: false, dirtyRects: [hint], nowMS: 300))
        try expect(renderer.nextReleaseMS == expected, "Incorrect hold at \(x),\(y) on \(w)x\(h)")
        try commitAndWait(renderer.scan(image, options, repeated: true, nowMS: UInt64(300 + expected)))
        try expect(renderer.nextReleaseMS == nil, "Edge hold did not expire")
        if expected == 50 {
            pixels[pixels.count-1] = 0xff000000
            upload(pixels, to: region)
            try commitAndWait(renderer.scan(image, options, repeated: false, nowMS: 370))
            try expect(renderer.nextReleaseMS == 100, "Repeated edge changes bypassed the scroll hold")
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
    func step(_ image: CVPixelBuffer, at ms: UInt64) throws {
        let (holder, source) = try textures.wrap(image)
        defer { withExtendedLifetime(holder) {} }
        try commitAndWait(tiles.scan(source, options, repeated: false, nowMS: ms))
        let update = try tiles.render(source)
        if let write = update.command { try commitAndWait(write) }
    }
    try step(red, at: 0)
    try step(red, at: 250)
    try step(blue, at: 270)
    let strip = CGRect(x: 0, y: 0, width: 384, height: target.height)
    let edge = CGRect(x: 0, y: 0, width: 480, height: target.height)
    let dot = CGRect(x: 480, y: 80, width: 1, height: 1)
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
    try step(clear, at: 280)
    try expect(tiles.canBatchVideo([target.frame]) && tiles.nextReleaseMS == 50, "Lost the shorter text deadline during video")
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
