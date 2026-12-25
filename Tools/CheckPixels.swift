import Foundation
import Metal
#if TILED
import IOSurface

private final class TileReadback {
    // Only the offline pixel-comparison tool reconstructs a complete image.
    private let renderer: TileRenderer
    private var samples: [Int: TilePatch] = [:]

    init(_ gpu: Renderer, width: Int, height: Int) throws {
        renderer = try TileRenderer(gpu, width: width, height: height)
    }

    func testSample(_ source: MTLTexture, _ options: Options, nowMS: UInt64) throws -> [UInt8] {
        func finish(_ command: MTLCommandBuffer) throws {
            command.commit()
            command.waitUntilCompleted()
            if let error = command.error { throw error }
        }
        #if DAMAGE_HINTS
        // These three rectangles cover every edit in sparse(), including a
        // one-pixel move, the four-tile seam and the partial bottom-right tile.
        let dirty = CommandLine.arguments.contains("--damage") ? [
            CGRect(x: 81, y: 83, width: 2, height: 1),
            CGRect(x: 250, y: 250, width: 13, height: 13),
            CGRect(x: source.width - 1, y: source.height - 1, width: 1, height: 1)
        ] : nil
        try finish(renderer.scan(source, options, repeated: false, dirtyRects: dirty, nowMS: nowMS))
        #else
        try finish(renderer.scan(source, options, repeated: false, nowMS: nowMS))
        #endif
        let update = try renderer.render(source)
        if let command = update.command { try finish(command) }
        for patch in update.patches { samples[patch.index] = patch.surface == nil ? nil : patch }
        let width = source.width, height = source.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { out in
            for patch in samples.values {
                guard let surface = patch.surface, IOSurfaceLock(surface, .readOnly, nil) == 0
                else { throw Failure("Cannot read the completed tile.") }
                defer { IOSurfaceUnlock(surface, .readOnly, nil) }
                for row in 0..<patch.height {
                    let dst = ((row + patch.y) * width + patch.x) * 4
                    memcpy(out.baseAddress! + dst, IOSurfaceGetBaseAddress(surface) + row * IOSurfaceGetBytesPerRow(surface), patch.width * 4)
                }
            }
        }
        return pixels
    }
}
#endif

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

    // Two direct draws keep the calibration and non-live paths under test.
    // All subsequent frames share one motion history, including slider changes.
    static func sequence(_ gpu: Renderer, width w: Int, height h: Int, inputs: [[UInt8]],
                         steps: [(UInt64, Int)], options: (Int) -> Options) throws {
        let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format, width:w, height:h, mipmapped:false)
        texture.storageMode = .shared
        texture.usage = .shaderRead
        let region = MTLRegionMake2D(0,0,w,h)
        let sources = try inputs.map { input -> MTLTexture in
            guard input.count == w*h*4 else { throw Failure("Incorrect input size") }
            guard let source = gpu.device.makeTexture(descriptor:texture) else { throw Failure("No source texture") }
            input.withUnsafeBytes {
                source.replace(region:region, mipmapLevel:0, withBytes:$0.baseAddress!, bytesPerRow:w*4)
            }
            return source
        }
        texture.usage = CommandLine.arguments.contains("--compute") ? .shaderWrite : .renderTarget
        guard let output = gpu.device.makeTexture(descriptor:texture) else { throw Failure("No output texture") }
        let mask = try MotionMask(gpu.device, width:w, height:h)
        var previous: MTLTexture?
        #if TILED
        let tiles = try TileReadback(gpu, width: w, height: h)
        #endif
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        func original(_ source: MTLTexture, _ params: Options, live: Bool, now: UInt64) throws {
            let cmd = try gpu.draw(source, to:output, params, motion:live ? mask : nil,
                                   previous:previous, nowMS:now)
            cmd.commit()
            cmd.waitUntilCompleted()
            if let error = cmd.error { throw error }
            if live { previous = source }
            bytes.withUnsafeMutableBytes { output.getBytes($0.baseAddress!, bytesPerRow:w*4, from:region, mipmapLevel:0) }
        }
        for (index, step) in steps.enumerated() {
            let source = sources[step.1]
            var params = options(index)
            params.overlay = index == 0 ? 0 : 1
            #if TILED
            if index >= 2 {
                bytes = try tiles.testSample(source, params, nowMS: step.0)
                guard bytes.count == w*h*4 else { throw Failure("Incomplete tile reconstruction") }
            } else {
                try original(source, params, live: false, now: step.0)
            }
            #else
            try original(source, params, live: index >= 2, now: step.0)
            #endif
            if index == 2 && bytes.contains(where: { $0 != 0 }) { throw Failure("First frame was not masked") }
            if index == 8 && (params.offset != 0 || params.horizontal != 0) &&
               !stride(from: 3, to:bytes.count, by:4).contains(where: { bytes[$0] == 255 }) {
                throw Failure("No correction after pause")
            }
            try emit(bytes)
        }
    }

    static func exercise(_ gpu: Renderer, _ options: Options) throws {
        let w = Int(options.pixels)*257, h = Int(options.pixels)*67
        // Compare both policies during movement and after both have settled.
        // The intentional 100–249 ms difference is covered in checkTiles().
        let steps: [(UInt64, Int)] = [(0,0),(0,0),(0,0),(249,0),(250,0),(266,1),(283,2),(382,2),(533,2),(601,0),(901,0)]
        try sequence(gpu, width: w, height: h, inputs: [0, 1, 5].map { pattern(w, h, $0) },
                     steps: steps) { _ in options }
    }

    static func sparse(_ gpu: Renderer) throws {
        // The final row and column of 256-pixel tiles have partial coverage.
        let w = 529, h = 523
        var blank = [UInt8](repeating: 0, count: w*h*4)
        for i in stride(from: 3, to: blank.count, by: 4) { blank[i] = 255 }
        func marks(_ x: Int, corner: Bool = true) -> [UInt8] {
            var pixels = blank
            func white(_ x: Int, _ y: Int) {
                let offset = (y*w + x)*4
                for channel in 0..<3 { pixels[offset + channel] = 255 }
            }
            for p in 250...262 {
                white(p, 256)
                white(256, p)
            }
            white(x, 83)
            if corner { white(w-1, h-1) }
            return pixels
        }
        // Shift one white pixel inside a single motion block, preserving its
        // total brightness. Then erase the corner, clear the layer and restore it.
        let inputs = [marks(81), marks(82), marks(82, corner: false), blank]
        let steps: [(UInt64, Int)] = [
            (0,0), (0,0), (0,0), (249,0), (250,0), (266,0), (282,0), (298,0), (314,0),
            (330,1), (429,1), (580,1), (596,2), (846,2), (862,3), (1112,3),
            (1128,0), (1227,0), (1378,0), (1394,0)
        ]
        try sequence(gpu, width: w, height: h, inputs: inputs, steps: steps) { index in
            Options(offset: index == 6 ? -0.22 : 0.14, pixels: 2,
                    split: index == 5 ? 1 : 0, horizontal: index == 7 ? 0 : -0.11)
        }
    }

    static func main() {
        do {
            let gpu = try Renderer()
            if CommandLine.arguments.contains("--sparse") {
                try sparse(gpu)
                return
            }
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
