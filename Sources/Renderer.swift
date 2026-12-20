import AppKit
import Metal
import QuartzCore
import CoreVideo

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Options {
    var offset: Float
    var pixels: Float = 2
    var overlay: Float = 0
    var split: Float = 0
    var tileSize: UInt32 = 0
    var holdMS: UInt32 = 0
    var elapsedMS: UInt32 = 0
}

// Each live feed owns a small GPU countdown per tile. No CPU readback.
// Dispatches and draws share the same ordered Metal command queue.
final class MotionMask {
    static let holdMS: UInt32 = 250
    static let tileSize = 32
    let groups: MTLSize
    let remaining: MTLBuffer
    private var lastMS: UInt64?

    init(_ device: MTLDevice, width: Int, height: Int) throws {
        let side = Self.tileSize
        let columns = (width + side - 1) / side, rows = (height + side - 1) / side
        groups = MTLSize(width: columns, height: rows, depth: 1)
        guard let buffer = device.makeBuffer(length: columns * rows * MemoryLayout<UInt32>.stride,
                                             options: .storageModePrivate)
        else { throw Failure("Не удалось создать маску движения.") }
        remaining = buffer
    }

    func encode(_ cmd: MTLCommandBuffer, _ pipeline: MTLComputePipelineState,
                source: MTLTexture, previous: MTLTexture?, nowMS: UInt64,
                params: inout Options) throws {
        guard let encoder = cmd.makeComputeCommandEncoder() else {
            throw Failure("Metal не смог проверить движение.")
        }
        params.tileSize = UInt32(Self.tileSize)
        params.holdMS = Self.holdMS
        // No previous image means no tile is known to be stationary yet.
        if let lastMS, previous != nil, nowMS >= lastMS {
            params.elapsedMS = UInt32(min(nowMS - lastMS, UInt64(Self.holdMS)))
        } else {
            params.elapsedMS = .max
        }
        lastMS = nowMS
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(source, index: 0)
        encoder.setTexture(previous ?? source, index: 1)
        encoder.setBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        encoder.setBuffer(remaining, offset: 0, index: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
    }
}

// The capture and preview queues share immutable Metal resources and a
// thread-safe command queue. Each draw creates its own buffers and encoder.
// Only the capture path uses the Core Video texture cache.
final class Renderer: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    private let motionPipeline: MTLComputePipelineState
    static let format: MTLPixelFormat = .bgra8Unorm_srgb
    static let space = CGColorSpace(name: CGColorSpace.displayP3)!
    let cache: CVMetalTextureCache

    init() throws {
        guard let gpu = MTLCreateSystemDefaultDevice(), let commands = gpu.makeCommandQueue(),
              let url = Bundle.main.url(forResource: "Trim", withExtension: "metal")
        else { throw Failure("Metal или файл Trim.metal недоступен.") }
        device = gpu
        queue = commands
        let lib = try gpu.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        guard let detect = lib.makeFunction(name: "detectMotion") else { throw Failure("Нет функции detectMotion.") }
        motionPipeline = try gpu.makeComputePipelineState(function: detect)
        let spec = MTLRenderPipelineDescriptor()
        spec.vertexFunction = lib.makeFunction(name: "cover")
        spec.fragmentFunction = lib.makeFunction(name: "trim")
        spec.colorAttachments[0].pixelFormat = Self.format
        pipeline = try gpu.makeRenderPipelineState(descriptor: spec)
        var textures: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, gpu, nil, &textures) == kCVReturnSuccess,
              let textures else { throw Failure("Не удалось создать кеш Metal.") }
        cache = textures
    }

    func wrap(_ buffer: CVPixelBuffer) throws -> (CVMetalTexture, MTLTexture) {
        var cv: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil,
            Self.format, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &cv)
        guard status == kCVReturnSuccess, let cv, let texture = CVMetalTextureGetTexture(cv)
        else { throw Failure("Нет доступа к текстуре экрана (\(status)).") }
        return (cv, texture)
    }

    func draw(_ source: MTLTexture, to dest: MTLTexture, _ options: Options,
              motion: MotionMask? = nil, previous: MTLTexture? = nil,
              nowMS: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000_000) throws -> MTLCommandBuffer {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dest
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard source.width == dest.width, source.height == dest.height,
              let command = queue.makeCommandBuffer()
        else { throw Failure("Размеры кадра и экрана не совпали или Metal недоступен.") }
        var params = options
        try motion?.encode(command, motionPipeline, source: source, previous: previous,
                           nowMS: nowMS, params: &params)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else { throw Failure("Metal не смог создать слой коррекции.") }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        if let motion {
            encoder.setFragmentBuffer(motion.remaining, offset: 0, index: 1)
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
        desc.usage = [.shaderRead, .renderTarget]
        guard bytes.count == w*h*4, let src = device.makeTexture(descriptor: desc),
              let out = device.makeTexture(descriptor: desc) else { throw Failure("Нет памяти для пробы.") }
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
