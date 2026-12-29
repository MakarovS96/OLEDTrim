import AppKit
import Metal
import CoreVideo

extension DispatchTime {
    var uptimeMS: UInt64 { uptimeNanoseconds / 1_000_000 }
    var uptimeUS: UInt64 { uptimeNanoseconds / 1_000 }
}

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Keep this layout in sync with Options in Trim.metal.
struct Options: Equatable {
    var offset: Float
    var pixels: Float = 2
    var overlay: Float = 0
    var split: Float = 0
    var tileSize: UInt32 = 0
    var holdUS: UInt32 = 0
    var elapsedUS: UInt32 = 0
    var horizontal: Float = 0
    var repeated: UInt32 = 0
    var adaptive: UInt32 = 0
    // Additional sample offsets in points. Positive axes sample right and down.
    var red = SIMD2<Float>.zero
    var green = SIMD2<Float>.zero
    var blue = SIMD2<Float>.zero

    var hasCorrection: Bool {
        offset != 0 || horizontal != 0 || red != .zero || green != .zero || blue != .zero
    }
}

// Each live feed owns two countdowns per block. Only the expanded delay is shared.
// Dispatches and draws share the same ordered Metal command queue.
final class MotionMask {
    static let holdMS: UInt32 = 250
    static let textHoldMS: UInt32 = 100
    static let isolatedTextMS: UInt32 = 50

    // The GPU subtracts fractional frame intervals. Convert each fixed hold
    // once so both sides keep the same precision until the block is released.
    static let holdUS = holdMS * 1_000
    static let textHoldUS = textHoldMS * 1_000
    static let isolatedTextUS = isolatedTextMS * 1_000
    static let tileSize = 32
    let groups: MTLSize
    let remaining: MTLBuffer
    let excluded: MTLBuffer
    private var lastUS: UInt64?

    init(_ device: MTLDevice, width: Int, height: Int) throws {
        let side = Self.tileSize
        let columns = (width + side - 1) / side, rows = (height + side - 1) / side
        groups = MTLSize(width: columns, height: rows, depth: 1)
        // Match the two uint countdowns and the expanded uint delay in Trim.metal.
        guard let buffer = device.makeBuffer(length: columns * rows * MemoryLayout<SIMD2<UInt32>>.stride,
                                             options: .storageModePrivate),
              let mask = device.makeBuffer(length: columns * rows * MemoryLayout<UInt32>.stride,
                                           options: .storageModeShared)
        else { throw Failure("Could not create the motion mask.") }
        remaining = buffer
        excluded = mask
    }

    func encode(_ cmd: MTLCommandBuffer, _ pipeline: MTLComputePipelineState, _ expand: MTLComputePipelineState,
                source: MTLTexture, previous: MTLTexture?, nowUS: UInt64,
                params: inout Options) throws {
        guard let encoder = cmd.makeComputeCommandEncoder() else {
            throw Failure("Metal could not check for motion.")
        }
        params.tileSize = UInt32(Self.tileSize)
        params.holdUS = Self.holdUS
        params.repeated = source === previous ? 1 : 0
        // No previous image means no tile is known to be stationary yet.
        if let lastUS, previous != nil, nowUS >= lastUS {
            params.elapsedUS = UInt32(min(nowUS - lastUS, UInt64(Self.holdUS)))
        } else {
            params.elapsedUS = .max
        }
        lastUS = nowUS
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(previous ?? source, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        encoder.setBuffer(remaining, offset: 0, index: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()

        try self.expand(cmd, expand)
    }

    func expand(_ cmd: MTLCommandBuffer, _ expand: MTLComputePipelineState) throws {
        // One neighborhood lookup per tile instead of one per output pixel.
        guard let border = cmd.makeComputeCommandEncoder() else { throw Failure("Could not expand the motion mask.") }
        var grid = SIMD2<UInt32>(UInt32(groups.width), UInt32(groups.height))
        border.setComputePipelineState(expand)
        border.setBytes(&grid, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
        border.setBuffer(remaining, offset: 0, index: 1)
        border.setBuffer(excluded, offset: 0, index: 2)
        border.dispatchThreadgroups(MTLSize(width: (groups.width+7)/8, height: (groups.height+7)/8, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        border.endEncoding()
    }
}

// One cache per capture stream. The final GPU completion may outlive the feed,
// but it can only flush its own mappings, never those of a replacement stream.
final class CaptureTextures {
    private let cache: CVMetalTextureCache

    init(_ gpu: MTLDevice) throws {
        var textures: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, gpu, nil, &textures) == kCVReturnSuccess,
              let textures else { throw Failure("Could not create the Metal texture cache.") }
        cache = textures
    }

    deinit { CVMetalTextureCacheFlush(cache, 0) }

    func wrap(_ buffer: CVPixelBuffer) throws -> (CVMetalTexture, MTLTexture) {
        var cv: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil,
            Renderer.format, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &cv)
        guard status == kCVReturnSuccess, let cv, let texture = CVMetalTextureGetTexture(cv)
        else { throw Failure("Could not access the screen texture (\(status)).") }
        return (cv, texture)
    }
}

// The capture and preview queues share immutable Metal resources and a
// thread-safe command queue. Each draw creates its own buffers and encoder.
final class Renderer: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private let renderPipeline: MTLRenderPipelineState
    private let writePipeline: MTLComputePipelineState
    private let motionPipeline: MTLComputePipelineState
    let expandMotionPipeline: MTLComputePipelineState
    let prepareScan: MTLComputePipelineState
    let compareVisible: MTLComputePipelineState
    let scanBlocks: MTLComputePipelineState
    #if LIVE_COMPARISON
    let prepareRepeat: MTLComputePipelineState
    #endif
    let prepareInk: MTLComputePipelineState
    let findInk: MTLComputePipelineState
    let writeTile: MTLComputePipelineState
    static let format: MTLPixelFormat = .bgra8Unorm_srgb
    static let space = CGColorSpace(name: CGColorSpace.displayP3)!

    init() throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let commands = gpu.makeCommandQueue(),
              let url = Bundle.main.url(forResource: "Trim", withExtension: "metal")
        else { throw Failure("Metal or the Trim.metal shader file is unavailable.") }
        device = gpu
        queue = commands
        var source = try String(contentsOf: url, encoding: .utf8)
        #if LIVE_COMPARISON
        source = "#define TIMER_EXPERIMENT 1\n" + source
        #endif
        let lib = try gpu.makeLibrary(source: source, options: nil)
        func makeComputePipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = lib.makeFunction(name: name) else {
                throw Failure("The \(name) shader is missing.")
            }
            return try gpu.makeComputePipelineState(function: function)
        }
        motionPipeline = try makeComputePipeline("detectMotion")
        expandMotionPipeline = try makeComputePipeline("expandMotion")
        writePipeline = try makeComputePipeline("writeTrim")
        prepareScan = try makeComputePipeline("prepareScan")
        compareVisible = try makeComputePipeline("compareVisible")
        scanBlocks = try makeComputePipeline("scanBlocks")
        #if LIVE_COMPARISON
        prepareRepeat = try makeComputePipeline("prepareRepeat")
        #endif
        prepareInk = try makeComputePipeline("prepareInk")
        findInk = try makeComputePipeline("findInk")
        writeTile = try makeComputePipeline("writeTile")

        let spec = MTLRenderPipelineDescriptor()
        spec.vertexFunction = lib.makeFunction(name: "cover")
        spec.fragmentFunction = lib.makeFunction(name: "trim")
        spec.colorAttachments[0].pixelFormat = Self.format
        renderPipeline = try gpu.makeRenderPipelineState(descriptor: spec)
    }

