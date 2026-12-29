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

// Per display. Only surfaces detached from a completed layer transaction
// may enter the pool. A remote compositor can still have a use count.
final class TilePool: @unchecked Sendable {
    static let byteLimit = 4 * 1024 * 1024
    static let countLimit = 32
    private struct Entry {
        let size: SIMD2<Int>
        let surface: IOSurfaceRef
        let bytes: Int
    }
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var bytes = 0

    func recycle(_ retired: [IOSurfaceRef]) {
        lock.withLock {
            for surface in retired {
                let cost = IOSurfaceGetAllocSize(surface)
                guard cost <= Self.byteLimit else { continue }
                while entries.count >= Self.countLimit || bytes + cost > Self.byteLimit {
                    bytes -= entries.removeFirst().bytes
                }
                let size = SIMD2(IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface))
                entries.append(Entry(size: size, surface: surface, bytes: cost))
                bytes += cost
            }
        }
    }

    func take(width: Int, height: Int) -> IOSurfaceRef? {
        let size = SIMD2(width, height)
        return lock.withLock {
            guard let i = entries.lastIndex(where: {
                $0.size == size && !IOSurfaceIsInUse($0.surface)
            }) else { return nil }
            let entry = entries.remove(at: i)
            bytes -= entry.bytes
            return entry.surface
        }
    }
}

// Owns no input frames. One scan and its optional cropped writes finish
// before the feed submits another scan. Never wait for Metal on the UI thread.
final class TileRenderer {
    private static let blocksPerSide = 8
    private static let maxBatchRects = 16
    private static let captionPixelBudget = 65_536
    #if METAL_PROBE
    let metalProbe: MetalProbe?
    #endif
    private let gpu: Renderer
    private let width, height, columns, rows: Int
    private let tilesPerRow: Int
    private let motion: MotionMask
    let damage: DamageMap
    let pool = TilePool()
    private let processors = ProcessInfo.processInfo.activeProcessorCount
    private let history: MTLBuffer
    private let coverage: MTLBuffer
    // Successive passes reuse the same block IDs, with separate counts
    // for changed blocks and blocks that need fresh coverage.
    private let blockIDs: MTLBuffer
    private let dispatchCounts: MTLBuffer
    private static let inkOffset = MemoryLayout<UInt32>.stride
    private static let differenceOffset = 2 * inkOffset
    private var masks: [UInt64]
    private var cachedRegions: [CGRect]?
    struct ComparisonBand {
        let oldOffset, newOffset, bytes, rows: Int
    }
    private var cachedComparisons: (oldStride: Int, newStride: Int, bands: [ComparisonBand])?
    private var lastUS: UInt64?
    private var lastMotion: MotionSummary?
    private var transparentVideo = false
    private var lastSettings: Options?
    private var refreshWidth = 0
    private var params = Options(offset: 0)

    init(_ gpu: Renderer, width: Int, height: Int) throws {
        self.gpu = gpu
        #if METAL_PROBE
        metalProbe = try MetalProbe.make(gpu)
        #endif
        self.width = width
        self.height = height
        motion = try MotionMask(gpu.device, width: width, height: height)
        damage = try DamageMap(gpu.device, width: width, height: height, groups: motion.groups)
        columns = motion.groups.width
        rows = motion.groups.height
        let count = columns * rows
        guard let history = gpu.device.makeBuffer(length: count * MemoryLayout<SIMD2<UInt32>>.stride,
                                                   options: .storageModePrivate),
              let blockIDs = gpu.device.makeBuffer(length: count * MemoryLayout<SIMD2<UInt16>>.stride, options: .storageModePrivate),
              let dispatchCounts = gpu.device.makeBuffer(length: 3 * Self.inkOffset, options: .storageModeShared),
              let coverage = gpu.device.makeBuffer(length: count, options: .storageModeShared)
        else { throw Failure("Could not allocate the motion history.") }
        self.history = history
        self.blockIDs = blockIDs
        self.dispatchCounts = dispatchCounts
        self.coverage = coverage
        let n = Self.blocksPerSide
        tilesPerRow = (columns + n - 1) / n
        let tileRows = (rows + n - 1) / n
        masks = Array(repeating: 0, count: tilesPerRow * tileRows)
    }

