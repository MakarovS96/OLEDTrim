import Foundation
import Metal

// Repeat the same sparse damage on a uniform image. The frame clock for the
// shader is deterministic. The actual arrival, commit and GPU times are not.
@main enum ReplayScans {
    static func main() throws {
        let gpu = try Renderer()
        let width = 4096, height = 2560
        let tiles = try TileRenderer(gpu, width: width, height: height)
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,
                                                            width: width, height: height, mipmapped: false)
        spec.storageMode = .shared
        spec.usage = .shaderRead
        guard let frame = gpu.device.makeTexture(descriptor: spec) else { throw Failure("No texture") }
        let options = Options(offset: 0.14, pixels: 2, overlay: 1, adaptive: 1)
        let pixels = [UInt32](repeating: 0xff161616, count: width * height)
        pixels.withUnsafeBytes {
            frame.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                          withBytes: $0.baseAddress!, bytesPerRow: width * 4)
        }
        let clock = DispatchSemaphore(value: 0)
        let base = DispatchTime.now()
        for i in 0..<324 {
            try autoreleasepool {
                let offset = [0, 1_200, 1_200, 0][i % 4]
                let step = i * 1_000_000 / 60
                let x = 32 * (1 + min(i % 120, 120 - i % 120))
                let rect = CGRect(x: x, y: 128, width: 640, height: 320)
                let tick = UInt64(1_000_000 + step)
                let due = base + .microseconds(step)
                _ = clock.wait(timeout: due)
                let arrival = DispatchTime.now()
                if offset > 0 { _ = clock.wait(timeout: arrival + .microseconds(offset)) }
                let cmd = try tiles.scan(frame, options, repeated: false, dirtyRects: [rect], nowUS: tick)
                let submit = DispatchTime.now().uptimeNanoseconds
                cmd.commit()
                cmd.waitUntilCompleted()
                if let error = cmd.error { throw error }
                tiles.metalProbe?.completed(pass: i, phase: "gpuScan")
                print("RESULT", i, offset, x, tick, tiles.damage.markedBlocks, due.uptimeNanoseconds,
                      arrival.uptimeNanoseconds, submit, cmd.gpuStartTime, cmd.gpuEndTime)
            }
        }
        MetalProbe.report()
    }
}
