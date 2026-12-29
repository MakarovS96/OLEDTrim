import Foundation
import Metal

// Compiled only into the comparison app. Each tile renderer submits one
// command at a time and resolves its samples before reusing the buffer.
final class MetalProbe {
    private let gpu: Renderer
    private let alternate: MTLComputePipelineState?
    private let counters: MTLCounterSampleBuffer?
    var ordinarySparse = false
    private var sparseIndex = 0
    private var variant = "current"
    private var stages: [String] = []

    static func make(_ gpu: Renderer) throws -> MetalProbe? {
        let env = ProcessInfo.processInfo.environment
        let path = env["OLEDTRIM_ALTERNATE_SHADER"]
        let trace = env["OLEDTRIM_STAGE_TRACE"] == "1"
        guard trace || path != nil else { return nil }
        return try MetalProbe(gpu, path: path, trace: trace)
    }

    private init(_ gpu: Renderer, path: String?, trace: Bool) throws {
        self.gpu = gpu
        let device = gpu.device
        if let path {
            let source = try String(contentsOfFile: path, encoding: .utf8)
            guard source.contains("uint hiddenUS;"), source.contains("uint recentUS;") else {
                throw Failure("Use a comparison shader with 32-bit microsecond timers.")
            }
            let library = try device.makeLibrary(source: source, options: nil)
            guard let function = library.makeFunction(name: "scanBlocks") else {
                throw Failure("The comparison shader needs a compatible scanBlocks kernel.")
            }
            alternate = try device.makeComputePipelineState(function: function)
        } else {
            alternate = nil
        }
        guard trace else { counters = nil; return }
        guard device.supportsCounterSampling(.atStageBoundary),
              let set = device.counterSets?.first(where: { $0.name == MTLCommonCounterSet.timestamp.rawValue }) else {
            throw Failure("This GPU does not support compute-stage timestamps.")
        }
        let descriptor = MTLCounterSampleBufferDescriptor()
        descriptor.counterSet = set
        descriptor.storageMode = .shared
        descriptor.sampleCount = 12
        counters = try device.makeCounterSampleBuffer(descriptor: descriptor)
        Self.clock(device)
    }

    // Alternate ordinary sparse scans in ABBA order. Repeats, verification
    // and periodic full scans never advance the sequence.
    func encoder(_ command: MTLCommandBuffer, _ pipeline: MTLComputePipelineState) throws -> MTLComputeCommandEncoder {
        var selected = pipeline
        let name: String
        if pipeline === gpu.scanBlocks {
            name = "scanBlocks"
            if ordinarySparse, let alternate {
                if [1, 2].contains(sparseIndex % 4) {
                    selected = alternate
                    variant = "alternate"
                }
                sparseIndex += 1
            }
        } else if pipeline === gpu.prepareScan { name = "prepareScan" }
        else if pipeline === gpu.prepareRepeat { name = "prepareRepeat" }
        else if pipeline === gpu.prepareInk { name = "prepareInk" }
        else if pipeline === gpu.findInk { name = "findInk" }
        else if pipeline === gpu.compareVisible { name = "compareVisible" }
        else if pipeline === gpu.writeTile { name = "writeTile" }
        else { throw Failure("Unknown compute stage.") }

        let encoder: MTLComputeCommandEncoder?
        if let counters {
            let descriptor = MTLComputePassDescriptor()
            let index = 2 * stages.count
            guard index + 1 < counters.sampleCount,
                  let attachment = descriptor.sampleBufferAttachments[0] else {
                throw Failure("No free Metal timestamp slots.")
            }
            attachment.sampleBuffer = counters
            attachment.startOfEncoderSampleIndex = index
            attachment.endOfEncoderSampleIndex = index + 1
            encoder = command.makeComputeCommandEncoder(descriptor: descriptor)
        } else {
            encoder = command.makeComputeCommandEncoder()
        }
        guard let encoder else { throw Failure("Could not encode the comparison pass.") }
        stages.append(name)
        encoder.setComputePipelineState(selected)
        return encoder
    }

    private struct Record {
        let pass: Int
        let phase, variant: String
        let stages: [String]
        let ticks: [UInt64]
    }

    private static let lock = NSLock()
    private static var records: [Record] = []
    private static var device: MTLDevice?

    private static func clock(_ gpu: MTLDevice) {
        let pair = gpu.sampleTimestamps()
        print("GPU_CLOCK", pair.cpu, pair.gpu)
    }

    func completed(pass: Int, phase: String) {
        let count = 2 * stages.count
        var ticks: [UInt64] = []
        if let counters, let data = try? counters.resolveCounterRange(0..<count),
           data.count == count * MemoryLayout<MTLCounterResultTimestamp>.stride {
            ticks = data.withUnsafeBytes { bytes in
                (0..<count).map { bytes.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) }
            }
        }
        let record = Record(pass: pass, phase: phase, variant: variant, stages: stages, ticks: ticks)
        Self.lock.withLock {
            if counters != nil { Self.device = gpu.device }
            Self.records.append(record)
        }
        stages.removeAll(keepingCapacity: true)
        variant = "current"
    }

    static func report() {
        let (gpu, entries) = lock.withLock { (device, records) }
        if let gpu { clock(gpu) }
        for entry in entries {
            print("PIPELINE", entry.pass, entry.phase, entry.variant)
            guard gpu != nil else { continue }
            for (i, stage) in entry.stages.enumerated() {
                let ticks = entry.ticks
                let valid = ticks.count > i*2 + 1 && ticks[i*2] > 0 &&
                    ticks[i*2+1] >= ticks[i*2] && ticks[i*2+1] != UInt64.max
                print("STAGE", entry.pass, entry.phase, stage,
                      valid ? ticks[i*2] : 0, valid ? ticks[i*2+1] : 0)
            }
        }
    }
}