    func draw(_ source: MTLTexture, to dest: MTLTexture, _ options: Options,
              motion: MotionMask? = nil, previous: MTLTexture? = nil,
              nowUS: UInt64 = DispatchTime.now().uptimeUS) throws -> MTLCommandBuffer {
        guard source.width == dest.width, source.height == dest.height,
              let command = queue.makeCommandBuffer()
        else { throw Failure("The frame size differs from the display size, or Metal is unavailable.") }
        var params = options
        try motion?.encode(command, motionPipeline, expandMotionPipeline,
                           source: source, previous: previous, nowUS: nowUS, params: &params)
        // Previews and the full-frame reference can be written directly.
        // Live output uses the cropped tile writer in TileRenderer.
        let usage = dest.usage
        if !dest.isFramebufferOnly, dest.pixelFormat == Self.format,
           usage.isEmpty || usage.contains(.shaderWrite) {
            guard let encoder = command.makeComputeCommandEncoder()
            else { throw Failure("Metal could not create the correction overlay.") }
            encoder.setComputePipelineState(writePipeline)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(dest, index: 1)
            encoder.setBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
            if let motion {
                encoder.setBuffer(motion.excluded, offset: 0, index: 1)
            } else {
                var empty: UInt32 = 0
                encoder.setBytes(&empty, length: MemoryLayout<UInt32>.stride, index: 1)
            }
            encoder.dispatchThreadgroups(MTLSize(width: (dest.width + 15) / 16, height: (dest.height + 15) / 16, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
            return command
        }

        // Render-only targets also provide a reference for pixel comparisons.
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dest
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else { throw Failure("Metal could not create the correction overlay.") }
        encoder.setRenderPipelineState(renderPipeline)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        if let motion {
            encoder.setFragmentBuffer(motion.excluded, offset: 0, index: 1)
        } else {
            var empty: UInt32 = 0
            encoder.setFragmentBytes(&empty, length: MemoryLayout<UInt32>.stride, index: 1)
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return command
    }

    // Used only with generated test patterns, never with the user's desktop.
    func sample(_ bytes: [UInt8], _ w: Int, _ h: Int, _ options: Options) throws -> [UInt8] {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.format,
            width: w, height: h, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard bytes.count == w*h*4, let src = device.makeTexture(descriptor: desc)
        else { throw Failure("Could not allocate memory for the preview.") }
        desc.usage = .shaderWrite
        guard let out = device.makeTexture(descriptor: desc)
        else { throw Failure("Could not allocate memory for the preview.") }
        let area = MTLRegionMake2D(0, 0, w, h)
        bytes.withUnsafeBytes { src.replace(region: area, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w*4) }
        let command = try draw(src, to: out, options)
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }
        var result = bytes
        result.withUnsafeMutableBytes { out.getBytes($0.baseAddress!, bytesPerRow: w*4, from: area, mipmapLevel: 0) }
        return result
    }
}
