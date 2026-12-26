import CoreVideo
import IOSurface
import Metal
import QuartzCore
import os

// One screen-space tile contains 8 x 8 motion blocks. A bit in its mask means
// that at least one pixel in that block needs correction.
struct TilePatch {
    let index: Int
    let x, y, width, height: Int
    let surface: IOSurfaceRef?

    static func remove(_ index: Int) -> TilePatch {
        TilePatch(index: index, x: 0, y: 0, width: 0, height: 0, surface: nil)
    }
}

// ScreenCaptureKit describes damage in physical pixels. Populate a reusable
// byte per motion block. An untrusted list falls back to scanning the image.
final class DamageMap {
    private static let limit = 256
    let buffer: MTLBuffer
    private let width, height, columns, count: Int
    private var lastFullMS: UInt64?

    init(_ device: MTLDevice, width: Int, height: Int, groups: MTLSize) throws {
        self.width = width
        self.height = height
        columns = groups.width
        count = columns * groups.height
        guard let buffer = device.makeBuffer(length: count, options: .storageModeShared)
        else { throw Failure("Could not allocate the damage map.") }
        self.buffer = buffer
    }

    // A live capture can contain Core Graphics dictionaries instead of
    // bridged CGRect values. Never discard just the undecodable entries.
    static func rectangles(_ value: Any?) -> [CGRect]? {
        guard let entries = value as? [Any], !entries.isEmpty, entries.count <= limit else { return nil }
        var result = [CGRect]()
        result.reserveCapacity(entries.count)
        for entry in entries {
            if let dict = entry as? NSDictionary, let rect = CGRect(dictionaryRepresentation: dict as CFDictionary) {
                result.append(rect)
            } else if let rect = entry as? CGRect {
                result.append(rect)
            } else {
                return nil
            }
        }
        return result
    }

    // Serial access only, after the previous GPU job has finished.
    func update(_ rects: [CGRect]?, nowMS: UInt64) {
        let bytes = buffer.contents()
        func fullScan() {
            memset(bytes, 1, count)
            lastFullMS = nowMS
        }
        guard let last = lastFullMS, nowMS >= last, nowMS - last < 1000,
              let rects, !rects.isEmpty, rects.count <= Self.limit else { return fullScan() }
        let side = MotionMask.tileSize
        memset(bytes, 0, count)
        for rect in rects {
            guard rect.size.width > 0, rect.size.height > 0,
                  rect.minX >= 0, rect.minY >= 0,
                  rect.maxX <= CGFloat(width), rect.maxY <= CGFloat(height),
                  rect.maxX > rect.minX, rect.maxY > rect.minY else { return fullScan() }
            let left = Int(rect.minX) / side, right = (Int(ceil(rect.maxX)) - 1) / side
            let top = Int(rect.minY) / side, bottom = (Int(ceil(rect.maxY)) - 1) / side
            for row in top...bottom {
                memset(bytes + row * columns + left, 1, right - left + 1)
            }
        }
    }
}

// Owns no input frames. One scan and its optional cropped writes finish
// before the feed submits another scan. Never wait for Metal on the UI thread.
final class TileRenderer {
    private static let blocksPerSide = 8
    private let gpu: Renderer
    private let width, height, columns, rows: Int
    private let tilesPerRow: Int
    private let motion: MotionMask
    let damage: DamageMap
    private let history: MTLBuffer
    private let coverage: MTLBuffer
    private var masks: [UInt64]
    private var lastMS: UInt64?
    private var lastSettings: Options?
    private var refreshWidth = 0
    private var params = Options(offset: 0)

    init(_ gpu: Renderer, width: Int, height: Int) throws {
        self.gpu = gpu
        self.width = width
        self.height = height
        motion = try MotionMask(gpu.device, width: width, height: height)
        damage = try DamageMap(gpu.device, width: width, height: height, groups: motion.groups)
        columns = motion.groups.width
        rows = motion.groups.height
        let count = columns * rows
        guard let history = gpu.device.makeBuffer(length: count * MemoryLayout<SIMD2<UInt32>>.stride,
                                                   options: .storageModePrivate),
              let coverage = gpu.device.makeBuffer(length: count, options: .storageModeShared)
        else { throw Failure("Could not allocate the motion history.") }
        self.history = history
        self.coverage = coverage
        let n = Self.blocksPerSide
        tilesPerRow = (columns + n - 1) / n
        let tileRows = (rows + n - 1) / n
        masks = Array(repeating: 0, count: tilesPerRow * tileRows)
    }

