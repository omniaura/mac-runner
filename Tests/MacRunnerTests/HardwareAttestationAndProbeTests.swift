import Foundation
import XCTest
@testable import MacRunner

final class HardwareAttestationAndProbeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-attest-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testAttestationKeyPersistsAndVerifiesSignedChallenge() throws {
        let service1 = HardwareAttestationService(storageDirectory: tempDir, forceSoftwareFallback: true)
        let caps = HardwareProbeService.collectCapabilities(activeVMSlots: 0, operatingMode: .dedicated)

        let report1 = try service1.attest(capabilities: caps, challengeNonce: "challenge-abc-123")
        XCTAssertEqual(report1.payload.keyBacking, .softwareFallback)
        XCTAssertEqual(report1.payload.challengeNonce, "challenge-abc-123")
        XCTAssertTrue(report1.publicKeyPEM.contains("BEGIN PUBLIC KEY"))
        XCTAssertTrue(HardwareAttestationService.verify(report1, expectedChallenge: "challenge-abc-123"))

        // Wrong expected challenge must fail verification
        XCTAssertFalse(HardwareAttestationService.verify(report1, expectedChallenge: "different-nonce"))

        // Tampering with payload must invalidate signature
        var tampered = report1
        tampered.payload.hardwareFingerprint = "0000000000000000"
        XCTAssertFalse(HardwareAttestationService.verify(tampered, expectedChallenge: "challenge-abc-123"))

        // New service instance pointing at the same directory reloads the exact same persistent key
        let service2 = HardwareAttestationService(storageDirectory: tempDir, forceSoftwareFallback: true)
        XCTAssertEqual(try service1.nodeID(), try service2.nodeID())
        XCTAssertEqual(try service1.publicKeyBase64(), try service2.publicKeyBase64())

        // Corrupting an existing identity file must throw instead of silently overwriting it
        let corruptDir = tempDir.appendingPathComponent("corrupt-id", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let corruptFile = corruptDir.appendingPathComponent("identity-key.json")
        try Data("not-json".utf8).write(to: corruptFile)
        let corruptService = HardwareAttestationService(storageDirectory: corruptDir, forceSoftwareFallback: true)
        XCTAssertThrowsError(try corruptService.nodeID())
        XCTAssertEqual(try String(contentsOf: corruptFile, encoding: .utf8), "not-json")
    }

    func testProbeCapabilitiesAndDeterministicBenchmarkJSONContract() async throws {
        let caps = HardwareProbeService.collectCapabilities(activeVMSlots: 1, operatingMode: .idleOnly)
        XCTAssertFalse(caps.chipModel.isEmpty)
        XCTAssertGreaterThan(caps.totalPhysicalCores, 0)
        XCTAssertGreaterThan(caps.unifiedMemoryBytes, 0)
        XCTAssertFalse(caps.macOSVersion.isEmpty)
        XCTAssertEqual(caps.operatingMode, .idleOnly)
        XCTAssertTrue((0...2).contains(caps.availableVMSlots))
        #if arch(arm64)
        XCTAssertTrue(caps.isAppleSilicon)
        XCTAssertEqual(caps.maxVMSlots, 2)
        XCTAssertEqual(caps.availableVMSlots, 1)
        #endif

        // Deterministic benchmark produces identical CPU and memory checksums for the same seed
        let bench1 = HardwareProbeService.runBenchmark(seed: 42, skipMetal: true)
        let bench2 = HardwareProbeService.runBenchmark(seed: 42, skipMetal: true)
        XCTAssertEqual(bench1.cpuChecksum, bench2.cpuChecksum)
        XCTAssertEqual(bench1.memoryChecksum, bench2.memoryChecksum)
        XCTAssertGreaterThan(bench1.cpuOpsPerSecond, 0)
        XCTAssertGreaterThan(bench1.memoryBandwidthGBPerSec, 0)

        // Full ProbeReport JSON round-trip with attestation
        let vmRoot = tempDir.appendingPathComponent("vms", isDirectory: true)
        let node = ComputeNode(
            vmManager: MacOSVMManager(driver: InMemoryVMDriver(), cloneManager: APFSCloneManager(rootDirectory: vmRoot), applyNetworkRulesDryRun: true),
            attestationService: HardwareAttestationService(storageDirectory: tempDir, forceSoftwareFallback: true)
        )
        let report = try await node.probe(
            includeBenchmark: true,
            challengeNonce: "probe-nonce-99",
            operatingMode: .dedicated,
            skipMetalBenchmark: true
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(report)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ProbeReport.self, from: data)

        XCTAssertEqual(decoded.schemaVersion, ProbeReport.currentSchemaVersion)
        XCTAssertEqual(decoded.capabilities.hardwareFingerprint, report.capabilities.hardwareFingerprint)
        XCTAssertNotNil(decoded.benchmark)
        XCTAssertNotNil(decoded.attestation)
        XCTAssertTrue(HardwareAttestationService.verify(decoded.attestation!, expectedChallenge: "probe-nonce-99"))
    }

