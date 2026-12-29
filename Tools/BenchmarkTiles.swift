import Foundation
import IOSurface
import Metal

// Offscreen and unpaced. The virtual clock advances at 120 Hz during motion.
// Retain only the latest published surface for each nonempty tile.
@main final class BenchmarkTiles {
    static let width = 4096, height = 2560
    let renderer: TileRenderer
    var options = Options(offset: 0.14, pixels: 2, overlay: 1)
    var active: [Int: TilePatch] = [:]
    var nowUS: UInt64 = 0

    init(_ gpu: Renderer) throws {
        renderer = try TileRenderer(gpu, width: Self.width, height: Self.height)
    }

    // Same 12 by 16 chart and five-row translation as Benchmark.swift.
    static func fill(_ texture: MTLTexture, movingWidth: Int) {
        var rows = [UInt32](repeating: 0xff101010, count: width * 32)
        for y in 0..<32 {
            for x in 0..<width {
                let line = (y + (x < movingWidth ? 5 : 0)) % 16
                if line < 8 && x % 12 < 8 { rows[y*width+x] = 0xffeeeeee }
            }
        }
        rows.withUnsafeBytes { bytes in
            for y in stride(from: 0, to: height, by: 32) {
                texture.replace(region: MTLRegionMake2D(0, y, width, 32), mipmapLevel: 0,
                                withBytes: bytes.baseAddress!, bytesPerRow: width * 4)
            }
        }
    }

    struct Sample {
        let wallUS, gpuUS, writeUS: Double
        let nextReleaseUS: Int?
        let patches, active, bytes: Int
    }