    private func encoder(_ command: MTLCommandBuffer, _ pipeline: MTLComputePipelineState) throws -> MTLComputeCommandEncoder {
        guard let encoder = command.makeComputeCommandEncoder() else { throw Failure("Could not encode a tile pass.") }
        encoder.setComputePipelineState(pipeline)
        return encoder
    }

    // Split mode only changes pixels left of the midpoint. A tile that
    // crosses the midpoint still needs a redraw, including at odd widths.
    private func invalidatedWidth(for options: Options) -> Int {
        guard var previous = lastSettings else { return width }
        if previous == options { return 0 }
        previous.split = options.split
        return previous == options ? width / 2 : width
    }

    func scan(_ source: MTLTexture, _ options: Options, repeated: Bool, dirtyRects: [CGRect]? = nil,
              nowMS: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000_000) throws -> MTLCommandBuffer {
        guard source.width == width, source.height == height, let command = gpu.queue.makeCommandBuffer()
        else { throw Failure("The captured image no longer fits the tile grid.") }

        refreshWidth = invalidatedWidth(for: options)
        lastSettings = options
        params = options
        params.tileSize = UInt32(MotionMask.tileSize)
        params.holdMS = MotionMask.holdMS
        params.repeated = repeated && lastMS != nil ? 1 : 0
        params.elapsedMS = .max
        if let lastMS, nowMS >= lastMS {
            params.elapsedMS = UInt32(min(nowMS - lastMS, UInt64(params.holdMS)))
        }
        lastMS = nowMS
        if params.repeated == 0 { damage.update(dirtyRects, nowMS: nowMS) }

        let group = MTLSize(width: 16, height: 16, depth: 1)
        let scan = try encoder(command, gpu.scanBlocks)
        scan.setTexture(source, index: 0)
        scan.setBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        scan.setBuffer(motion.remaining, offset: 0, index: 1)
        scan.setBuffer(history, offset: 0, index: 2)
        scan.setBuffer(damage.buffer, offset: 0, index: 3)
        var textHold = MotionMask.textHoldMS
        scan.setBytes(&textHold, length: MemoryLayout<UInt32>.stride, index: 4)
        scan.dispatchThreadgroups(motion.groups, threadsPerThreadgroup: group)
        scan.endEncoding()

        try motion.expand(command, gpu.expandMotionPipeline)

        let ink = try encoder(command, gpu.findInk)
        var invalidate = UInt32(refreshWidth)
        ink.setTexture(source, index: 0)
        ink.setBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        ink.setBuffer(motion.excluded, offset: 0, index: 1)
        ink.setBuffer(coverage, offset: 0, index: 2)
        ink.setBytes(&invalidate, length: MemoryLayout<UInt32>.stride, index: 3)
        ink.dispatchThreadgroups(motion.groups, threadsPerThreadgroup: group)
        ink.endEncoding()
        return command
    }

    // After scan completion the only CPU readback is one byte per motion
    // block. Unchanged blocks keep their original IOSurfaces in Core Animation.
    private func layout() -> [UInt64] {
        let n = Self.blocksPerSide
        let flags = coverage.contents().assumingMemoryBound(to: UInt8.self)
        var result = [UInt64](repeating: 0, count: masks.count)
        for y in 0..<rows {
            for x in 0..<columns where flags[y * columns + x] == 2 {
                let tile = (y / n) * tilesPerRow + x / n
                let bit = (y % n) * n + x % n
                result[tile] |= 1 << bit
            }
        }
        return result
    }

    private static let attributes = [
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        kCVPixelBufferMetalCompatibilityKey as String: true
    ] as CFDictionary
    private static let colorProfile = Renderer.space.copyPropertyList()
    private typealias Allocation = (TilePatch, MTLTexture)

