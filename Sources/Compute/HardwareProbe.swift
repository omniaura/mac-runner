import CryptoKit
import Darwin
import Foundation
#if canImport(Metal)
import Metal
#endif

/// Host operating mode advertised to external compute schedulers / verifiers.
enum NodeOperatingMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// Host is dedicated to serving workloads continuously (subject to battery/disk guards).
    case dedicated
    /// Host only accepts compute leases when idle / outside quiet hours.
    case idleOnly = "idle-only"
}

/// Verified Apple Silicon / macOS host capabilities reported by `mac-runner probe` and `attest`.
struct HostCapabilities: Codable, Sendable, Equatable {
    var chipModel: String
    var hardwareModel: String
    var architecture: String
    var isAppleSilicon: Bool
    var performanceCores: Int
    var efficiencyCores: Int
    var totalPhysicalCores: Int
    var totalLogicalCores: Int
    var unifiedMemoryBytes: UInt64
    var macOSVersion: String
    var metalDeviceName: String?
    var metalRecommendedMaxWorkingSetBytes: UInt64?
    var metalHasUnifiedMemory: Bool
    var maxVMSlots: Int
    var activeVMSlots: Int
    var availableVMSlots: Int
    var operatingMode: NodeOperatingMode
    var hardwareFingerprint: String

    /// Computes a deterministic SHA-256 digest of the canonical capability fields.
    func canonicalDigest() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Deterministic CPU, memory-bandwidth, and Metal GPU micro-benchmark results.
struct BenchmarkResult: Codable, Sendable, Equatable {
    var seed: UInt64
    var cpuOpsPerSecond: Double
    var cpuElapsedMs: Double
    var cpuChecksum: String
    var memoryBandwidthGBPerSec: Double
    var memoryElapsedMs: Double
    var memoryChecksum: String
    var metalAvailable: Bool
    var metalGFLOPS: Double?
    var metalElapsedMs: Double?
    var metalChecksum: String?
    var totalElapsedMs: Double

    func canonicalDigest() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Full JSON contract returned by `mac-runner probe --json`.
struct ProbeReport: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var timestamp: Date
    var capabilities: HostCapabilities
    var benchmark: BenchmarkResult?
    var attestation: AttestationReport?

    static let currentSchemaVersion = 1
}

/// Inspects native Apple Silicon hardware capabilities via `sysctl` and `Metal`
/// and runs deterministic local micro-benchmarks.
enum HardwareProbeService {
    /// Default deterministic benchmark seed.
    static let defaultBenchmarkSeed: UInt64 = 0xD177_0A51_C0DE_2026

    /// Collects live host capabilities.
    static func collectCapabilities(
        activeVMSlots: Int = 0,
        configuredMaxVMSlots: Int? = nil,
        operatingMode: NodeOperatingMode = .dedicated
    ) -> HostCapabilities {
        let chipModel = sysctlString("machdep.cpu.brand_string")
            ?? sysctlString("hw.model")
            ?? "Unknown Apple Mac"
        let hardwareModel = sysctlString("hw.model") ?? "Unknown"
        #if arch(arm64)
        let arch = "arm64"
        let isAppleSilicon = true
        #else
        let arch = "x86_64"
        let isAppleSilicon = false
        #endif

        let totalPhysical = sysctlInt("hw.physicalcpu") ?? ProcessInfo.processInfo.processorCount
        let totalLogical = sysctlInt("hw.logicalcpu") ?? ProcessInfo.processInfo.processorCount
        let perfCores = sysctlInt("hw.perflevel0.physicalcpu") ?? totalPhysical
        let effCores = sysctlInt("hw.perflevel1.physicalcpu") ?? 0
        let memoryBytes = sysctlUInt64("hw.memsize") ?? ProcessInfo.processInfo.physicalMemory

        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"

        var metalName: String?
        var metalWorkingSet: UInt64?
        var metalUnified = false

        #if canImport(Metal)
        if let device = MTLCreateSystemDefaultDevice() {
            metalName = device.name
            metalWorkingSet = device.recommendedMaxWorkingSetSize
            metalUnified = device.hasUnifiedMemory
        }
        #endif

        let hardwareMaxSlots = isAppleSilicon ? MacOSVMConstants.maxConcurrentMacOSVMs : 0
        let maxSlots = configuredMaxVMSlots.map { min(max(0, $0), hardwareMaxSlots) } ?? hardwareMaxSlots
        let clampedActive = min(max(0, activeVMSlots), hardwareMaxSlots)
        let availableSlots = max(0, maxSlots - clampedActive)

        let fingerprintInput = [
            chipModel,
            hardwareModel,
            arch,
            "\(perfCores):\(effCores):\(totalPhysical)",
            "\(memoryBytes)",
            metalName ?? "no-metal"
        ].joined(separator: "|")
        let fingerprint = SHA256.hash(data: Data(fingerprintInput.utf8))
            .map { String(format: "%02x", $0) }
            .joined()

        return HostCapabilities(
            chipModel: chipModel,
            hardwareModel: hardwareModel,
            architecture: arch,
            isAppleSilicon: isAppleSilicon,
            performanceCores: perfCores,
            efficiencyCores: effCores,
            totalPhysicalCores: totalPhysical,
            totalLogicalCores: totalLogical,
            unifiedMemoryBytes: memoryBytes,
            macOSVersion: osVersion,
            metalDeviceName: metalName,
            metalRecommendedMaxWorkingSetBytes: metalWorkingSet,
            metalHasUnifiedMemory: metalUnified,
            maxVMSlots: maxSlots,
            activeVMSlots: clampedActive,
            availableVMSlots: availableSlots,
            operatingMode: operatingMode,
            hardwareFingerprint: fingerprint
        )
    }