    private func encoder(_ command: MTLCommandBuffer, _ pipeline: MTLComputePipelineState) throws -> MTLComputeCommandEncoder {
        #if METAL_PROBE
        if let metalProbe {
            return try metalProbe.encoder(command, pipeline)
        }
        #endif
        guard let encoder = command.makeComputeCommandEncoder() else { throw Failure("Could not encode a tile pass.") }
        encoder.setComputePipelineState(pipeline)
        return encoder
    }

    // MARK: - Motion and coverage passes

    // Split mode only changes pixels left of the midpoint. A tile that
    // crosses the midpoint still needs a redraw, including at odd widths.
    private func invalidatedWidth(for options: Options) -> Int {
        guard var previous = lastSettings else { return width }
        if previous == options { return 0 }
        previous.split = options.split
        return previous == options ? width / 2 : width
    }

    func scan(_ source: MTLTexture, _ options: Options, repeated: Bool, dirtyRects: [CGRect]? = nil,
              verifying: Bool = false, nowUS: UInt64 = DispatchTime.now().uptimeUS) throws -> MTLCommandBuffer {
        guard source.width == width, source.height == height, let command = gpu.queue.makeCommandBuffer()
        else { throw Failure("The captured image no longer fits the tile grid.") }

        refreshWidth = invalidatedWidth(for: options)
        lastSettings = options
        let isRepeat = repeated && lastUS != nil
        params = options
        params.tileSize = UInt32(MotionMask.tileSize)
        params.holdUS = MotionMask.holdUS
        params.repeated = isRepeat ? 1 : 0
        params.elapsedUS = elapsedSinceScan(nowUS)

        // Consult the completed scan before invalidating its summary.
        // Changed blocks only lose coverage until a hold expires.
        let release = lastUS == nil ? nil : motionSummary.releaseUS
        let canRelease = release.map { Int(params.elapsedUS) >= $0 } ?? false
        lastMotion = nil
        transparentVideo = false
        lastUS = nowUS
        memset(dispatchCounts.contents(), 0, 2 * Self.inkOffset)

        if isRepeat {
            #if LIVE_COMPARISON
            ProbeTiming.shared.count("scan.repeat")
            if !verifying && refreshWidth == 0 {
                switch TimerExperiment.active {
                case .fused:
                    try updateCoverage(command, source, findInk: canRelease, fused: true)
                    ProbeTiming.shared.count("timer49.fused")
                    return command
                case .workers where canRelease:
                    let limit = workerLimit(elapsed: params.elapsedUS)
                    try advanceTimers(command)
                    try updateCoverage(command, source, findInk: true, workerLimit: limit)
                    return command
                default: break
                }
            }
            #endif
            try advanceTimers(command)
        } else {
            damage.update(dirtyRects, nowUS: nowUS, verifying: verifying)
            #if METAL_PROBE
            metalProbe?.ordinarySparse = damage.sparse && !verifying
            #endif
            // Dense scans advance clean blocks directly in scanBlocks.
            if damage.sparse { try advanceTimers(command) }
            try scanChanges(command, source)
        }
        try updateCoverage(command, source, findInk: refreshWidth > 0 || canRelease)
        return command
    }

    static func needsTimeToRelease(at now: DispatchTime, due: DispatchTime) -> Bool {
        now.uptimeUS < due.uptimeUS
    }

    private func elapsedSinceScan(_ nowUS: UInt64) -> UInt32 {
        guard let lastUS, nowUS >= lastUS else { return .max }
        return UInt32(min(nowUS - lastUS, UInt64(MotionMask.holdUS)))
    }