    private func finish(_ command: MTLCommandBuffer) throws -> Double {
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }
        let us = (command.gpuEndTime - command.gpuStartTime) * 1_000_000
        guard us > 0 else { throw Failure("Missing GPU timing") }
        return us
    }

    func step(_ image: MTLTexture, after us: UInt64, repeated: Bool = false,
              dirtyRects: [CGRect]? = nil) throws -> Sample {
        nowUS += us
        return try autoreleasepool {
            let start = DispatchTime.now().uptimeNanoseconds
            var gpuUS = try finish(renderer.scan(image, options, repeated: repeated,
                                                dirtyRects: dirtyRects, nowUS: nowUS))
            let deadline = renderer.nextReleaseUS
            let result = try renderer.render(image)
            var writeUS = 0.0
            if let command = result.command {
                writeUS = try finish(command)
                gpuUS += writeUS
            }
            var retired: [IOSurfaceRef] = []
            for patch in result.patches {
                if let old = active[patch.index]?.surface, retired.count < TilePool.countLimit {
                    retired.append(old)
                }
                active[patch.index] = patch.surface == nil ? nil : patch
            }
            if !retired.isEmpty { renderer.pool.recycle(retired) }
            let wallUS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000
            let bytes = active.values.compactMap(\.surface).reduce(0) { $0 + IOSurfaceGetAllocSize($1) }
            return Sample(wallUS: wallUS, gpuUS: gpuUS, writeUS: writeUS,
                          nextReleaseUS: deadline, patches: result.patches.count,
                          active: active.count, bytes: bytes)
        }
    }

    static func report(_ label: String, _ samples: [Sample]) {
        func stats(_ key: KeyPath<Sample, Double>) -> String {
            let values = samples.map { $0[keyPath: key] }.sorted()
            let n = values.count
            let median = (values[(n - 1) / 2] + values[n / 2]) / 2
            return String(format: "%.3f/%.3f", median, values[(n * 95 - 1) / 100])
        }
        let last = samples.last!
        print("\(label) n=\(samples.count) median/p95_us endToEnd=\(stats(\.wallUS)) gpu=\(stats(\.gpuUS)) write=\(stats(\.writeUS))" +
              " peak/final active=\(samples.map(\.active).max()!)/\(last.active)" +
              " bytes=\(samples.map(\.bytes).max()!)/\(last.bytes)")
    }

    static func run() throws {
        let gpu = try Renderer()
        let bench = try BenchmarkTiles(gpu)
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,
            width: width, height: height, mipmapped: false)
        spec.usage = .shaderRead
        spec.storageMode = .shared
        guard let a = gpu.device.makeTexture(descriptor: spec), let b = gpu.device.makeTexture(descriptor: spec)
        else { throw Failure("Cannot allocate synthetic inputs") }
        print("GPU \(gpu.device.name) \(width)x\(height) @2x Y=+0.14 X=0. Offscreen scan + optional write.")
        print("Bytes count active output IOSurfaces only. Excludes the idle pool, input, capture, UI and display memory.")
        fill(a, movingWidth: 0)
        let hold = UInt64(MotionMask.holdUS)
        let first = try bench.step(a, after: 0)
        let settled = try bench.step(a, after: hold, repeated: true)
        guard first.active == 0, first.nextReleaseUS == Int(hold), settled.nextReleaseUS == nil,
              settled.active > 0, settled.bytes > 0 else { throw Failure("Missing initial settle") }

        // Exercise the timer-only path on a settled image separately
        // from fresh captures that happen to contain identical pixels.
        var repeats: [Sample] = []
        for i in 0..<132 {
            let sample = try bench.step(a, after: 8_000, repeated: true)
            guard sample.patches == 0, sample.active == settled.active, sample.nextReleaseUS == nil
            else { throw Failure("Idle repeat changed the output or requested another wake-up") }
            if i >= 32 { repeats.append(sample) }
        }
        report("idleRepeat", repeats)

        // Each phase ends on input A. Identical pixels in distinct input textures
        // must reuse the settled output, even without a repeated-frame hint.
        for (area, targeted) in [(0, false), (width / 8, false), (width / 8, true), (width, false)] {
            fill(b, movingWidth: area)
            let damage = targeted ? [CGRect(x: 0, y: 0, width: area, height: height)] : nil
            var samples: [Sample] = []
            for i in 0..<132 {
                let delta = UInt64((i + 1) * 1_000_000 / 120 - i * 1_000_000 / 120)
                let sample = try bench.step(i.isMultiple(of: 2) ? b : a, after: delta, dirtyRects: damage)
                if i >= 32 { samples.append(sample) }
            }
            report("movingWidth=\(area) targeted=\(targeted)", samples)
            if area == 0 {
                guard samples.allSatisfy({ $0.patches == 0 && $0.active == settled.active })
                else { throw Failure("Static output changed") }
            } else if area < width {
                guard samples.allSatisfy({ $0.active > 0 && $0.active < settled.active })
                else { throw Failure("Localized motion did not remove only part of the overlay") }
            } else {
                guard samples.allSatisfy({ $0.active == 0 && $0.bytes == 0 })
                else { throw Failure("Full motion left active tiles") }
            }
        }

        // Measure the allocation and write pass at the end of a pause separately.
        var pauses: [Sample] = []
        for i in 0..<21 {
            let image = i.isMultiple(of: 2) ? a : b
            if i > 0 {
                // Simulate a scroll burst instead of a single isolated edit.
                let other = i.isMultiple(of: 2) ? b : a
                _ = try bench.step(image, after: 8_000)
                _ = try bench.step(other, after: 8_000)
                _ = try bench.step(image, after: 8_000)
            }
            let pending = try bench.step(image, after: UInt64(MotionMask.textHoldUS) - 1, repeated: true)
            let restored = try bench.step(image, after: 1, repeated: true)
            let stable = try bench.step(image, after: 8_000, repeated: true)
            guard pending.active == 0, pending.nextReleaseUS == 1, restored.nextReleaseUS == nil,
                  restored.active == settled.active, restored.patches == settled.active,
                  stable.patches == 0, stable.bytes == restored.bytes else { throw Failure("Invalid pause recovery") }
            pauses.append(restored)
        }
        report("pauseRestore", pauses)
        // Unlike the moving text above, a changing gradient must keep
        // the video hold on every block, including after a long burst.
        let row = (0..<width).map { UInt32(0xff000000) | UInt32(20 + $0 % 16) * 0x010101 }
        row.withUnsafeBytes { bytes in
            for y in 0..<height {
                b.replace(region: MTLRegionMake2D(0, y, width, 1), mipmapLevel: 0,
                          withBytes: bytes.baseAddress!, bytesPerRow: width * 4)
            }
        }
        var video: [Sample] = []
        for i in 0..<132 {
            let sample = try bench.step(i.isMultiple(of: 2) ? b : a, after: 8_000)
            guard sample.active == 0 else { throw Failure("Video retained a text overlay") }
            if i >= 32 { video.append(sample) }
        }
        let hidden = try bench.step(a, after: hold - 10_000, repeated: true)
        let resumed = try bench.step(a, after: 2_000, repeated: true)
        guard hidden.nextReleaseUS == 2_000, hidden.active == 0, resumed.active == settled.active
        else { throw Failure("Video hold did not survive the last text frame") }
        report("videoTransition", video)

        // Compare the same 160 output rectangles with dense text and with
        // just two occupied corner blocks. Shift edits force every write.
        var sparse = [UInt32](repeating: 0xff101010, count: width * height)
        for y in stride(from: 0, to: height, by: 256) {
            for x in stride(from: 0, to: width, by: 256) {
                for p in [8, 240] { sparse[(y+p)*width+x+p] = 0xffffffff }
            }
        }
        sparse.withUnsafeBytes {
            b.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                      withBytes: $0.baseAddress!, bytesPerRow: width * 4)
        }
        for (label, image) in [("dense", a), ("corners", b)] {
            _ = try bench.step(image, after: 500_000)
            _ = try bench.step(image, after: hold, repeated: true)
            let empty = ProbeTiming.shared.value("blocks.empty")
            var samples: [Sample] = []
            for i in 0..<45 {
                bench.options.offset = bench.options.offset == 0.14 ? 0.16 : 0.14
                let sample = try bench.step(image, after: 100_000, repeated: true)
                guard sample.active == settled.active, sample.patches == settled.active, sample.writeUS > 0
                else { throw Failure("Incomplete write benchmark") }
                if i >= 5 { samples.append(sample) }
            }
            let skipped = ProbeTiming.shared.value("blocks.empty") - empty
            guard skipped == (label == "dense" ? 0 : 62 * settled.active * 45)
            else { throw Failure("Unexpected empty block count") }
            report(label, samples)
        }
        ProbeTiming.shared.report()
        print("PASS static reuse, localized removal, motion, pause recovery and sparse writes")
    }

    static func main() {
        alarm(45)
        do { try run() } catch { print("FAIL", error.localizedDescription); exit(1) }
    }
}
