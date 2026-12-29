import Foundation
import Metal

// Headless, synthetic GPU work only. One command in flight, one output texture
// and two alternating input textures. No desktop capture, display or readback.
@main struct Benchmark {
    static let width = 4096, height = 2560

    // Repeat 32 rows to avoid allocating a fourth frame as CPU scratch.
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

    static func run() throws {
        let gpu = try Renderer()
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,
            width: width, height: height, mipmapped: false)
        spec.usage = .shaderRead
        spec.storageMode = .shared
        guard let a = gpu.device.makeTexture(descriptor: spec), let b = gpu.device.makeTexture(descriptor: spec)
        else { throw Failure("Cannot allocate input textures") }
        #if LEGACY_RENDER
        spec.usage = .renderTarget
        #else
        spec.usage = .shaderWrite
        #endif
        spec.storageMode = .private
        guard let output = gpu.device.makeTexture(descriptor: spec) else { throw Failure("Cannot allocate output") }
        let options = Options(offset: 0.14, pixels: 2, overlay: 1)
        let warmup = 60, samples = 201
        print("GPU \(gpu.device.name), \(width)x\(height), 2x, Y=0.14 X=0, warmup=\(warmup), samples=\(samples)")
        fill(a, movingWidth: 0)
        for percent in [0, 50, 100] {
            fill(b, movingWidth: width * percent / 100)
            let motion = try MotionMask(gpu.device, width: width, height: height)
            var times: [Double] = []
            for i in 0..<(warmup + samples) {
                let us = try autoreleasepool {
                    let even = i.isMultiple(of: 2)
                    let previous: MTLTexture? = i == 0 ? nil : (even ? b : a)
                    #if MICROSECOND_TIMERS
                    let command = try gpu.draw(even ? a : b, to: output, options,
                                               motion: motion, previous: previous, nowUS: UInt64(i * 1_000_000 / 120))
                    #else
                    let command = try gpu.draw(even ? a : b, to: output, options,
                                               motion: motion, previous: previous, nowMS: UInt64(i * 1000 / 120))
                    #endif
                    command.commit()
                    command.waitUntilCompleted()
                    if let error = command.error { throw error }
                    return (command.gpuEndTime - command.gpuStartTime) * 1_000_000
                }
                guard us > 0 else { throw Failure("Invalid GPU timing") }
                if i >= warmup { times.append(us) }
            }
            print("motion area \(percent)% median GPU µs", times.sorted()[samples/2])
        }
    }

    static func main() {
        do { try run() } catch { print("FAIL", error.localizedDescription); exit(1) }
    }
}
