import Metal
import CoreGraphics

// A half-open pixel rectangle may straddle several motion blocks. Always
// round outwards, both when marking damage and when checking nearby text.
struct BlockRegion {
    let columns: Range<Int>
    let rows: Range<Int>

    init(_ rect: CGRect) {
        let side = MotionMask.tileSize
        let firstColumn = Int(rect.minX) / side
        let firstRow = Int(rect.minY) / side
        let endColumn = (Int(ceil(rect.maxX)) + side - 1) / side
        let endRow = (Int(ceil(rect.maxY)) + side - 1) / side
        columns = firstColumn..<endColumn
        rows = firstRow..<endRow
    }
}

// ScreenCaptureKit describes damage in physical pixels. Populate a reusable
// byte per motion block. An untrusted list falls back to scanning the image.
final class DamageMap {
    private static let maxRectangles = 256
    private static let fullScanIntervalMS: UInt64 = 1_000
    let buffer: MTLBuffer
    private let width, height, columns, count: Int
    private var lastFullUS: UInt64?
    private var cachedVerification: (rects: [CGRect], map: [UInt8], marked: Int)?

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
        guard let entries = value as? [Any], !entries.isEmpty, entries.count <= maxRectangles else { return nil }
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

    // A missing interval invalidates the entire chain until the next scan.
    // Leave coordinate checks to update(), where the display bounds are known.
    static func merging(_ previous: [CGRect]?, _ next: [CGRect]?) -> [CGRect]? {
        guard let previous, !previous.isEmpty, let next, !next.isEmpty,
              previous.count + next.count <= maxRectangles else { return nil }
        // Players often invalidate exactly the same viewport on each frame.
        if previous.count == 1, next.count == 1,
           previous[0].origin == next[0].origin, previous[0].size == next[0].size {
            return previous
        }
        return previous + next
    }

    // A skipped capture must never postpone the periodic full refresh.
    func needsFullScan(at nowUS: UInt64) -> Bool {
        guard let last = lastFullUS, nowUS >= last else { return true }
        return nowUS - last >= Self.fullScanIntervalMS * 1_000
    }

    // Keep CPU comparisons small even when the capture reports overlapping
    // rectangles. Validate every bound before reading a single pixel.
    func canCompare(_ rects: [CGRect]) -> Bool {
        guard !rects.isEmpty, rects.count <= 16 else { return false }
        var budget = min(65_536, width * height / 4)
        for rect in rects {
            guard isValid(rect) else { return false }
            let pixels = rect.integral
            budget -= Int(pixels.width) * Int(pixels.height)
            if budget < 0 { return false }
        }
        return true
    }

    private func isValid(_ rect: CGRect) -> Bool {
        rect.size.width > 0 && rect.size.height > 0 &&
        rect.minX >= 0 && rect.minY >= 0 &&
        rect.maxX <= CGFloat(width) && rect.maxY <= CGFloat(height) &&
        rect.maxX > rect.minX && rect.maxY > rect.minY
    }

    #if LIVE_COMPARISON
    private(set) var scanReason = "initial"
    #endif
    private(set) var partial = false
    private(set) var markedBlocks = 0
    var sparse: Bool { markedBlocks > 0 && markedBlocks * 2 < count }

    // The map holds one byte (0 or 1) per block. Count the union, not the
    // sum of the rectangle areas. Overlaps are common after coalescing.
    private func population(_ bytes: UnsafeRawPointer) -> Int {
        var total = 0
        var i = 0
        while i + 8 <= count {
            total += bytes.load(fromByteOffset: i, as: UInt64.self).nonzeroBitCount
            i += 8
        }
        while i < count {
            total += Int(bytes.load(fromByteOffset: i, as: UInt8.self))
            i += 1
        }
        return total
    }

    // Serial access only, after the previous GPU job has finished.
    func update(_ rects: [CGRect]?, nowUS: UInt64, verifying: Bool = false) {
        markedBlocks = count
        partial = false
        let bytes = buffer.contents()
        func fullScan(_ reason: String) {
            #if LIVE_COMPARISON
            scanReason = "full." + reason
            ProbeTiming.shared.count("scan." + scanReason)
            #endif
            memset(bytes, 1, count)
            lastFullUS = nowUS
        }
        if needsFullScan(at: nowUS) {
            return fullScan(lastFullUS.map { nowUS >= $0 } == true ? "periodic" : "initial")
        }
        // External hints are bounded in rectangles() and merging(). The
        // renderer can supply more than 256 trusted runs of visible blocks.
        guard let rects, !rects.isEmpty, verifying || rects.count <= Self.maxRectangles
        else { return fullScan("noUsableHints") }
        if verifying, let cached = cachedVerification, cached.rects == rects {
            cached.map.withUnsafeBytes { bytes.copyMemory(from: $0.baseAddress!, byteCount: count) }
            markedBlocks = cached.marked
        } else {
            memset(bytes, 0, count)
            var largest = 0
            for rect in rects {
                guard isValid(rect) else { return fullScan("invalidBounds") }
                let blocks = BlockRegion(rect)
                largest = max(largest, blocks.columns.count * blocks.rows.count)
                for row in blocks.rows {
                    let offset = row * columns + blocks.columns.lowerBound
                    memset(bytes + offset, 1, blocks.columns.count)
                }
            }
            // Single rectangles and reports containing a full-screen rectangle
            // already have an exact count. Avoid a second walk in both cases.
            markedBlocks = rects.count == 1 || largest == count ? largest : population(bytes)
            if verifying {
                let map = UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: count)
                cachedVerification = (rects, Array(map), markedBlocks)
            }
        }
        partial = markedBlocks < count
        if !partial { lastFullUS = nowUS }
        #if LIVE_COMPARISON
        scanReason = sparse ? "sparse" : (partial ? "dense" : "full.allDirty")
        ProbeTiming.shared.count("scan." + scanReason)
        #endif
    }
}
