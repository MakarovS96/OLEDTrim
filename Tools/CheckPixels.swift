import Foundation
import Metal

// The companion script runs this same driver against two source trees. It compares
// the raw BGRA bytes (including alpha), not screenshots, hashes or a tolerance.
@main struct CheckPixels {
    static func emit(_ bytes: [UInt8]) throws {
        guard bytes.withUnsafeBytes({ fwrite($0.baseAddress!, 1, $0.count, stdout) }) == bytes.count
        else { throw Failure("Incomplete synthetic output") }
    }

    static func pattern(_ w: Int, _ h: Int, _ phase: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 255, count: w*h*4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y*w + x)*4
                let ink = (x % 9 < 2 || y % 13 < 2)
                let gray = UInt8((x*7 + y*11) % 256)
                var pixel = SIMD3<UInt8>(repeating: ink ? 255 : gray)
                if (x/32).isMultiple(of: 2), x%9 == 1 {
                    pixel = .zero
                    pixel[(x/32+y/17)%3] = [32,64,255][y%3]
                } else if y%7 == 0 {
                    // Near-neutral colors around the saturation threshold.
                    pixel = SIMD3(145, UInt8(135+x%16), 149)
                }
                if x >= w-48 { pixel = .init(repeating: (x+y+phase)%12 < 6 ? 0 : 255) }
                bytes[i] = pixel.x
                bytes[i+1] = pixel.y
                bytes[i+2] = pixel.z
            }
        }
        return bytes
    }

    static func exercise(_ gpu: Renderer, _ options: Options) throws {
        let w = Int(options.pixels)*257, h = Int(options.pixels)*67
        let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format, width:w, height:h, mipmapped:false)
        texture.storageMode = .shared
        texture.usage = .shaderRead
        let region = MTLRegionMake2D(0,0,w,h)
        let sources = try [0, 1, 5].map { phase -> MTLTexture in
            guard let source = gpu.device.makeTexture(descriptor:texture) else { throw Failure("No source texture") }
            pattern(w,h,phase).withUnsafeBytes {
                source.replace(region:region, mipmapLevel:0, withBytes:$0.baseAddress!, bytesPerRow:w*4)
            }
            return source
        }
        texture.usage = CommandLine.arguments.contains("--compute") ? .shaderWrite : .renderTarget
        guard let output = gpu.device.makeTexture(descriptor:texture) else { throw Failure("No output texture") }
        let mask = try MotionMask(gpu.device, width:w, height:h)
        var previous: MTLTexture?
        // Two direct draws, then warm-up, motion, two pauses straddling the
        // 250 ms hold, and a return to the original input.
        let sequence: [(UInt64,Int)] = [(0,0),(0,0),(0,0),(249,0),(250,0),(266,1),(283,2),(532,2),(533,2),(601,0),(901,0)]
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        for (index, step) in sequence.enumerated() {
            let source = sources[step.1]
            var params = options
            params.overlay = index == 0 ? 0 : 1
            let cmd = try gpu.draw(source, to:output, params, motion:index < 2 ? nil : mask,
                                   previous:previous, nowMS:step.0)
            cmd.commit()
            cmd.waitUntilCompleted()
            if let error = cmd.error { throw error }
            if index >= 2 { previous = source }
            bytes.withUnsafeMutableBytes { output.getBytes($0.baseAddress!, bytesPerRow:w*4, from:region, mipmapLevel:0) }
            if index == 2 && bytes.contains(where: { $0 != 0 }) { throw Failure("First frame was not masked") }
            if index == 8 && (params.offset != 0 || params.horizontal != 0) &&
               !stride(from: 3, to:bytes.count, by:4).contains(where: { bytes[$0] == 255 }) {
                throw Failure("No correction after pause")
            }
            try emit(bytes)
        }
    }

    static func main() {
        do {
            let gpu = try Renderer()
            let shifts: [(Float, Float)] = [(0,0), (0,0.14), (0,-0.14), (0.14,0), (-0.14,0),
                                            (0.35,0.35), (-0.11,0.17), (0.01,-0.01), (-0.32,-0.28)]
            for scale: Float in [1,2] {
                let strip = TestStrip(scale: CGFloat(scale))
                let previews: [(Float, Float)] = [(0,0.14), (0.11,-0.17), (-0.14,0.23)]
                for (x, y) in previews {
                    let opts = Options(offset:y, pixels:scale, horizontal:x)
                    let preview = try gpu.sample(strip.original, strip.pixelWidth, strip.pixelHeight, opts)
                    guard preview != strip.original else { throw Failure("Preview remained unchanged") }
                    try emit(preview)
                }
                for split: Float in [0,1] {
                    for (x,y) in shifts {
                        try autoreleasepool {
                            try exercise(gpu, Options(offset:y, pixels:scale, split:split, horizontal:x))
                        }
                    }
                }
            }
        } catch {
            fputs("FAIL: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
