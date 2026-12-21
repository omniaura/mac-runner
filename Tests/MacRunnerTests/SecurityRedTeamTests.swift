import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import MacRunner

/// Adversarial red-team regression suite covering Passes 1–5 of the mac-runner security audit:
/// - Pass 1: Sidecar IPC (CSRF/Origin/Sec-Fetch-Site, DNS rebinding Host, Content-Type, HTTP smuggling,
///   Slowloris/connection caps, token entropy, constant-time compare, PID-reuse identity)
/// - Pass 2: Host Integrity & Crypto (PATH/DYLD scrubbing, subprocess timeouts, code signature depth,
///   O_NOFOLLOW binary hashing, X.509 chain expiry/CA/self-signed rejection, domain separation,
///   ConfidentialSession nonce uniqueness, tamper, zeroization & bootstrap script injection)
/// - Pass 3: VM Isolation, `pf` injection, DNS leak prevention, `secureWipe` symlink escape,
///   0o700/0o600 permissions, Tier 2 device lockdown
/// - Pass 4/5: Concurrent 2-VM slot race, cross-process registry slot cap, mid-boot P_TRACED race,
///   YAML bomb/config injection, shell quoting, symlink log overwrite, username/sudoers validation
final class SecurityRedTeamTests: XCTestCase {
    private var tempDir: URL!
    private var baseImageURL: URL!
    private var auxTemplateURL: URL!

    private let strongToken = "9f8e7d6c5b4a392817263544536271809f8e7d6c"

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-redteam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        baseImageURL = tempDir.appendingPathComponent("base-macos.img")
        try Data(repeating: 0xCD, count: 4096).write(to: baseImageURL)

        auxTemplateURL = tempDir.appendingPathComponent("base-aux.img")
        try Data("EFIVARS-SENSITIVE-STATE-1234567890".utf8).write(to: auxTemplateURL)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Helpers

    private func makeTestSidecar(token: String? = nil) -> SidecarServer {
        let vmDir = tempDir.appendingPathComponent("vms-\(UUID().uuidString)", isDirectory: true)
        let attestDir = tempDir.appendingPathComponent("attest-\(UUID().uuidString)", isDirectory: true)
        let vmManager = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: APFSCloneManager(rootDirectory: vmDir),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let attestation = HardwareAttestationService(
            storageDirectory: attestDir,
            forceSoftwareFallback: true
        )
        let node = ComputeNode(
            vmManager: vmManager,
            attestationService: attestation,
            operatingMode: .idleOnly
        )
        let config = SidecarConfiguration(
            port: 0,
            token: token ?? strongToken,
            operatingMode: .idleOnly,
            version: "1.26.0-redteam"
        )
        return SidecarServer(
            configuration: config,
            computeNode: node,
            settingsProvider: { .default },
            powerStateProvider: { PowerState(isOnBattery: false, batteryLevel: 100) },
            postureProvider: { service, teamID in
                Self.makeHealthyPosture(
                    teamID: teamID ?? "ABCD123456",
                    seKeyBacked: (try? service.keyBacking) == .secureEnclave
                )
            }
        )
    }

    private static func makeHealthyPosture(
        sipRawConfig: UInt32 = 0,
        sipEnabled: Bool = true,
        teamID: String? = "ABCD123456",
        isAdHoc: Bool = false,
        signingAuthorityValid: Bool = true,
        hasDangerousDYLD: Bool = false,
        dyldInjected: Bool = false,
        seKeyBacked: Bool = true
    ) -> HostSecurityPosture {
        HostSecurityPosture.build(
            sip: SIPStatus(
                isEnabled: sipEnabled,
                rawConfig: sipRawConfig,
                relaxedFlags: SIPStatus.decodeRelaxedFlags(sipRawConfig),
                csrutilOutput: sipEnabled ? "System Integrity Protection status: enabled." : "disabled",
                source: "test"
            ),
            ssv: SSVStatus(
                authenticatedRootEnabled: true,
                rootMountedFromSealedSnapshot: true,
                rootMountSource: "/dev/disk3s1s1",
                statusOutput: "Authenticated Root status: enabled"
            ),
            bootSecurity: .fullSecurity,
            bootSecuritySource: "test",
            codeSignature: CodeSignaturePosture(
                isValid: true,
                isHardenedRuntime: true,
                hasGetTaskAllow: false,
                isAdHocSigned: isAdHoc,
                teamIdentifier: teamID,
                signingIdentifier: "com.omniaura.mac-runner",
                binarySHA256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                executablePath: "/usr/local/bin/mac-runner",
                validationError: nil,
                hasDangerousDYLDEntitlements: hasDangerousDYLD,
                signingAuthorityValid: signingAuthorityValid,
                dyldEnvironmentInjected: dyldInjected
            ),
            debuggerAttached: false,
            denyAttachResult: .enforced,
            mdm: MDMPosture(
                isEnrolled: true,
                isADESupervised: true,
                recoveryLockEnabled: true,
                enrollmentOutput: "Enrolled via DEP: Yes\nMDM enrollment: Yes",
                attestationCertificateChainValid: true,
                attestationSubjectCommonName: "Apple Enterprise Attestation",
                attestationLeafSHA256: "deadbeef",
                attestationError: nil
            ),
            secureEnclaveAvailable: true,
            secureEnclaveKeyBacked: seKeyBacked,
            vmLockdownCompliant: true,
            expectedTeamID: teamID
        )
    }

