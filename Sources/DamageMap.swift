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
        return previous + next
    }

    // A skipped capture must never postpone the periodic full refresh.
    func needsFullScan(at nowMS: UInt64) -> Bool {
        guard let last = lastFullMS, nowMS >= last else { return true }
        return nowMS - last >= Self.fullScanIntervalMS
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

    private(set) var scanLimit = 0
    var sparse: Bool { scanLimit > 0 }

    // Serial access only, after the previous GPU job has finished.
    func update(_ rects: [CGRect]?, nowMS: UInt64) {
        scanLimit = 0
        let bytes = buffer.contents()
        func fullScan(_ reason: String) {
            #if LIVE_COMPARISON
            ProbeTiming.shared.count("scan.full." + reason)
            #endif
            memset(bytes, 1, count)
            lastFullMS = nowMS
        }
        if needsFullScan(at: nowMS) {
            return fullScan(lastFullMS.map { nowMS >= $0 } == true ? "periodic" : "initial")
        }
        guard let rects, !rects.isEmpty, rects.count <= Self.maxRectangles else { return fullScan("noUsableHints") }
        memset(bytes, 0, count)
        var upperBound = 0
        for rect in rects {
            guard isValid(rect) else { return fullScan("invalidBounds") }
            let blocks = BlockRegion(rect)
            upperBound += blocks.columns.count * blocks.rows.count
            for row in blocks.rows {
                let offset = row * columns + blocks.columns.lowerBound
                memset(bytes + offset, 1, blocks.columns.count)
            }
        }
        // Overlaps only overestimate the work. Dense frames skip compaction.
        if upperBound * 2 < count { scanLimit = upperBound }
        #if LIVE_COMPARISON
        if sparse {
            ProbeTiming.shared.count("scan.sparse")
        } else {
            let full = !UnsafeRawBufferPointer(start: bytes, count: count).contains(0)
            ProbeTiming.shared.count(full ? "scan.full.allDirty" : "scan.dense")
        }
        #endif
    }
}