    // Every published surface is immutable. Dropping the old layer contents
    // lets the compositor retire it without racing a write to the next frame.
    private static func allocate(_ index: Int, mask: UInt64, width: Int, height: Int,
                                 tilesPerRow: Int, device: MTLDevice) throws -> Allocation {
        let n = Self.blocksPerSide
        var left = n, right = 0, top = n, bottom = 0
        var bits = mask
        while bits != 0 {
            let bit = bits.trailingZeroBitCount
            left = min(left, bit % n)
            right = max(right, bit % n + 1)
            top = min(top, bit / n)
            bottom = max(bottom, bit / n + 1)
            bits &= bits - 1
        }
        let side = MotionMask.tileSize
        let x = (index % tilesPerRow * n + left) * side
        let y = (index / tilesPerRow * n + top) * side
        let w = min(width - x, (right - left) * side)
        let h = min(height - y, (bottom - top) * side)
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA,
                                  attributes, &buffer) == kCVReturnSuccess,
              let buffer, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        else { throw Failure("Could not allocate a correction tile.") }
        if let profile = colorProfile {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, profile)
        }
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,
                                                            width: w, height: h, mipmapped: false)
        spec.storageMode = .shared
        spec.usage = .shaderWrite
        guard let texture = device.makeTexture(descriptor: spec, iosurface: surface, plane: 0)
        else { throw Failure("Could not map the correction tile to Metal.") }
        return (TilePatch(index: index, x: x, y: y, width: w, height: h, surface: surface), texture)
    }

    private func prepare(_ indices: [Int], masks: [UInt64]) throws -> [Allocation] {
        let make: @Sendable (Int) throws -> Allocation = { [gpu, width, height, tilesPerRow] i in
            try Self.allocate(i, mask: masks[i], width: width, height: height, tilesPerRow: tilesPerRow, device: gpu.device)
        }
        let workers = min(4, indices.count / 8)
        guard workers > 1 else { return try indices.map(make) }

        // The Metal and IOSurface objects have a single owner. Each worker
        // transfers its private batch under the lock. Only the encoding thread
        // reads the results, after concurrentPerform has joined all workers.
        typealias Batch = Result<[Allocation], Error>
        let batches = OSAllocatedUnfairLock(uncheckedState: [Batch?](repeating: nil, count: workers))
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let start = worker * indices.count / workers
            let end = (worker + 1) * indices.count / workers
            let batch = Batch { try autoreleasepool { try indices[start..<end].map(make) } }
            batches.withLockUnchecked { $0[worker] = batch }
        }
        return try batches.withLockUnchecked { results in
            try results.flatMap { batch -> [Allocation] in
                guard let batch else { throw Failure("Missing tile allocation batch.") }
                return try batch.get()
            }
        }
    }

    // A block that changes must go through a transparent hold before becoming
    // stationary again. Thus a stable mask can only need rewriting on edits.
    func render(_ source: MTLTexture) throws -> (patches: [TilePatch], command: MTLCommandBuffer?) {
        let next = layout()
        var patches = [TilePatch]()
        var writes = [Int]()
        let tileWidth = MotionMask.tileSize * Self.blocksPerSide
        for i in next.indices {
            if next[i] == 0 {
                if masks[i] != 0 { patches.append(.remove(i)) }
                continue
            }
            let leftEdge = (i % tilesPerRow) * tileWidth
            if next[i] != masks[i] || leftEdge < refreshWidth {
                writes.append(i)
            }
        }
        guard !writes.isEmpty else {
            masks = next
            return (patches, nil)
        }
        let output = try prepare(writes, masks: next)
        guard let command = gpu.queue.makeCommandBuffer() else { throw Failure("Metal is unavailable.") }
        let writer = try encoder(command, gpu.writeTile)
        defer {
            writer.endEncoding()
            withExtendedLifetime(output) {}
        }
        writer.setTexture(source, index: 0)
        writer.setBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        writer.setBuffer(motion.excluded, offset: 0, index: 1)
        for (patch, texture) in output {
            var origin = SIMD2(UInt32(patch.x), UInt32(patch.y))
            writer.setTexture(texture, index: 1)
            writer.setBytes(&origin, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 2)
            writer.dispatchThreadgroups(MTLSize(width: (patch.width+15)/16, height: (patch.height+15)/16, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            patches.append(patch)
        }
        masks = next
        return (patches, command)
    }
}