    /// Runs a fast, deterministic CPU + memory-bandwidth + Metal compute micro-benchmark.
    static func runBenchmark(
        seed: UInt64 = defaultBenchmarkSeed,
        skipMetal: Bool = false
    ) -> BenchmarkResult {
        let totalStart = ContinuousClock.now

        // 1. Deterministic CPU micro-benchmark (chained SHA-256 + 64-bit mixing)
        let cpuIterations = 40_000
        let cpuStart = ContinuousClock.now
        var state = seed
        var hashInput = Data(count: 32)
        for i in 0..<cpuIterations {
            state = state &* 6364136223846793005 &+ UInt64(i) &+ 1442695040888963407
            withUnsafeBytes(of: state.littleEndian) { bytes in
                hashInput.replaceSubrange(0..<8, with: bytes)
            }
            if i % 64 == 0 {
                let digest = SHA256.hash(data: hashInput)
                digest.withUnsafeBytes { raw in
                    let firstWord = raw.load(as: UInt64.self)
                    state ^= firstWord
                }
            }
        }
        let cpuDuration = totalStart.duration(to: ContinuousClock.now)
        let _ = cpuDuration // silence unused if needed
        let cpuElapsedSec = durationSeconds(cpuStart.duration(to: ContinuousClock.now))
        let cpuOpsPerSec = Double(cpuIterations) / max(cpuElapsedSec, 1e-6)
        let cpuChecksum = String(format: "%016llx", state)

        // 2. Deterministic memory-bandwidth micro-benchmark (32 MiB contiguous copy & fold)
        let elementCount = 2 * 1024 * 1024 // 16 MiB per buffer (32 MiB read+write per pass)
        let passes = 4
        var src = [UInt64](repeating: 0, count: elementCount)
        var dst = [UInt64](repeating: 0, count: elementCount)
        for i in 0..<elementCount {
            src[i] = seed ^ UInt64(i &* 2654435761)
        }
        let memStart = ContinuousClock.now
        var memFold: UInt64 = 0
        for pass in 0..<passes {
            src.withUnsafeBufferPointer { sPtr in
                dst.withUnsafeMutableBufferPointer { dPtr in
                    _ = memcpy(dPtr.baseAddress!, sPtr.baseAddress!, elementCount * MemoryLayout<UInt64>.size)
                }
            }
            memFold ^= dst[(pass * 4099) % elementCount] ^ dst[elementCount - 1 - pass]
        }
        let memElapsedSec = durationSeconds(memStart.duration(to: ContinuousClock.now))
        let totalBytesMoved = Double(elementCount * MemoryLayout<UInt64>.size * 2 * passes)
        let memGBPerSec = (totalBytesMoved / 1_000_000_000.0) / max(memElapsedSec, 1e-6)
        let memChecksum = String(format: "%016llx", memFold)

        // 3. Deterministic Metal compute micro-benchmark
        var metalAvailable = false
        var metalGFLOPS: Double?
        var metalElapsedMs: Double?
        var metalChecksum: String?

        if !skipMetal {
            if let metalResult = runMetalComputeBenchmark(seed: seed) {
                metalAvailable = true
                metalGFLOPS = metalResult.gflops
                metalElapsedMs = metalResult.elapsedMs
                metalChecksum = metalResult.checksum
            }
        }

        let totalElapsedMs = durationSeconds(totalStart.duration(to: ContinuousClock.now)) * 1000.0

        return BenchmarkResult(
            seed: seed,
            cpuOpsPerSecond: (cpuOpsPerSec * 100).rounded() / 100,
            cpuElapsedMs: (cpuElapsedSec * 1000.0 * 1000).rounded() / 1000,
            cpuChecksum: cpuChecksum,
            memoryBandwidthGBPerSec: (memGBPerSec * 100).rounded() / 100,
            memoryElapsedMs: (memElapsedSec * 1000.0 * 1000).rounded() / 1000,
            memoryChecksum: memChecksum,
            metalAvailable: metalAvailable,
            metalGFLOPS: metalGFLOPS.map { ($0 * 100).rounded() / 100 },
            metalElapsedMs: metalElapsedMs.map { ($0 * 1000).rounded() / 1000 },
            metalChecksum: metalChecksum,
            totalElapsedMs: (totalElapsedMs * 1000).rounded() / 1000
        )
    }