    private var blockThreads: MTLSize { MTLSize(width: 16, height: 16, depth: 1) }

    private func dispatchGrid(_ encoder: MTLComputeCommandEncoder) {
        encoder.dispatchThreadgroups(MTLSize(width: (columns + 7) / 8, height: (rows + 7) / 8, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    }

    // One thread per block. A repeated frame needs no image reads at all.
    private func advanceTimers(_ command: MTLCommandBuffer) throws {
        let timers = try encoder(command, gpu.prepareScan)
        var grid = SIMD2(UInt32(columns), UInt32(rows))
        timers.setBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        timers.setBuffer(motion.remaining, offset: 0, index: 1)
        timers.setBuffer(damage.buffer, offset: 0, index: 2)
        timers.setBuffer(blockIDs, offset: 0, index: 3)
        timers.setBuffer(dispatchCounts, offset: 0, index: 4)
        timers.setBytes(&grid, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 5)
        dispatchGrid(timers)
        timers.endEncoding()
    }

    private func scanChanges(_ command: MTLCommandBuffer, _ source: MTLTexture) throws {
        let scan = try encoder(command, gpu.scanBlocks)
        scan.setTexture(source, index: 0)
        scan.setBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        scan.setBuffer(motion.remaining, offset: 0, index: 1)
        scan.setBuffer(history, offset: 0, index: 2)
        scan.setBuffer(damage.buffer, offset: 0, index: 3)
        var textHolds = SIMD2(MotionMask.isolatedTextUS, MotionMask.textHoldUS)
        scan.setBytes(&textHolds, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 4)
        scan.setBuffer(blockIDs, offset: 0, index: 5)
        var sparse: UInt32 = damage.sparse ? 1 : 0
        scan.setBytes(&sparse, length: MemoryLayout<UInt32>.stride, index: 6)
        scan.setBuffer(dispatchCounts, offset: 0, index: 7)
        if damage.sparse {
            scan.dispatchThreadgroups(MTLSize(width: damage.markedBlocks, height: 1, depth: 1),
                                      threadsPerThreadgroup: blockThreads)
        } else {
            scan.dispatchThreadgroups(motion.groups, threadsPerThreadgroup: blockThreads)
        }
        scan.endEncoding()
    }

    private func updateCoverage(_ command: MTLCommandBuffer, _ source: MTLTexture,
                                findInk: Bool, fused: Bool = false, workerLimit: Int = 256) throws {
        #if LIVE_COMPARISON
        let pipeline = fused ? gpu.prepareRepeat : gpu.prepareInk
        #else
        let pipeline = gpu.prepareInk
        #endif
        let border = try encoder(command, pipeline)
        var grid = SIMD2(UInt32(columns), UInt32(rows))
        var parameter = fused ? params.elapsedUS : UInt32(refreshWidth)
        border.setBytes(&grid, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
        border.setBuffer(motion.remaining, offset: 0, index: 1)
        border.setBuffer(motion.excluded, offset: 0, index: 2)
        border.setBuffer(coverage, offset: 0, index: 3)
        border.setBytes(&parameter, length: MemoryLayout<UInt32>.stride, index: 4)
        border.setBuffer(blockIDs, offset: 0, index: 5)
        border.setBuffer(dispatchCounts, offset: Self.inkOffset, index: 6)
        dispatchGrid(border)
        border.endEncoding()

        guard findInk else {
            #if LIVE_COMPARISON
            ProbeTiming.shared.count("passes.skippedInk")
            #endif
            return
        }
        let ink = try encoder(command, gpu.findInk)
        ink.setTexture(source, index: 0)
        ink.setBytes(&params, length: MemoryLayout<Options>.stride, index: 0)
        ink.setBuffer(motion.excluded, offset: 0, index: 1)
        ink.setBuffer(coverage, offset: 0, index: 2)
        ink.setBuffer(blockIDs, offset: 0, index: 3)
        ink.setBuffer(dispatchCounts, offset: Self.inkOffset, index: 4)
        // A fixed set of workers walks the compact list on the GPU.
        let workers = min(workerLimit, columns * rows)
        ink.dispatchThreadgroups(MTLSize(width: workers, height: 1, depth: 1),
                                 threadsPerThreadgroup: blockThreads)
        ink.endEncoding()
    }

    // Attach to the last capture after a publication. The frame queue never
    // submits another scan until this command and its result have drained.
    func compareVisible(in command: MTLCommandBuffer, from old: MTLTexture, to new: MTLTexture) throws {
        dispatchCounts.contents().storeBytes(of: UInt32(0), toByteOffset: Self.differenceOffset, as: UInt32.self)
        let check = try encoder(command, gpu.compareVisible)
        check.setTexture(old, index: 0)
        check.setTexture(new, index: 1)
        check.setBuffer(coverage, offset: 0, index: 0)
        check.setBuffer(dispatchCounts, offset: Self.differenceOffset, index: 1)
        check.dispatchThreadgroups(motion.groups, threadsPerThreadgroup: MTLSize(width: MotionMask.tileSize, height: 1, depth: 1))
        check.endEncoding()
    }

    var visiblePixelsMatch: Bool {
        dispatchCounts.contents().load(fromByteOffset: Self.differenceOffset, as: UInt32.self) == 0
    }

    // MARK: - Video and text deadlines

    private struct MotionSummary {
        let releaseUS: Int?
        let lastReleaseUS: Int
        let mostlyVideo: Bool
    }

    // Read only after scan completion. The shader already computed the wait
    // for each block, including its neighbors. No extra GPU pass is needed.
    private var motionSummary: MotionSummary {
        if let lastMotion { return lastMotion }
        let delays = motion.excluded.contents().assumingMemoryBound(to: UInt32.self)
        let count = rows * columns
        var first = UInt32.max
        var last: UInt32 = 0
        var longHolds = 0
        for i in 0..<count {
            let delay = delays[i]
            if delay > 0 { first = min(first, delay) }
            last = max(last, delay)
            if delay > MotionMask.textHoldUS { longHolds += 1 }
        }
        let summary = MotionSummary(releaseUS: first == .max ? nil : Int(first),
                                    lastReleaseUS: Int(last), mostlyVideo: longHolds > count / 2)
        lastMotion = summary
        return summary
    }

    // Never skip verification on the last release, even if capture goes idle.
    func hasLaterRelease(at us: UInt64) -> Bool {
        guard let lastUS, us >= lastUS else { return false }
        return us - lastUS < UInt64(motionSummary.lastReleaseUS)
    }

    var nextReleaseUS: Int? { motionSummary.releaseUS }
    var lastReleaseUS: Int { motionSummary.lastReleaseUS }
    var mostlyVideo: Bool { motionSummary.mostlyVideo }

    // Called on the frame queue between completed GPU passes. A hidden
    // block and a checked empty block both have a transparent overlay.
    func skipEmptyRelease(_ frame: CVPixelBuffer, options: Options, at us: UInt64)
        -> (advanceUS: Int, blocks: Int)? {
        guard options.overlay > 0, options == lastSettings, !mostlyVideo,
              let first = nextReleaseUS, hasLaterRelease(at: us), !damage.needsFullScan(at: us),
              CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height
        else { return nil }

        let elapsed = elapsedSinceScan(us)
        guard elapsed >= first else { return nil }
        let delays = motion.excluded.contents().assumingMemoryBound(to: UInt32.self)
        let flags = coverage.contents().assumingMemoryBound(to: UInt8.self)
        var ids: [Int] = []
        var next = UInt32.max
        for i in 0..<(rows * columns) {
            let delay = delays[i]
            if delay > elapsed {
                next = min(next, delay)
            } else if delay > 0 {
                guard ids.count < 16, flags[i] == 0 else { return nil }
                ids.append(i)
            }
        }
        guard next != .max, !ids.isEmpty else { return nil }
        #if LIVE_COMPARISON
        ProbeTiming.shared.count("timer50.checked")
        #endif
        guard Self.uniform(frame, indices: ids) else { return nil }

        // Keep lastUS and positive delays anchored to the last GPU scan.
        // The next real scan ages both private timers once, including all
        // skipped time. Advance the wake by the gap between deadlines.
        for i in ids {
            delays[i] = 0
            flags[i] = 1
        }
        lastMotion = MotionSummary(releaseUS: Int(next), lastReleaseUS: lastReleaseUS, mostlyVideo: false)
        return (Int(next) - first, ids.count)
    }

    // Read only the current frame. A different pixel anywhere inside the
    // one-pixel sampling border invalidates the proof for the entire batch.
    static func uniform(_ frame: CVPixelBuffer, indices: [Int]) -> Bool {
        guard !indices.isEmpty, CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return false }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
        let pitch = CVPixelBufferGetBytesPerRow(frame)
        let side = MotionMask.tileSize
        let columns = (width + side - 1) / side
        guard width > 0, height > 0, pitch >= width * 4 else { return false }
        for i in indices {
            guard i >= 0, i < columns * ((height + side - 1) / side) else { return false }
            let x = i % columns * side, y = i / columns * side
            let left = max(0, x - 1), top = max(0, y - 1)
            let right = min(width, x + side + 1), bottom = min(height, y + side + 1)
            let first = base.load(fromByteOffset: top * pitch + left * 4, as: UInt32.self)
            for row in top..<bottom {
                let pixels = base.advanced(by: row * pitch).assumingMemoryBound(to: UInt32.self)
                for col in left..<right where pixels[col] != first { return false }
            }
        }
        return true
    }

    #if LIVE_COMPARISON
    // The previous command has completed. No readback of the current GPU
    // pass is needed, even when most of the screen becomes visible at once.
    private func releasing(_ elapsed: UInt32, limit: Int) -> [Int]? {
        let mask = motion.excluded.contents().assumingMemoryBound(to: UInt32.self)
        return TimerExperiment.releases(mask, count: columns * rows, elapsed: elapsed, limit: limit)
    }

    private func workerLimit(elapsed: UInt32) -> Int {
        let count = releasing(elapsed, limit: 32)?.count ?? 0
        let limit = TimerExperiment.workerCount(count)
        ProbeTiming.shared.count("timer49.workers\(limit)")
        return limit
    }

    // Predict only. The usual GPU command always runs, and its result is
    // authoritative. Never hold onto a pixel buffer just to validate a guess.
    func predictEmpty(_ frame: CVPixelBuffer, options: Options, at us: UInt64) -> [Int]? {
        guard options.overlay > 0, options == lastSettings, !mostlyVideo,
              hasLaterRelease(at: us), !damage.needsFullScan(at: us) else { return nil }
        let start = DispatchTime.now().uptimeNanoseconds
        defer { ProbeTiming.shared.record("timer49.shadowCost", since: start) }
        guard let ids = releasing(elapsedSinceScan(us), limit: 16), !ids.isEmpty else { return nil }
        ProbeTiming.shared.count("timer49.shadowChecked")
        let begin = DispatchTime.now().uptimeNanoseconds
        let empty = TileRenderer.uniform(frame, indices: ids)
        ProbeTiming.shared.record("timer49.shadowRead", since: begin)
        guard empty else { return nil }
        ProbeTiming.shared.count("timer49.shadowEmpty")
        return ids
    }

    func checkEmptyPrediction(_ ids: [Int]) {
        let flags = coverage.contents().assumingMemoryBound(to: UInt8.self)
        let matched = inkBlockCount == ids.count && ids.allSatisfy { flags[$0] == 1 }
        ProbeTiming.shared.count(matched ? "timer49.shadowMatch" : "timer49.shadowMismatch")
    }

    // Only read after the scan has completed, before the next reset.
    var inkBlockCount: Int {
        Int(dispatchCounts.contents().load(fromByteOffset: Self.inkOffset, as: UInt32.self))
    }
    #endif

    // Never wait to clear an existing correction, even if just its
    // one-pixel sampling margin changed. Keep the final release independent.
    func canWaitForRelease(_ rects: [CGRect], at dueUS: UInt64) -> Bool {
        guard !rects.isEmpty, rects.count <= Self.maxBatchRects, !mostlyVideo,
              hasLaterRelease(at: dueUS), !damage.needsFullScan(at: dueUS) else { return false }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        return rects.allSatisfy { rect in
            rect.size.width > 0 && rect.size.height > 0 && bounds.contains(rect)
                && !touchesInk(rect.integral, bounds: bounds)
        }
    }

    // Called after canWaitForRelease validated the rectangles. Count
    // overlaps twice here to get a cheap upper bound without a damage map.
    func isSparseChange(_ rects: [CGRect]) -> Bool {
        var count = 0
        for rect in rects {
            let blocks = BlockRegion(rect)
            count += blocks.columns.count * blocks.rows.count
            if count * 2 >= rows * columns { return false }
        }
        return count > 0
    }

    // Called between completed draws. A static caption outside the video
    // can remain visible, but never defer removal of a changed text edge.
    func canBatchVideo(_ rects: [CGRect], unchanged: (CGRect) -> Bool = { _ in false }) -> Bool {
        guard lastUS != nil, motionSummary.mostlyVideo, rects.count <= Self.maxBatchRects else { return false }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let minimumVideoArea = bounds.width * bounds.height / 4
        guard rects.contains(where: { $0.width * $0.height >= minimumVideoArea }) else { return false }

        // An excluded window can be reported as dirty on every capture.
        // Verify only small regions that touch ink, never the video itself.
        var budget = Self.captionPixelBudget
        for rect in rects {
            guard rect.size.width > 0, rect.size.height > 0, bounds.contains(rect) else { return false }
            if transparentVideo { continue }
            let pixels = rect.integral
            guard touchesInk(pixels, bounds: bounds) else { continue }
            let size = Int(pixels.width) * Int(pixels.height)
            guard size <= budget, CGFloat(size) < minimumVideoArea, unchanged(pixels) else { return false }
            budget -= size
        }
        return true
    }

    private func touchesInk(_ region: CGRect, bounds: CGRect) -> Bool {
        // Correction samples the adjacent pixel. Expand before rounding
        // out to block boundaries. Coverage 2 means a visible correction.
        let area = region.insetBy(dx: -1, dy: -1).intersection(bounds)
        let blocks = BlockRegion(area)
        let flags = coverage.contents()
        for row in blocks.rows {
            let offset = row * columns + blocks.columns.lowerBound
            if memchr(flags + offset, 2, blocks.columns.count) != nil { return true }
        }
        return false
    }

    // The last completed scan marks each corrected 32×32 block with 2.
    // Check only those blocks for stale overlay pixels. All correction
    // paths sample at most one pixel away, including diagonal neighbours.
    // Read coverage on the frame queue, never while a scan is in flight.
    func visibleRegions() -> [CGRect] {
        if let cachedRegions { return cachedRegions }
        let flags = coverage.contents().assumingMemoryBound(to: UInt8.self)
        let side = MotionMask.tileSize
        var regions: [CGRect] = []
        for row in 0..<rows {
            let line = flags + row * columns
            var x = 0
            while x < columns {
                guard let hit = memchr(line + x, 2, columns - x) else { break }
                let start = hit - UnsafeMutableRawPointer(line)
                x = start + 1
                while x < columns && line[x] == 2 { x += 1 }
                let left = max(0, start * side - 1)
                let top = max(0, row * side - 1)
                let right = min(width, x * side + 1)
                let bottom = min(height, (row + 1) * side + 1)
                regions.append(CGRect(x: left, y: top, width: right - left, height: bottom - top))
            }
        }
        cachedRegions = regions
        return regions
    }

    // Cache byte offsets only. The two captured surfaces can have distinct
    // row padding, even when their dimensions and the ink mask are identical.
    func comparisonBands(oldStride: Int, newStride: Int) -> [ComparisonBand] {
        if let cached = cachedComparisons, cached.oldStride == oldStride, cached.newStride == newStride {
            return cached.bands
        }
        let bands = Self.disjointBands(visibleRegions()).map { rect in
            let x = Int(rect.minX) * 4, y = Int(rect.minY)
            return ComparisonBand(oldOffset: y * oldStride + x, newOffset: y * newStride + x,
                                  bytes: Int(rect.width) * 4, rows: Int(rect.height))
        }
        cachedComparisons = (oldStride, newStride, bands)
        return bands
    }

    // Runs are sorted by row. Adjacent one-pixel borders overlap between
    // rows. Split at their y boundaries and compare each pixel only once.
    static func disjointBands(_ runs: [CGRect]) -> [CGRect] {
        guard runs.count > 1 else { return runs }
        var result: [CGRect] = []
        var active: [CGRect] = []
        var i = 0
        var top = runs[0].minY
        while i < runs.count || !active.isEmpty {
            if active.isEmpty { top = runs[i].minY }
            while i < runs.count && runs[i].minY == top {
                active.append(runs[i])
                i += 1
            }
            active.sort { $0.minX < $1.minX }
            var bottom = i < runs.count ? runs[i].minY : CGFloat.greatestFiniteMagnitude
            for rect in active { bottom = min(bottom, rect.maxY) }
            var left = active[0].minX, right = active[0].maxX
            for rect in active.dropFirst() {
                if rect.minX > right {
                    result.append(CGRect(x: left, y: top, width: right - left, height: bottom - top))
                    left = rect.minX
                }
                right = max(right, rect.maxX)
            }
            result.append(CGRect(x: left, y: top, width: right - left, height: bottom - top))
            top = bottom
            active.removeAll { $0.maxY <= top }
        }
        return result
    }

    // MARK: - Tile layout

    // Coverage is 0 (moving), 1 (empty) or 2 (ink). Gather bit 1 from
    // each byte into the high byte, with the leftmost block in bit 0.
    static func packInk(_ values: UInt64) -> UInt8 {
        let ink = (UInt64(littleEndian: values) >> 1) & 0x0101_0101_0101_0101
        return UInt8((ink &* 0x0102_0408_1020_4080) >> 56)
    }

    // Unchanged blocks keep their original IOSurfaces in Core Animation.
    private func coverageMasks() -> [UInt64] {
        let n = Self.blocksPerSide
        let flags = UnsafeRawPointer(coverage.contents())
        var result = [UInt64](repeating: 0, count: masks.count)
        for y in 0..<rows {
            let row = flags + y * columns
            let base = (y / n) * tilesPerRow
            let shift = (y % n) * n
            for x in stride(from: 0, to: columns, by: n) {
                // One row of eight blocks forms one byte of the tile mask.
                // The last tile may end at a partial row, without padding.
                let bits: UInt8
                if x + n <= columns {
                    bits = Self.packInk(row.loadUnaligned(fromByteOffset: x, as: UInt64.self))
                } else {
                    var tail: UInt8 = 0
                    for i in x..<columns where row.load(fromByteOffset: i, as: UInt8.self) == 2 {
                        tail |= 1 << (i - x)
                    }
                    bits = tail
                }
                result[base + x / n] |= UInt64(bits) << shift
            }
        }
        return result
    }

    // MARK: - Tile allocation and writes

    private static let attributes = [
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        kCVPixelBufferMetalCompatibilityKey as String: true
    ] as CFDictionary
    private static let colorProfile = Renderer.space.copyPropertyList()
    private typealias Allocation = (patch: TilePatch, texture: MTLTexture)

    private static func makeSurface(width w: Int, height h: Int) throws -> IOSurfaceRef {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA,
                                  attributes, &buffer) == kCVReturnSuccess,
              let buffer, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        else { throw Failure("Could not allocate a correction tile.") }
        if let profile = colorProfile {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, profile)
        }
        return surface
    }

