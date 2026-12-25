import Foundation
import IOSurface
import Metal

// Offscreen and unpaced. The virtual clock advances at 120 Hz during motion.
// Retain only the latest published surface for each nonempty tile.
@main final class BenchmarkTiles {
    static let width = 4096, height = 2560
    let renderer: TileRenderer
    let options = Options(offset: 0.14, pixels: 2, overlay: 1)
    var active: [Int: TilePatch] = [:]
    var nowMS: UInt64 = 0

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
        let wallMS, gpuMS: Double
        let patches, active, bytes: Int
    }

    private func finish(_ command: MTLCommandBuffer) throws -> Double {
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }
        let ms = (command.gpuEndTime - command.gpuStartTime) * 1000
        guard ms > 0 else { throw Failure("Missing GPU timing") }
        return ms
    }

    func step(_ image: MTLTexture, after ms: UInt64, repeated: Bool = false,
              dirtyRects: [CGRect]? = nil) throws -> Sample {
        nowMS += ms
        return try autoreleasepool {
            let start = DispatchTime.now().uptimeNanoseconds
            var gpuMS = try finish(renderer.scan(image, options, repeated: repeated,
                                                dirtyRects: dirtyRects, nowMS: nowMS))
            let result = try renderer.render(image)
            if let command = result.command { gpuMS += try finish(command) }
            for patch in result.patches {
                active[patch.index] = patch.surface == nil ? nil : patch
            }
            let wallMS = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            let bytes = active.values.compactMap(\.surface).reduce(0) { $0 + IOSurfaceGetAllocSize($1) }
            return Sample(wallMS: wallMS, gpuMS: gpuMS, patches: result.patches.count,
                          active: active.count, bytes: bytes)
        }
    }

    static func report(_ label: String, _ samples: [Sample]) {
        func stats(_ key: KeyPath<Sample, Double>) -> String {
            let values = samples.map { $0[keyPath: key] }.sorted()
            return String(format: "%.3f/%.3f", values[values.count / 2], values[(values.count * 95 - 1) / 100])
        }
        let last = samples.last!
        print("\(label) n=\(samples.count) median/p95_ms endToEnd=\(stats(\.wallMS)) gpu=\(stats(\.gpuMS))" +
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
        print("Bytes count active output IOSurfaces only. No input, capture, UI or display memory.")
        fill(a, movingWidth: 0)
        let hold = UInt64(MotionMask.holdMS)
        let first = try bench.step(a, after: 0)
        let settled = try bench.step(a, after: hold, repeated: true)
        guard first.active == 0, settled.active > 0, settled.bytes > 0 else { throw Failure("Missing initial settle") }

        // Each phase ends on input A. Identical pixels in distinct input textures
        // must reuse the settled output, even without a repeated-frame hint.
        for (area, targeted) in [(0, false), (width / 8, false), (width / 8, true), (width, false)] {
            fill(b, movingWidth: area)
            let damage = targeted ? [CGRect(x: 0, y: 0, width: area, height: height)] : nil
            var samples: [Sample] = []
            for i in 0..<132 {
                let delta = UInt64((i+1)*1000/120 - i*1000/120)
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
            if i > 0 { _ = try bench.step(image, after: 8) }
            let pending = try bench.step(image, after: UInt64(MotionMask.textHoldMS) - 1, repeated: true)
            let restored = try bench.step(image, after: 1, repeated: true)
            let stable = try bench.step(image, after: 8, repeated: true)
            guard pending.active == 0, restored.active == settled.active, restored.patches == settled.active,
                  stable.patches == 0, stable.bytes == restored.bytes else { throw Failure("Invalid pause recovery") }
            pauses.append(restored)
        }
        report("pauseRestore", pauses)
        print("PASS static reuse, localized removal, empty full-motion output and pause recovery")
    }

    static func main() {
        alarm(45)
        do { try run() } catch { print("FAIL", error.localizedDescription); exit(1) }
    }
}