    func testCLICommandParsingForVMAttestAndProbe() throws {
        // VM commands
        let create = try VMCommand.parse([
            "create", "worker-1",
            "--image", "/tmp/macos.img",
            "--vcpus", "4",
            "--memory-gb", "8",
            "--disk-gb", "64",
            "--network", "egress-tunnel",
            "--egress-interface", "wg0",
            "--egress-endpoint", "relay.example:51820",
            "--json"
        ]).get()
        if case .create(let opts) = create {
            XCTAssertEqual(opts.name, "worker-1")
            XCTAssertEqual(opts.baseImagePath, "/tmp/macos.img")
            XCTAssertEqual(opts.vcpus, 4)
            XCTAssertEqual(opts.memoryGB, 8)
            XCTAssertEqual(opts.networkMode, .egressTunnel)
            XCTAssertEqual(opts.egressInterface, "wg0")
            XCTAssertTrue(opts.json)
        } else {
            XCTFail("Expected .create")
        }

        XCTAssertEqual(try VMCommand.parse(["list", "--json"]).get(), .list(json: true))
        XCTAssertEqual(try VMCommand.parse(["stop", "worker-1", "--force"]).get(), .stop(target: "worker-1", force: true, json: false))
        XCTAssertEqual(try VMCommand.parse(["status", "--json"]).get(), .status(target: nil, json: true))

        // Attest command
        let attest = try AttestCommand.parse(["--challenge", "xyz", "--with-benchmark", "--mode", "idle-only", "--json"]).get()
        XCTAssertEqual(attest.challengeNonce, "xyz")
        XCTAssertTrue(attest.includeBenchmark)
        XCTAssertEqual(attest.operatingMode, .idleOnly)
        XCTAssertTrue(attest.json)

        // Probe command
        let probe = try ProbeCommand.parse(["--json", "--challenge", "n1", "--skip-benchmark"]).get()
        XCTAssertTrue(probe.json)
        XCTAssertEqual(probe.challengeNonce, "n1")
        XCTAssertTrue(probe.skipBenchmark)

        // Infer egress-tunnel when --egress-interface is passed without --network
        let inferred = try VMCommand.parse(["create", "w2", "--image", "/tmp/m.img", "--egress-interface", "wg0"]).get()
        if case .create(let opts) = inferred {
            XCTAssertEqual(opts.networkMode, .egressTunnel)
        } else {
            XCTFail("Expected .create")
        }

        // Reject invalid flag combinations & overflowing sizes
        XCTAssertThrowsError(try VMCommand.parse(["create", "w3", "--image", "/tmp/m.img", "--network", "isolated", "--egress-interface", "wg0"]).get())
        XCTAssertThrowsError(try VMCommand.parse(["create", "w4", "--image", "/tmp/m.img", "--egress-endpoint", "relay:51820"]).get())
        XCTAssertThrowsError(try VMCommand.parse(["create", "w5", "--image", "/tmp/m.img", "--memory-gb", "17179869184"]).get())
        XCTAssertThrowsError(try VMCommand.parse(["create", "w6", "--image", "/tmp/m.img", "--disk-gb", "999999"]).get())

        // Configured maxVMSlots caps reported availableVMSlots
        let cappedCaps = HardwareProbeService.collectCapabilities(activeVMSlots: 1, configuredMaxVMSlots: 1)
        XCTAssertEqual(cappedCaps.availableVMSlots, 0)
    }
}