    // The mask has one bit per block, in row-major order. Allocate only
    // the smallest rectangle containing all occupied blocks.
    private static func occupiedBlocks(in mask: UInt64) -> (columns: Range<Int>, rows: Range<Int>) {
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
        return (left..<right, top..<bottom)
    }

    private static func allocate(_ index: Int, mask: UInt64, width: Int, height: Int,
                                 tilesPerRow: Int, device: MTLDevice, pool: TilePool) throws -> Allocation {
        let n = Self.blocksPerSide
        let crop = occupiedBlocks(in: mask)
        let side = MotionMask.tileSize
        let x = (index % tilesPerRow * n + crop.columns.lowerBound) * side
        let y = (index / tilesPerRow * n + crop.rows.lowerBound) * side
        let w = min(width - x, crop.columns.count * side)
        let h = min(height - y, crop.rows.count * side)
        // writeTile overwrites every pixel, including transparent blocks.
        let recycled = pool.take(width: w, height: h)
        let surface = try recycled ?? makeSurface(width: w, height: h)
        #if LIVE_COMPARISON
        ProbeTiming.shared.count(recycled == nil ? "surfaces.allocated" : "surfaces.reused")
        ProbeTiming.shared.tile(blocks: crop.columns.count * crop.rows.count, occupied: mask.nonzeroBitCount)
        #endif
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.format,
                                                            width: w, height: h, mipmapped: false)
        spec.storageMode = .shared
        spec.usage = .shaderWrite
        guard let texture = device.makeTexture(descriptor: spec, iosurface: surface, plane: 0)
        else { throw Failure("Could not map the correction tile to Metal.") }
        return (TilePatch(index: index, x: x, y: y, width: w, height: h, surface: surface), texture)
    }

    static func workerCount(for count: Int, processors: Int) -> Int {
        // Small batches lose more to scheduling than they gain in parallel.
        let limit = count >= 90 ? 10 : 4
        return max(1, min(processors, limit, count / 8))
    }

    private func prepare(_ indices: [Int], masks: [UInt64]) throws -> [Allocation] {
        let make: @Sendable (Int) throws -> Allocation = { [gpu, width, height, tilesPerRow, pool] i in
            try Self.allocate(i, mask: masks[i], width: width, height: height, tilesPerRow: tilesPerRow,
                              device: gpu.device, pool: pool)
        }
        let workers = Self.workerCount(for: indices.count, processors: processors)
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
        // Check the complete coverage map once per scan, including unchanged
        // blocks. A newly empty frame still needs to remove the previous tiles.
        transparentVideo = lastMotion?.mostlyVideo == true && memchr(coverage.contents(), 2, rows * columns) == nil
        if transparentVideo && masks.allSatisfy({ $0 == 0 }) { return ([], nil) }
        let next = coverageMasks()
        // The mask encodes exact positions, including removals. Pixels
        // themselves are always read from the current capture.
        if next != masks {
            cachedRegions = nil
            cachedComparisons = nil
        }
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
        writer.setBuffer(coverage, offset: 0, index: 3)
        for (patch, texture) in output {
            var origin = SIMD2(UInt32(patch.x), UInt32(patch.y))
            writer.setTexture(texture, index: 1)
            writer.setBytes(&origin, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 2)
            writer.dispatchThreadgroups(MTLSize(width: (patch.width + 15) / 16, height: (patch.height + 15) / 16, depth: 1),
                                        threadsPerThreadgroup: blockThreads)
            patches.append(patch)
        }
        masks = next
        return (patches, command)
    }
}