    // MARK: - Metal Compute Kernel

    private struct MetalBenchmarkOutput {
        let gflops: Double
        let elapsedMs: Double
        let checksum: String
    }

    private static func runMetalComputeBenchmark(seed: UInt64) -> MetalBenchmarkOutput? {
        #if canImport(Metal)
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return nil
        }

        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void bench_fma(
            device const float *input [[buffer(0)]],
            device float *output [[buffer(1)]],
            uint id [[thread_position_in_grid]]
        ) {
            float x = input[id];
            float a = 1.000123f;
            float b = 0.000456f;
            for (int i = 0; i < 256; i++) {
                x = fma(x, a, b);
                x = fma(x, 0.999877f, -b);
            }
            output[id] = x;
        }
        """

        guard let library = try? device.makeLibrary(source: shaderSource, options: nil),
              let function = library.makeFunction(name: "bench_fma"),
              let pipeline = try? device.makeComputePipelineState(function: function) else {
            return nil
        }

        let count = 262_144 // 256K floats -> 262144 * 256 * 2 FMAs * 2 FLOPs = ~268M FLOPs
        let byteLength = count * MemoryLayout<Float>.size
        guard let inputBuffer = device.makeBuffer(length: byteLength, options: .storageModeShared),
              let outputBuffer = device.makeBuffer(length: byteLength, options: .storageModeShared) else {
            return nil
        }

        let inPtr = inputBuffer.contents().bindMemory(to: Float.self, capacity: count)
        let seedFloat = Float(seed % 997) / 997.0
        for i in 0..<count {
            inPtr[i] = seedFloat + Float(i & 0xFF) * 0.001
        }

        guard let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return nil
        }

        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(inputBuffer, offset: 0, index: 0)
        encoder.setBuffer(outputBuffer, offset: 0, index: 1)

        let threadgroupWidth = min(pipeline.maxTotalThreadsPerThreadgroup, 256)
        let gridSize = MTLSize(width: count, height: 1, depth: 1)
        let threadgroupSize = MTLSize(width: threadgroupWidth, height: 1, depth: 1)
        encoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadgroupSize)
        encoder.endEncoding()

        let start = ContinuousClock.now
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let elapsedSec = durationSeconds(start.duration(to: ContinuousClock.now))

        guard commandBuffer.status == .completed else {
            return nil
        }

        let outPtr = outputBuffer.contents().bindMemory(to: Float.self, capacity: count)
        var acc: UInt64 = 0
        for i in stride(from: 0, to: count, by: 257) {
            acc ^= UInt64(outPtr[i].bitPattern) &* UInt64(i + 1)
        }

        // 256 iterations * 2 FMAs * 2 FLOPs per FMA = 1024 FLOPs per thread
        let totalFlops = Double(count) * 1024.0
        let gflops = (totalFlops / 1_000_000_000.0) / max(elapsedSec, 1e-6)

        return MetalBenchmarkOutput(
            gflops: gflops,
            elapsedMs: elapsedSec * 1000.0,
            checksum: String(format: "%016llx", acc)
        )
        #else
        return nil
        #endif
    }

    // MARK: - sysctl Helpers

    private static func sysctlString(_ name: String) -> String? {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    private static func sysctlUInt64(_ name: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    private static func durationSeconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