    /// Sends a raw HTTP payload directly over a POSIX TCP socket to `127.0.0.1:<port>`
    /// so tests can craft malformed headers, Origin/Host spoofing, and smuggling payloads.
    private func sendRawHTTP(port: UInt16, rawPayload: Data, timeoutSeconds: Int = 5) throws -> (statusCode: Int, rawResponse: String) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }

        var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED)
        }

        if !rawPayload.isEmpty {
            rawPayload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
        }

        var responseData = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            responseData.append(chunk, count: n)
        }

        let responseStr = String(decoding: responseData, as: UTF8.self)
        let firstLine = responseStr.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let code = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
        return (code, responseStr)
    }

    private func ciSafeQuota() -> VMQuota {
        VMQuota(
            vcpus: MacOSVMConstants.minimumVCPUs,
            memoryBytes: MacOSVMConstants.minimumMemoryBytes,
            diskBytes: MacOSVMConstants.minimumDiskBytes
        )
    }

    // MARK: - Pass 1: Sidecar IPC Red-Team Tests

    func testSidecarRejectsBrowserOriginAndCrossSiteHeaders() async throws {
        let server = makeTestSidecar()
        let ready = try await server.start()
        defer { Task { await server.stop() } }

        // Browser CSRF with Origin header must be rejected even with valid Bearer token
        let withOrigin = Data("""
        GET /v1/health HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Origin: https://attacker.example\r
        Authorization: Bearer \(strongToken)\r
        \r\n
        """.utf8)
        let originRes = try sendRawHTTP(port: ready.port, rawPayload: withOrigin)
        XCTAssertEqual(originRes.statusCode, 403)
        XCTAssertTrue(originRes.rawResponse.contains("origin_not_allowed"))

        // Browser cross-site Fetch metadata header must be rejected
        let withCrossSite = Data("""
        GET /v1/health HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Sec-Fetch-Site: cross-site\r
        Authorization: Bearer \(strongToken)\r
        \r\n
        """.utf8)
        let crossSiteRes = try sendRawHTTP(port: ready.port, rawPayload: withCrossSite)
        XCTAssertEqual(crossSiteRes.statusCode, 403)
        XCTAssertTrue(crossSiteRes.rawResponse.contains("cross_site_forbidden"))

        // Legitimate loopback client with no Origin succeeds (ditto-app Node/Electron fetch compat)
        let valid = Data("""
        GET /v1/health HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        \r\n
        """.utf8)
        let okRes = try sendRawHTTP(port: ready.port, rawPayload: valid)
        XCTAssertEqual(okRes.statusCode, 200)
        XCTAssertTrue(okRes.rawResponse.contains("X-Frame-Options: DENY"))

        await server.stop()
    }

    func testSidecarRejectsDNSRebindingHostHeaders() async throws {
        let server = makeTestSidecar()
        let ready = try await server.start()
        defer { Task { await server.stop() } }

        let badHosts = [
            "evil.attacker.com:\(ready.port)",
            "127.0.0.1.evil.com:\(ready.port)",
            "127.0.0.1:\(ready.port == 65535 ? 1 : ready.port + 1)",
            "localhost.evil:\(ready.port)",
            "0.0.0.0:\(ready.port)"
        ]

        for badHost in badHosts {
            let req = Data("""
            GET /v1/health HTTP/1.1\r
            Host: \(badHost)\r
            Authorization: Bearer \(strongToken)\r
            \r\n
            """.utf8)
            let res = try sendRawHTTP(port: ready.port, rawPayload: req)
            XCTAssertEqual(res.statusCode, 403, "Expected 403 for DNS-rebound Host '\(badHost)'")
        }

        // Missing Host header -> 400
        let missingHost = Data("""
        GET /v1/health HTTP/1.1\r
        Authorization: Bearer \(strongToken)\r
        \r\n
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: missingHost).statusCode, 400)

        // localhost:<port> is allowed
        let localhostReq = Data("""
        GET /v1/health HTTP/1.1\r
        Host: localhost:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        \r\n
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: localhostReq).statusCode, 200)

        await server.stop()
    }

    func testSidecarEnforcesJSONContentTypeOnPOST() async throws {
        let server = makeTestSidecar()
        let ready = try await server.start()
        defer { Task { await server.stop() } }

        let body = #"{"challenge":"nonce-123"}"#

        // Simple-POST browser CSRF Content-Types must be rejected with 415
        for badCT in ["text/plain", "application/x-www-form-urlencoded", "multipart/form-data; boundary=abc"] {
            let req = Data("""
            POST /v1/attest HTTP/1.1\r
            Host: 127.0.0.1:\(ready.port)\r
            Authorization: Bearer \(strongToken)\r
            Content-Type: \(badCT)\r
            Content-Length: \(body.utf8.count)\r
            \r\n\(body)
            """.utf8)
            let res = try sendRawHTTP(port: ready.port, rawPayload: req)
            XCTAssertEqual(res.statusCode, 415, "Expected 415 for Content-Type '\(badCT)'")
        }

        // Non-empty POST body without Content-Type -> 415
        let noCT = Data("""
        POST /v1/attest HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        Content-Length: \(body.utf8.count)\r
        \r\n\(body)
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: noCT).statusCode, 415)

        // Valid application/json; charset=utf-8 succeeds
        let validJSON = Data("""
        POST /v1/attest HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        Content-Type: application/json; charset=utf-8\r
        Content-Length: \(body.utf8.count)\r
        \r\n\(body)
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: validJSON).statusCode, 200)

        // Empty-body POST /v1/pause without Content-Type remains compatible with Node/Electron fetch
        let emptyPause = Data("""
        POST /v1/pause HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        Content-Length: 0\r
        \r\n
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: emptyPause).statusCode, 200)

        await server.stop()
    }

    func testSidecarRejectsHTTPSmugglingAndOversizedPayloads() async throws {
        let server = makeTestSidecar()
        let ready = try await server.start()
        defer { Task { await server.stop() } }

        // 1. Transfer-Encoding: chunked rejected (400)
        let chunked = Data("""
        POST /v1/attest HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        Content-Type: application/json\r
        Transfer-Encoding: chunked\r
        \r\n0\r\n\r\n
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: chunked).statusCode, 400)

        // 2. Duplicate Content-Length rejected (400)
        let dupCL = Data("""
        POST /v1/attest HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        Content-Type: application/json\r
        Content-Length: 2\r
        Content-Length: 2\r
        \r\n{}
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: dupCL).statusCode, 400)

        // 3. Smuggled extra bytes past Content-Length rejected (400)
        let smuggled = Data("""
        POST /v1/pause HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        Content-Length: 0\r
        \r\nGET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:\(ready.port)\r\n\r\n
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: smuggled).statusCode, 400)

        // 4. Bare LF line smuggling rejected (400)
        let bareLF = Data("GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:\(ready.port)\nX-Injected: 1\r\nAuthorization: Bearer \(strongToken)\r\n\r\n".utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: bareLF).statusCode, 400)

        // 5. Oversized headers (>16 KB) rejected (413)
        let bigHeader = String(repeating: "A", count: 17 * 1024)
        let oversizedHeaders = Data("GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:\(ready.port)\r\nX-Pad: \(bigHeader)\r\n\r\n".utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: oversizedHeaders).statusCode, 413)

        // 6. Oversized Content-Length (>64 KB) rejected (413)
        let oversizedBody = Data("""
        POST /v1/attest HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        Content-Type: application/json\r
        Content-Length: 100000\r
        \r\n
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: oversizedBody).statusCode, 413)

        // 7. Path traversal rejected (400)
        let traversal = Data("""
        GET /v1/../v1/health HTTP/1.1\r
        Host: 127.0.0.1:\(ready.port)\r
        Authorization: Bearer \(strongToken)\r
        \r\n
        """.utf8)
        XCTAssertEqual(try sendRawHTTP(port: ready.port, rawPayload: traversal).statusCode, 400)

        await server.stop()
    }

    func testSidecarTokenEntropyConstantTimeAndPIDReuseHardening() async {
        // Short token (<32 chars) rejected
        let shortServer = makeTestSidecar(token: "short-token-123")
        do {
            _ = try await shortServer.start()
            XCTFail("Expected weakToken error for short SIDECAR_TOKEN")
        } catch let err as SidecarServerError {
            guard case .weakToken = err else { return XCTFail("Unexpected error: \(err)") }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Low-entropy repeated token rejected
        let lowEntropy = String(repeating: "a", count: 64)
        XCTAssertNotNil(SidecarAuth.validateToken(lowEntropy))

        // Control/newline characters in token rejected
        XCTAssertNotNil(SidecarAuth.validateToken(strongToken + "\r\n"))

        // Embedded CR/LF in Authorization header rejected
        XCTAssertFalse(SidecarAuth.verifyBearerHeader("Bearer \(strongToken)\r\n", expectedToken: strongToken))
        XCTAssertTrue(SidecarAuth.verifyBearerHeader("Bearer \(strongToken)", expectedToken: strongToken))
        XCTAssertFalse(SidecarAuth.constantTimeEqual("short", strongToken))

        // PID-reuse identity check: real current PID matches its own start time,
        // while a forged/shifted start time (simulating OS PID recycling) returns false.
        let liveIdentity = SidecarWatchdog.captureProcessIdentity(getpid())
        XCTAssertNotNil(liveIdentity)
        if let id = liveIdentity {
            XCTAssertTrue(SidecarWatchdog.isSameProcessAlive(id))
            let recycled = SidecarWatchdog.ProcessIdentity(
                pid: id.pid,
                startTimeSec: id.startTimeSec - 10,
                startTimeUsec: id.startTimeUsec
            )
            XCTAssertFalse(SidecarWatchdog.isSameProcessAlive(recycled))
        }
    }

    func testSidecarConnectionLimitBlocksFloodWithoutStalling() async throws {
        let server = makeTestSidecar()
        let ready = try await server.start()
        defer { Task { await server.stop() } }

        // Open maxConcurrentConnections idle sockets (Slowloris flood)
        var idleFDs: [Int32] = []
        defer {
            for fd in idleFDs { Darwin.close(fd) }
        }

        for _ in 0..<SidecarServer.maxConcurrentConnections {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = ready.port.bigEndian
            addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 {
                idleFDs.append(fd)
            } else {
                Darwin.close(fd)
            }
        }

        // Wait briefly for accept loop to admit the idle sockets
        try await Task.sleep(for: .milliseconds(150))

        // The 33rd concurrent connection must immediately receive 503 too_many_connections
        let overflowReq = Data("GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:\(ready.port)\r\nAuthorization: Bearer \(strongToken)\r\n\r\n".utf8)
        let overflowRes = try sendRawHTTP(port: ready.port, rawPayload: overflowReq, timeoutSeconds: 2)
        XCTAssertEqual(overflowRes.statusCode, 503)
        XCTAssertTrue(overflowRes.rawResponse.contains("too_many_connections"))

        // Close idle sockets so server recovers immediately
        for fd in idleFDs { Darwin.close(fd) }
        idleFDs.removeAll()
        try await Task.sleep(for: .milliseconds(150))

        let recoveredRes = try sendRawHTTP(port: ready.port, rawPayload: overflowReq, timeoutSeconds: 2)
        XCTAssertEqual(recoveredRes.statusCode, 200)

        await server.stop()
    }

    // MARK: - Pass 2: Host Integrity, Env Scrubbing, X.509 & Cryptography Tests

    func testProcessExecutorScrubsDangerousEnvAndRunToolEnforcesTimeout() {
        let hostileEnv = [
            "PATH": "/tmp/evil:/usr/bin",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
            "DYLD_FRAMEWORK_PATH": "/tmp/evil",
            "LD_PRELOAD": "/tmp/evil.so",
            "SIDECAR_TOKEN": strongToken,
            "BASH_ENV": "/tmp/pwn.sh",
            "IFS": "/",
            "HOME": "/Users/test"
        ]
        let scrubbed = ProcessExecutor.scrubbedEnvironment(from: hostileEnv)
        XCTAssertNil(scrubbed["DYLD_INSERT_LIBRARIES"])
        XCTAssertNil(scrubbed["DYLD_FRAMEWORK_PATH"])
        XCTAssertNil(scrubbed["LD_PRELOAD"])
        XCTAssertNil(scrubbed["SIDECAR_TOKEN"])
        XCTAssertNil(scrubbed["BASH_ENV"])
        XCTAssertNil(scrubbed["IFS"])
        XCTAssertEqual(scrubbed["HOME"], "/Users/test")

        // Relative executable paths must be rejected
        let relRes = HostSecurityVerifier.runTool("csrutil", arguments: ["status"])
        XCTAssertEqual(relRes.exitCode, -1)

        // Minimal PATH has no attacker entries
        XCTAssertEqual(ProcessExecutor.minimalSystemEnvironment["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")

        // Timeout guard kills hung subprocess promptly
        let start = Date()
        let hung = HostSecurityVerifier.runTool("/bin/sleep", arguments: ["10"], timeoutSeconds: 0.3)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(hung.exitCode, -1)
        XCTAssertLessThan(elapsed, 3.0)
        XCTAssertTrue(hung.output.contains("timed out"))
    }

    func testCodeSignaturePostureHardeningAndNoFollowBinaryHash() throws {
        // Ad-hoc signature, untrusted authority, dangerous DYLD entitlements, and live DYLD injection must all fail closed
        let adHoc = Self.makeHealthyPosture(isAdHoc: true)
        XCTAssertFalse(adHoc.tier2Eligible)
        XCTAssertTrue(adHoc.blockingReasons.contains("code-signature-ad-hoc-not-allowed"))

        let untrustedAuth = Self.makeHealthyPosture(signingAuthorityValid: false)
        XCTAssertFalse(untrustedAuth.tier2Eligible)
        XCTAssertTrue(untrustedAuth.blockingReasons.contains("code-signature-authority-untrusted"))

        let dyldEnt = Self.makeHealthyPosture(hasDangerousDYLD: true)
        XCTAssertFalse(dyldEnt.tier2Eligible)
        XCTAssertTrue(dyldEnt.blockingReasons.contains("dangerous-dyld-entitlement-present"))

        let dyldEnv = Self.makeHealthyPosture(dyldInjected: true)
        XCTAssertFalse(dyldEnv.tier2Eligible)
        XCTAssertTrue(dyldEnv.blockingReasons.contains("dyld-environment-injection-detected"))

        XCTAssertTrue(HostSecurityVerifier.hasInjectedDYLDEnvironment(["DYLD_INSERT_LIBRARIES": "/tmp/a.dylib"]))
        XCTAssertFalse(HostSecurityVerifier.hasInjectedDYLDEnvironment(["PATH": "/usr/bin"]))

        // sha256OfFile must refuse symlinks (O_NOFOLLOW)
        let realFile = tempDir.appendingPathComponent("real-binary")
        try Data("mach-o-payload".utf8).write(to: realFile)
        let symlink = tempDir.appendingPathComponent("swapped-symlink")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFile)

        XCTAssertNotNil(HostSecurityVerifier.sha256OfFile(atPath: realFile.path))
        XCTAssertNil(HostSecurityVerifier.sha256OfFile(atPath: symlink.path), "sha256OfFile must refuse symlinks via O_NOFOLLOW")
    }

    func testManagedDeviceAttestationX509ExpirySelfSignedAndRealCAChain() throws {
        // Build a real Root CA (CA:TRUE) and CA-signed Leaf cert via /usr/bin/openssl
        let caKey = tempDir.appendingPathComponent("root-ca.key")
        let caCert = tempDir.appendingPathComponent("root-ca.pem")
        let leafKey = tempDir.appendingPathComponent("leaf.key")
        let leafCSR = tempDir.appendingPathComponent("leaf.csr")
        let leafCert = tempDir.appendingPathComponent("leaf.pem")
        let leafExt = tempDir.appendingPathComponent("leaf.ext")

        try "basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nsubjectAltName=DNS:device-C02REAL9999.local\n"
            .write(to: leafExt, atomically: true, encoding: .utf8)

        let caRes = HostSecurityVerifier.runTool("/usr/bin/openssl", arguments: [
            "req", "-x509", "-newkey", "ec",
            "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-pkeyopt", "ec_param_enc:named_curve",
            "-keyout", caKey.path, "-out", caCert.path,
            "-days", "30", "-nodes", "-sha256",
            "-subj", "/CN=Ditto Test MDM Root CA",
            "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign"
        ], timeoutSeconds: 10)
        XCTAssertEqual(caRes.exitCode, 0, caRes.output)

        let csrRes = HostSecurityVerifier.runTool("/usr/bin/openssl", arguments: [
            "req", "-new", "-newkey", "ec",
            "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-pkeyopt", "ec_param_enc:named_curve",
            "-keyout", leafKey.path, "-out", leafCSR.path, "-nodes",
            "-subj", "/CN=mac-runner-C02REAL9999"
        ], timeoutSeconds: 10)
        XCTAssertEqual(csrRes.exitCode, 0, csrRes.output)

        let signRes = HostSecurityVerifier.runTool("/usr/bin/openssl", arguments: [
            "x509", "-req", "-in", leafCSR.path,
            "-CA", caCert.path, "-CAkey", caKey.path, "-CAcreateserial",
            "-out", leafCert.path, "-days", "7", "-sha256",
            "-extfile", leafExt.path
        ], timeoutSeconds: 10)
        XCTAssertEqual(signRes.exitCode, 0, signRes.output)

        let caData = try Data(contentsOf: caCert)
        let leafData = try Data(contentsOf: leafCert)

        // 1. Strict production mode ACCEPTS real Root CA -> Leaf chain with matching hardware ID
        let validStrict = ManagedDeviceAttestationVerifier.verifyCertificateChain(
            leafAndIntermediatesData: leafData,
            pinnedRootsData: caData,
            expectedHardwareIdentifier: "C02REAL9999",
            strictProductionMode: true
        )
        XCTAssertTrue(validStrict.isValid, validStrict.errorMessage ?? "")
        XCTAssertEqual(validStrict.chainLength, 2)

        // 2. Strict production mode REJECTS self-signed leaf == root
        let selfSignedRejected = ManagedDeviceAttestationVerifier.verifyCertificateChain(
            leafAndIntermediatesData: caData,
            pinnedRootsData: caData,
            strictProductionMode: true
        )
        XCTAssertFalse(selfSignedRejected.isValid)

        // 3. Strict production mode REJECTS missing pinned roots
        let noRootsRejected = ManagedDeviceAttestationVerifier.verifyCertificateChain(
            leafAndIntermediatesData: leafData,
            pinnedRootsData: nil,
            strictProductionMode: true
        )
        XCTAssertFalse(noRootsRejected.isValid)

        // 4. Expired certificate (evaluation date +60 days) MUST fail
        let expiredRes = ManagedDeviceAttestationVerifier.verifyCertificateChain(
            leafAndIntermediatesData: leafData,
            pinnedRootsData: caData,
            expectedHardwareIdentifier: "C02REAL9999",
            evaluationDate: Date().addingTimeInterval(60 * 86_400),
            strictProductionMode: true
        )
        XCTAssertFalse(expiredRes.isValid)

        // 5. Not-yet-valid certificate (evaluation date -60 days) MUST fail
        let futureRes = ManagedDeviceAttestationVerifier.verifyCertificateChain(
            leafAndIntermediatesData: leafData,
            pinnedRootsData: caData,
            expectedHardwareIdentifier: "C02REAL9999",
            evaluationDate: Date().addingTimeInterval(-60 * 86_400),
            strictProductionMode: true
        )
        XCTAssertFalse(futureRes.isValid)
    }

    func testAttestationAndLeaseReceiptDomainSeparationAndKeyPermissions() throws {
        let attestDir = tempDir.appendingPathComponent("attest-sec", isDirectory: true)
        let service = HardwareAttestationService(storageDirectory: attestDir, forceSoftwareFallback: true)
        let caps = HardwareProbeService.collectCapabilities()
        let report = try service.attest(capabilities: caps, challengeNonce: "fresh-nonce-1")

        // Verify directory is 0o700 and identity-key.json is 0o600
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: attestDir.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let keyAttrs = try FileManager.default.attributesOfItem(atPath: service.keyFileURL.path)
        XCTAssertEqual((keyAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // Mismatched publicKeyPEM vs publicKeyBase64 must fail AttestationReport verification
        let otherKey = P256.Signing.PrivateKey()
        var pemSpoofed = report
        pemSpoofed.publicKeyPEM = otherKey.publicKey.pemRepresentation
        XCTAssertFalse(HardwareAttestationService.verify(pemSpoofed, expectedChallenge: "fresh-nonce-1"))

        // Empty expected challenge must fail Tier2AttestationVerifier
        let emptyChallengeVerdict = Tier2AttestationVerifier.verify(
            report,
            policy: .tier2Confidential,
            expectedChallenge: ""
        )
        XCTAssertFalse(emptyChallengeVerdict.isValid)
        XCTAssertTrue(emptyChallengeVerdict.failureReasons.contains("empty-expected-challenge"))

        // Domain separation: signing raw LeaseReceipt JSON (without domain prefix) MUST fail LeaseReceipt.verify
        let leasePayload = LeaseReceiptPayload(
            nodeId: try service.nodeID(),
            leaseId: UUID(),
            tenantId: "tenant-x",
            workloadType: "compute",
            vmId: UUID(),
            status: .active,
            admittedAt: Date(),
            expiresAt: Date().addingTimeInterval(3600),
            keyBacking: .softwareFallback,
            securityTier: .tier2Confidential,
            devOverride: false,
            issuedAt: Date()
        )
        let rawSig = try service.sign(data: try leasePayload.canonicalJSONData())
        let undomainSeparated = LeaseReceipt(
            payload: leasePayload,
            publicKeyBase64: try service.publicKeyBase64(),
            signatureAlgorithm: AttestationReport.defaultSignatureAlgorithm,
            signatureBase64: rawSig
        )
        XCTAssertFalse(LeaseReceipt.verify(undomainSeparated), "LeaseReceipt MUST require domain-separated signature")

        // Properly domain-separated signature verifies cleanly
        let domainSig = try service.sign(data: try leasePayload.domainSeparatedSigningData())
        let validReceipt = LeaseReceipt(
            payload: leasePayload,
            publicKeyBase64: try service.publicKeyBase64(),
            signatureAlgorithm: AttestationReport.defaultSignatureAlgorithm,
            signatureBase64: domainSig
        )
        XCTAssertTrue(LeaseReceipt.verify(validReceipt))
    }

    func testConfidentialSessionDeterministicNoncesAndBootstrapShellInjectionDefense() throws {
        let leaseID = UUID()
        let guest = ConfidentialGuestSession(leaseID: leaseID)
        let tenant = try ConfidentialTenantSession(guestHandshake: guest.makeHandshake())
        try guest.completeHandshake(with: tenant.tenantHandshake)

        // Identical plaintexts produce distinct deterministic nonces & distinct ciphertexts
        let msg = Data("identical-secret-payload".utf8)
        let env1 = try tenant.seal(msg)
        let env2 = try tenant.seal(msg)
        XCTAssertNotEqual(env1.sealedPayloadBase64, env2.sealedPayloadBase64)
        XCTAssertEqual(try guest.open(env1), msg)
        XCTAssertEqual(try guest.open(env2), msg)

        // Nonce substitution attack (swapping nonce from seq 3 with random bytes) fails
        var env3 = try tenant.seal(msg)
        var raw3 = Data(base64Encoded: env3.sealedPayloadBase64)!
        raw3[0] ^= 0x01 // Flip a bit in the 12-byte nonce
        env3.sealedPayloadBase64 = raw3.base64EncodedString()
        XCTAssertThrowsError(try guest.open(env3))

        // All-zero Curve25519 public key rejected
        let zeroHandshake = ConfidentialGuestHandshake(
            schemaVersion: 1,
            sessionID: UUID(),
            leaseID: UUID(),
            guestEphemeralPublicKeyBase64: Data(repeating: 0, count: 32).base64EncodedString(),
            createdAt: Date()
        )
        XCTAssertThrowsError(try ConfidentialTenantSession(guestHandshake: zeroHandshake))

        // Shell injection in tenantTunnelEndpoint is stripped/refused in bootstrap script
        let maliciousBootstrap = ConfidentialGuestBootstrap(
            leaseID: leaseID,
            tenantTunnelEndpoint: "relay.example:51820\"; touch /tmp/pwned; #"
        )
        let script = maliciousBootstrap.renderGuestBootstrapScript()
        XCTAssertFalse(script.contains("touch /tmp/pwned"))
        XCTAssertFalse(script.contains("-passphrase \"$EPHEMERAL_KEY\""))
        XCTAssertTrue(script.contains("-stdinpassphrase"))

        guest.closeAndZeroize()
        tenant.closeAndZeroize()
    }

    // MARK: - Pass 3: pf Rule Injection, Symlink Escape & Tier 2 Device Lockdown Tests

    func testPacketFilterRejectsInjectionAndBlocksHostSelfAndDNSLeaks() throws {
        // Malicious interface names (pf keywords, shell/newline injection, loopback)
        let badInterfaces = [
            "utun0\npass all",
            "utun0; id",
            "lo0",
            "any",
            "pass",
            "self",
            "UTUN0",
            "utun0.1",
            "a1"
        ]
        for badIf in badInterfaces {
            XCTAssertFalse(EgressTunnelConfig.isValidInterfaceName(badIf), "Must reject interface '\(badIf)'")
            XCTAssertThrowsError(try EgressTunnelConfig(interfaceName: badIf).validate())
            var policy = VMNetworkPolicy.isolatedDefault
            policy.guestBridgeInterface = badIf
            XCTAssertThrowsError(try PacketFilterRuleGenerator.generateRules(for: policy))
        }

        // Malicious endpoints (bad ports, leading dash, shell chars)
        let badEndpoints = [
            "relay.example:0",
            "relay.example:99999",
            "-evil.example:51820",
            "relay.example:51820;rm -rf /",
            "1.2.3.4:51820\npass all"
        ]
        for badEp in badEndpoints {
            XCTAssertFalse(EgressTunnelConfig.isValidEndpoint(badEp), "Must reject endpoint '\(badEp)'")
        }

        // Valid IPv6 bracketed endpoint accepted
        XCTAssertTrue(EgressTunnelConfig.isValidEndpoint("[2001:db8::1]:51820"))

        // Malicious pfctl -E token rejected to prevent flag injection into pfctl -X
        XCTAssertNil(NetworkIsolationService.parsePfEnableToken(from: "Token : -f /tmp/evil"))
        XCTAssertNil(NetworkIsolationService.parsePfEnableToken(from: "Token : 123; id"))
        XCTAssertEqual(NetworkIsolationService.parsePfEnableToken(from: "Token : 1234567890"), "1234567890")

        // Generated rules block (self), IPv4-mapped IPv6, unspecified, and DNS leaks in egress-tunnel mode
        let tunnel = EgressTunnelConfig(interfaceName: "utun4", endpoint: "relay.example:51820", dnsServers: ["1.1.1.1"])
        let rules = try PacketFilterRuleGenerator.generateRules(for: VMNetworkPolicy(mode: .egressTunnel, egressTunnel: tunnel))
        XCTAssertTrue(rules.contains("block drop in quick on bridge100 from any to (self)"))
        XCTAssertTrue(rules.contains("::ffff:0:0/96"))
        XCTAssertTrue(rules.contains("0.0.0.0/8"))
        XCTAssertTrue(rules.contains("fe80::/10"))
        XCTAssertTrue(rules.contains("fc00::/7"))
        XCTAssertTrue(rules.contains("ff00::/8"))
        XCTAssertTrue(rules.contains("table <mac_runner_tunnel_dns> const { 1.1.1.1 }"))
        XCTAssertTrue(rules.contains("to !<mac_runner_tunnel_dns> port 53"))
        XCTAssertTrue(rules.contains("to !<mac_runner_tunnel_dns> port 853"))
    }

    func testAPFSCloneManagerBlocksSymlinkEscapeAndEnforcesPrivatePermissions() throws {
        let vmRoot = tempDir.appendingPathComponent("vms-sec", isDirectory: true)
        let cloneMgr = APFSCloneManager(rootDirectory: vmRoot)

        // 1. Symlinked baseImagePath must be rejected
        let symlinkBase = tempDir.appendingPathComponent("symlink-base.img")
        try FileManager.default.createSymbolicLink(at: symlinkBase, withDestinationURL: baseImageURL)
        XCTAssertThrowsError(try cloneMgr.createEphemeralSnapshot(vmID: UUID(), baseImageURL: symlinkBase))

        // 2. Traversal VM name / baseImagePath rejected by VMProfile.validate
        var badNameProfile = VMProfile(name: "..", baseImagePath: baseImageURL.path, quota: ciSafeQuota())
        XCTAssertThrowsError(try badNameProfile.validate())
        badNameProfile.name = "valid-vm"
        badNameProfile.baseImagePath = "/tmp/../etc/passwd"
        XCTAssertThrowsError(try badNameProfile.validate())

        // 3. Valid snapshot gets 0o700 workspace dir and 0o600 disk + auxiliary.img
        let vmID = UUID()
        let snap = try cloneMgr.createEphemeralSnapshot(
            vmID: vmID,
            baseImageURL: baseImageURL,
            auxiliaryStorageTemplateURL: auxTemplateURL
        )
        let wsPerms = (try FileManager.default.attributesOfItem(atPath: snap.workspaceDirectory.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(wsPerms, 0o700)
        let diskPerms = (try FileManager.default.attributesOfItem(atPath: snap.diskImageURL.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(diskPerms, 0o600)
        if let auxURL = snap.auxiliaryStorageURL {
            let auxPerms = (try FileManager.default.attributesOfItem(atPath: auxURL.path)[.posixPermissions] as? NSNumber)?.intValue
            XCTAssertEqual(auxPerms, 0o600)
        }

        // 4. Plant a symlink inside workspace pointing to a victim file outside vmRoot,
        //    plus hidden machine-id temp file inside workspace.
        let outsideVictim = tempDir.appendingPathComponent("outside-victim.txt")
        let victimContent = Data("DO-NOT-OVERWRITE-VICTIM-SECRET".utf8)
        try victimContent.write(to: outsideVictim)

        let plantedLink = snap.workspaceDirectory.appendingPathComponent("evil-escape.img")
        try FileManager.default.createSymbolicLink(at: plantedLink, withDestinationURL: outsideVictim)

        let hiddenMachineID = snap.workspaceDirectory.appendingPathComponent(".machine-id.tmp")
        try Data("machine-id-secret".utf8).write(to: hiddenMachineID)

        try cloneMgr.wipeEphemeralWorkspace(for: vmID, secureWipe: true)

        // Workspace and all its files (including auxiliary.img and hidden temp) are gone,
        // while outside victim file is 100% untouched!
        XCTAssertFalse(FileManager.default.fileExists(atPath: snap.workspaceDirectory.path))
        XCTAssertEqual(try Data(contentsOf: outsideVictim), victimContent)

        // 5. Direct secureWipe on a symlinked workspace directory pointing outside vmRoot
        //    must unlink only the symlink and leave the outside victim directory intact.
        let outsideDir = tempDir.appendingPathComponent("outside-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideFile = outsideDir.appendingPathComponent("keep.txt")
        try victimContent.write(to: outsideFile)

        let escapedWorkspace = vmRoot.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: escapedWorkspace, withDestinationURL: outsideDir)
        try cloneMgr.wipeWorkspaceDirectory(escapedWorkspace, secureWipe: true)

        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))
        XCTAssertEqual(try Data(contentsOf: outsideFile), victimContent)
    }

    func testTier2DeviceLockdownPlanDisablesAllHostInspectionSurfaces() {
        let tier2Profile = VMProfile(
            name: "tier2-locked",
            baseImagePath: baseImageURL.path,
            quota: ciSafeQuota(),
            securityPolicy: .tier2Confidential
        )
        let plan = VMDeviceLockdownPlan.plan(for: tier2Profile)
        XCTAssertTrue(plan.isTier2LockedDown)
        XCTAssertFalse(plan.attachesHostDirectorySharing)
        XCTAssertFalse(plan.attachesClipboardConsole)
        XCTAssertFalse(plan.attachesSerialConsole)
        XCTAssertFalse(plan.attachesGraphicsFramebuffer)
        XCTAssertFalse(plan.attachesHIDInput)
        XCTAssertFalse(plan.attachesAudioOrCamera)
        XCTAssertFalse(plan.attachesUSBControllers)
        XCTAssertFalse(plan.attachesMemoryBalloon)
    }

    // MARK: - Pass 4 & 5: Concurrency Races, Anti-Tamper Mid-Boot & Config Abuse Tests

    func testConcurrentLeaseRequestsCannotRacePastTwoVMSlotCap() async throws {
        let vmRoot = tempDir.appendingPathComponent("vms-race", isDirectory: true)
        let slowDriver = DelayedBootVMDriver(bootDelayMilliseconds: 80)
        let vmManager = MacOSVMManager(
            driver: slowDriver,
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let attest = HardwareAttestationService(
            storageDirectory: tempDir.appendingPathComponent("attest-race"),
            forceSoftwareFallback: true
        )
        let leaseManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attest,
            securityTier: .tier1Standard
        )

        let quota = ciSafeQuota()
        let imgPath = baseImageURL.path

        // Fire 8 concurrent lease requests simultaneously across await suspension points
        let results: [(ComputeLease, LeaseReceipt)] = try await withThrowingTaskGroup(of: (ComputeLease, LeaseReceipt).self) { group in
            for i in 0..<8 {
                group.addTask {
                    let profile = VMProfile(
                        name: "race-vm-\(i)",
                        baseImagePath: imgPath,
                        quota: quota,
                        securityPolicy: .strictMultiTenant
                    )
                    let req = ComputeLeaseRequest(tenantID: "tenant-\(i)", vmProfile: profile)
                    return try await leaseManager.requestLease(req)
                }
            }
            var collected: [(ComputeLease, LeaseReceipt)] = []
            for try await res in group {
                collected.append(res)
            }
            return collected
        }

        let admitted = results.filter { $0.0.status == .active }
        let rejected = results.filter { $0.0.status == .rejected }
        XCTAssertEqual(admitted.count, 2, "At most 2 concurrent leases may be admitted on Apple Silicon")
        XCTAssertEqual(rejected.count, 6)
        for (lease, receipt) in rejected {
            XCTAssertTrue(lease.rejectionReasons.contains(.noAvailableVMSlots), "Expected noAvailableVMSlots, got \(lease.rejectionReasons)")
            XCTAssertTrue(LeaseReceipt.verify(receipt))
        }
        let activeSlots = await vmManager.activeSlotCount()
        XCTAssertEqual(activeSlots, 2)
    }

    func testCrossProcessRegistryLockEnforcesTwoVMCap() async throws {
        let vmRoot = tempDir.appendingPathComponent("vms-xproc", isDirectory: true)
        let registryURL = vmRoot.appendingPathComponent("registry.json")

        let managerA = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            registryURL: registryURL,
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let managerB = MacOSVMManager(
            driver: InMemoryVMDriver(),
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            registryURL: registryURL,
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )

        let vm1 = try await managerA.createVM(profile: VMProfile(name: "proc-a-1", baseImagePath: baseImageURL.path, quota: ciSafeQuota()))
        let vm2 = try await managerA.createVM(profile: VMProfile(name: "proc-a-2", baseImagePath: baseImageURL.path, quota: ciSafeQuota()))
        let vm3 = try await managerB.createVM(profile: VMProfile(name: "proc-b-3", baseImagePath: baseImageURL.path, quota: ciSafeQuota()))

        _ = try await managerA.startVM(namedOrID: vm1.id.uuidString)
        _ = try await managerA.startVM(namedOrID: vm2.id.uuidString)

        // Separate process managerB with stale in-memory map MUST still hit cross-process locked slot cap
        do {
            _ = try await managerB.startVM(namedOrID: vm3.id.uuidString)
            XCTFail("Expected cross-process slotLimitReached")
        } catch let error as MacOSVMError {
            XCTAssertEqual(error, .slotLimitReached(active: 2, limit: 2))
        }

        // Verify registry.json has 0o600 permissions
        let regPerms = (try FileManager.default.attributesOfItem(atPath: registryURL.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(regPerms, 0o600)
    }

    func testMidBootDebuggerAttachmentRejectsAndDestroysTier2VM() async throws {
        let vmRoot = tempDir.appendingPathComponent("vms-ptraced", isDirectory: true)
        let mockAntiTamper = MockAntiTamperGuard(debuggerAttached: false)
        let driver = HookedBootVMDriver {
            // Simulate attacker attaching a debugger right while the VM is booting!
            mockAntiTamper.setDebuggerAttached(true)
        }
        let vmManager = MacOSVMManager(
            driver: driver,
            cloneManager: APFSCloneManager(rootDirectory: vmRoot),
            applyNetworkRulesDryRun: true,
            hostPhysicalCPUs: 16,
            hostMemoryBytes: 64 * 1_073_741_824
        )
        let attest = HardwareAttestationService(
            storageDirectory: tempDir.appendingPathComponent("attest-ptraced"),
            forceSoftwareFallback: true
        )
        let leaseManager = LeaseManager(
            vmManager: vmManager,
            attestationService: attest,
            securityTier: .tier2Confidential,
            antiTamper: mockAntiTamper,
            postureProvider: { Self.makeHealthyPosture() }
        )

        let profile = VMProfile(
            name: "tier2-boot-race",
            baseImagePath: baseImageURL.path,
            quota: ciSafeQuota(),
            securityPolicy: .tier2Confidential
        )
        let (lease, receipt) = try await leaseManager.requestLease(
            ComputeLeaseRequest(tenantID: "tenant-c", vmProfile: profile)
        )
        XCTAssertEqual(lease.status, .rejected)
        XCTAssertTrue(lease.rejectionReasons.contains(.antiTamperDebuggerDetected))
        XCTAssertTrue(LeaseReceipt.verify(receipt))
        let remainingVMs = await vmManager.listVMs()
        XCTAssertTrue(remainingVMs.isEmpty, "Provisionally booted VM must be destroyed when mid-boot P_TRACED triggers")
    }

    func testDeclarativeConfigRunnerInstallerUserIsolationAndLogsHardening() throws {
        // 1. YAML anchor / billion-laughs bomb rejected
        let yamlBomb = """
        version: 1
        runners:
          - &a
            name: r1
            repo: org/repo
          - *a
        """
        XCTAssertThrowsError(try DeclarativeConfig.parse(yamlBomb))

        // 2. Invalid expected_team_id rejected
        let badTeamYAML = """
        version: 1
        expected_team_id: "ABCD; rm -rf /"
        runners: []
        """
        XCTAssertThrowsError(try DeclarativeConfig.parse(badTeamYAML))

        // 3. Runner name traversal and malicious labels rejected
        let badRunnerYAML = """
        version: 1
        runners:
          - name: ".."
            repo: org/repo
        """
        XCTAssertThrowsError(try DeclarativeConfig.parse(badRunnerYAML).desiredRunners())

        let badLabelYAML = """
        version: 1
        runners:
          - name: safe-runner
            repo: org/repo
            labels: ["macos", "$(touch /tmp/pwn)"]
        """
        XCTAssertThrowsError(try DeclarativeConfig.parse(badLabelYAML).desiredRunners())

        // 4. RunnerInstaller.configureRunnerCommand single-quotes all arguments safely
        let cmd = RunnerInstaller.configureRunnerCommand(
            directory: "/tmp/runner",
            target: RunnerTarget(scope: .repo, identifier: "org/repo"),
            registrationToken: "TOK$(id)'quoted",
            name: "name; touch /tmp/pwn",
            labels: ["a", "$(whoami)"]
        )
        XCTAssertTrue(cmd.contains("'name; touch /tmp/pwn'"))
        XCTAssertTrue(cmd.contains("'a,$(whoami)'"))
        XCTAssertTrue(cmd.contains("'TOK$(id)'\\''quoted'"))

        // 5. UserIsolationService username validation blocks root, traversal, and sudoers injection
        XCTAssertTrue(UserIsolationService.isValidUsername("_macrunner"))
        XCTAssertFalse(UserIsolationService.isValidUsername("root"))
        XCTAssertFalse(UserIsolationService.isValidUsername("../etc"))
        XCTAssertFalse(UserIsolationService.isValidUsername("user\nuser ALL=(ALL) NOPASSWD: ALL"))
        XCTAssertFalse(UserIsolationService.isValidUsername(""))

        // 6. RunnerLogs.openForAppending enforces 0o600 permissions and blocks symlinks (O_NOFOLLOW)
        let logFile = tempDir.appendingPathComponent("private.log")
        let handle = try RunnerLogs.openForAppending(logFile.path)
        try handle.close()
        let logPerms = (try FileManager.default.attributesOfItem(atPath: logFile.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(logPerms, 0o600)

        let logSymlink = tempDir.appendingPathComponent("evil.log")
        try FileManager.default.createSymbolicLink(at: logSymlink, withDestinationURL: logFile)
        XCTAssertThrowsError(try RunnerLogs.openForAppending(logSymlink.path))

        // 7. RunnerDirectory.removeDirectoryWithSudo rejects path traversal
        XCTAssertThrowsError(try RunnerDirectory.removeDirectoryWithSudo(at: "/Users/victim/.mac-runner/../../etc"))
    }
}

// MARK: - Concurrency Test Drivers

private actor DelayedBootVMDriver: MacOSVMDriver {
    nonisolated let driverName = "delayed-boot-test-driver"
    private let bootDelayMilliseconds: Int
    private var running: Set<UUID> = []

    init(bootDelayMilliseconds: Int) {
        self.bootDelayMilliseconds = bootDelayMilliseconds
    }

    nonisolated func checkHostSupport() throws {}

    func startVM(_ instance: VMInstance) async throws {
        try await Task.sleep(for: .milliseconds(bootDelayMilliseconds))
        running.insert(instance.id)
    }

    func stopVM(id: UUID, force: Bool, gracefulTimeout: TimeInterval) async throws {
        running.remove(id)
    }

    func isRunning(id: UUID) async -> Bool {
        running.contains(id)
    }

    func metrics(for id: UUID) async -> VMResourceMetrics? {
        nil
    }
}

private actor HookedBootVMDriver: MacOSVMDriver {
    nonisolated let driverName = "hooked-boot-test-driver"
    private let onStart: @Sendable () -> Void
    private var running: Set<UUID> = []

    init(onStart: @escaping @Sendable () -> Void) {
        self.onStart = onStart
    }

    nonisolated func checkHostSupport() throws {}

    func startVM(_ instance: VMInstance) async throws {
        onStart()
        running.insert(instance.id)
    }

    func stopVM(id: UUID, force: Bool, gracefulTimeout: TimeInterval) async throws {
        running.remove(id)
    }

    func isRunning(id: UUID) async -> Bool {
        running.contains(id)
    }

    func metrics(for id: UUID) async -> VMResourceMetrics? {
        nil
    }
}
