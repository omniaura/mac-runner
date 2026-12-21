import CryptoKit
import Darwin
import Foundation

// MARK: - Constant-Time Auth & Watchdog Helpers

/// Security helpers for the loopback-only `mac-runner sidecar` HTTP daemon.
enum SidecarAuth {
    /// Minimum required byte length for `SIDECAR_TOKEN` (256-bit hex = 64, 192-bit base64 = 32).
    static let minimumTokenLength = 32
    /// Minimum number of distinct UTF-8 byte values required to reject trivial/repeated tokens.
    static let minimumUniqueBytes = 8

    /// Validates that a sidecar bearer token meets minimum length, character, and entropy rules.
    static func validateToken(_ token: String) -> SidecarServerError? {
        if token.isEmpty || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .missingToken
        }
        let bytes = Array(token.utf8)
        for b in bytes {
            if b <= 0x20 || b == 0x7F {
                return .weakToken("SIDECAR_TOKEN must not contain whitespace or control characters")
            }
        }
        if bytes.count < minimumTokenLength {
            return .weakToken("SIDECAR_TOKEN must be at least \(minimumTokenLength) characters")
        }
        if Set(bytes).count < minimumUniqueBytes {
            return .weakToken("SIDECAR_TOKEN has insufficient entropy")
        }
        return nil
    }

    /// Constant-time comparison of two UTF-8 strings across arbitrary (including mismatched)
    /// lengths using a per-call random-keyed HMAC-SHA256 digest and branchless 32-byte XOR fold.
    /// This prevents length-crossover timing leaks on the expected secret length.
    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let key = SymmetricKey(size: .bits256)
        let macA = Array(HMAC<SHA256>.authenticationCode(for: Data(lhs.utf8), using: key))
        let macB = Array(HMAC<SHA256>.authenticationCode(for: Data(rhs.utf8), using: key))
        var diff: UInt8 = 0
        for i in 0..<32 {
            diff |= (macA[i] ^ macB[i])
        }
        return diff == 0
    }

    /// Validates an HTTP `Authorization` header against `expectedToken` using
    /// `Bearer <token>` format (ASCII case-insensitive scheme) and constant-time comparison
    /// without early-exit branching on token mismatches.
    static func verifyBearerHeader(_ headerValue: String?, expectedToken: String) -> Bool {
        guard !expectedToken.isEmpty, let headerValue else {
            return false
        }
        let bytes = Array(headerValue.utf8)
        // Reject any embedded CR, LF, or NUL bytes.
        for b in bytes {
            if b == 0x00 || b == 0x0A || b == 0x0D {
                return false
            }
        }
        // Check ASCII "Bearer " prefix (7 bytes) without locale folding or grapheme counting.
        let expectedPrefix: [UInt8] = [0x62, 0x65, 0x61, 0x72, 0x65, 0x72, 0x20] // "bearer "
        let hasPrefix: Bool
        let provided: String
        if bytes.count >= expectedPrefix.count {
            var prefixDiff: UInt8 = 0
            for i in 0..<expectedPrefix.count {
                let lowered = (bytes[i] >= 0x41 && bytes[i] <= 0x5A) ? (bytes[i] | 0x20) : bytes[i]
                prefixDiff |= (lowered ^ expectedPrefix[i])
            }
            hasPrefix = (prefixDiff == 0)
            provided = String(decoding: bytes[expectedPrefix.count...], as: UTF8.self)
        } else {
            hasPrefix = false
            provided = ""
        }
        let tokenMatch = constantTimeEqual(provided, expectedToken)
        return hasPrefix && tokenMatch
    }
}

/// Parent-process liveness helper for orphan prevention with PID-reuse hardening.
enum SidecarWatchdog {
    struct ProcessIdentity: Sendable, Equatable {
        let pid: pid_t
        let startTimeSec: Int
        let startTimeUsec: Int32
    }

    static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        // EPERM means the process exists but belongs to another user; ESRCH means gone.
        return errno == EPERM
    }

    /// Queries the kernel process start timestamp (`kp_proc.p_starttime`) for `pid`
    /// so we can detect if a parent exited and macOS recycled its PID for another process.
    static func processStartTime(_ pid: pid_t) -> (sec: Int, usec: Int32)? {
        guard pid > 1 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let result = mib.withUnsafeMutableBufferPointer { buf in
            Darwin.sysctl(buf.baseAddress, u_int(buf.count), &info, &size, nil, 0)
        }
        guard result == 0, size >= MemoryLayout<kinfo_proc>.size else {
            return nil
        }
        return (info.kp_proc.p_starttime.tv_sec, info.kp_proc.p_starttime.tv_usec)
    }

    static func captureProcessIdentity(_ pid: pid_t) -> ProcessIdentity? {
        guard let start = processStartTime(pid) else { return nil }
        return ProcessIdentity(pid: pid, startTimeSec: start.sec, startTimeUsec: start.usec)
    }

    static func isSameProcessAlive(_ identity: ProcessIdentity) -> Bool {
        guard isProcessAlive(identity.pid) else { return false }
        guard let currentStart = processStartTime(identity.pid) else {
            // If kernel no longer returns kinfo_proc for this PID, treat it as gone.
            return false
        }
        return currentStart.sec == identity.startTimeSec && currentStart.usec == identity.startTimeUsec
    }
}

// MARK: - Configuration & JSON Contracts

/// Configuration for `SidecarServer`. Always binds strictly to `127.0.0.1`.
struct SidecarConfiguration: Sendable, Equatable {
    static let loopbackHost = "127.0.0.1"

    /// Requested TCP port (`0` asks the kernel for an ephemeral loopback port).
    var port: UInt16
    /// Bearer authentication token. Must come from `SIDECAR_TOKEN` env var only.
    var token: String
    /// Exit cleanly when stdin reaches EOF (e.g., parent Ditto Desktop exits/crashes).
    var exitOnStdinEOF: Bool
    /// Optional parent PID monitored periodically to prevent orphan processes.
    var parentPID: pid_t?
    /// Node operating mode advertised in status/attestation payloads.
    var operatingMode: NodeOperatingMode
    /// Reported `mac-runner` version string.
    var version: String
    /// Optional expected Apple Developer Team ID for Tier 2 posture checks.
    var expectedTeamID: String?
    /// Interval between `SIDECAR_PARENT_PID` liveness checks.
    var parentPollIntervalNanoseconds: UInt64

    init(
        port: UInt16 = 0,
        token: String,
        exitOnStdinEOF: Bool = false,
        parentPID: pid_t? = nil,
        operatingMode: NodeOperatingMode = .idleOnly,
        version: String = CLIHandler.version,
        expectedTeamID: String? = nil,
        parentPollIntervalNanoseconds: UInt64 = 500_000_000
    ) {
        self.port = port
        self.token = token
        self.exitOnStdinEOF = exitOnStdinEOF
        self.parentPID = parentPID
        self.operatingMode = operatingMode
        self.version = version
        self.expectedTeamID = expectedTeamID
        self.parentPollIntervalNanoseconds = parentPollIntervalNanoseconds
    }
}

/// Single-line JSON readiness announcement printed to stdout on startup.
struct SidecarReadyPayload: Codable, Sendable, Equatable {
    var status: String
    var host: String
    var port: UInt16
    var pid: Int32
    var version: String
}

/// Response for `GET /v1/health`.
struct SidecarHealthResponse: Codable, Sendable, Equatable {
    var status: String
    var host: String
    var port: UInt16
    var pid: Int32
    var version: String
    var uptimeSeconds: Double
    var paused: Bool
}

/// Battery protection summary included in `GET /v1/status`.
struct SidecarBatteryStatus: Codable, Sendable, Equatable {
    var present: Bool
    var isOnBattery: Bool
    var batteryLevel: Int?
    var pauseOnBatteryEnabled: Bool
    var batteryPauseThreshold: Int
    var lowBatteryPaused: Bool
}

/// Quiet-hours schedule summary included in `GET /v1/status`.
struct SidecarQuietHoursStatus: Codable, Sendable, Equatable {
    var configured: Bool
    var enabled: Bool
    var start: String?
    var end: String?
    var activeNow: Bool
}

/// VM slot summary included in `GET /v1/status` (includes compact `"0/2"` string).
struct SidecarVMSlotStatus: Codable, Sendable, Equatable {
    var activeSlots: Int
    var maxSlots: Int
    var availableSlots: Int
    var totalVMs: Int
    var runningVMNames: [String]
    var summary: String

    init(from slotSummary: VMSlotSummary) {
        self.activeSlots = slotSummary.activeSlots
        self.maxSlots = slotSummary.maxSlots
        self.availableSlots = slotSummary.availableSlots
        self.totalVMs = slotSummary.totalVMs
        self.runningVMNames = slotSummary.runningVMNames
        self.summary = "\(slotSummary.activeSlots)/\(slotSummary.maxSlots)"
    }
}

/// Response for `GET /v1/status`.
struct SidecarStatusResponse: Codable, Sendable, Equatable {
    var schemaVersion: Int
    var timestamp: Date
    var version: String
    var pid: Int32
    var nodeId: String
    var operatingMode: NodeOperatingMode
    var paused: Bool
    var admittingLeases: Bool
    var blockedReasons: [LeaseRejectionReason]
    var battery: SidecarBatteryStatus
    var quietHours: SidecarQuietHoursStatus
    var vmSlots: SidecarVMSlotStatus
    var activeLeases: [ComputeLease]
    var capabilities: HostCapabilities
    var hostSecurityPosture: HostSecurityPosture

    static let currentSchemaVersion = 1
}

/// Request body for `POST /v1/attest`.
struct SidecarAttestRequest: Codable, Sendable, Equatable {
    var challenge: String?
    var challengeNonce: String?
    var tier: String?
    var includeBenchmark: Bool?
    var expectedTeamId: String?
    var operatingMode: NodeOperatingMode?

    var effectiveChallenge: String? {
        challenge ?? challengeNonce
    }
}

/// Response for `POST /v1/pause` and `POST /v1/resume`.
struct SidecarPauseResponse: Codable, Sendable, Equatable {
    var status: String
    var paused: Bool
    var drainedLeaseCount: Int
    var timestamp: Date
}

/// Response for `POST /v1/shutdown`.
struct SidecarShutdownResponse: Codable, Sendable, Equatable {
    var status: String
    var pid: Int32
    var timestamp: Date
}

/// Structured error response returned on `4xx` / `5xx`.
struct SidecarErrorResponse: Codable, Sendable, Equatable {
    var error: String
    var message: String
}

enum SidecarServerError: LocalizedError, Equatable {
    case missingToken
    case weakToken(String)
    case socketCreationFailed(Int32)
    case bindFailed(port: UInt16, errno: Int32)
    case listenFailed(Int32)
    case nonLoopbackBindDetected(String)
    case alreadyRunning

    var errorDescription: String? {
        switch self {
        case .missingToken:
            return "SIDECAR_TOKEN environment variable must be set and non-empty"
        case .weakToken(let reason):
            return reason
        case .socketCreationFailed(let code):
            return "Failed to create loopback socket (errno \(code): \(String(cString: strerror(code))))"
        case .bindFailed(let port, let code):
            return "Failed to bind 127.0.0.1:\(port) (errno \(code): \(String(cString: strerror(code))))"
        case .listenFailed(let code):
            return "Failed to listen on loopback socket (errno \(code): \(String(cString: strerror(code))))"
        case .nonLoopbackBindDetected(let addr):
            return "Refusing to run sidecar bound to non-loopback address \(addr)"
        case .alreadyRunning:
            return "Sidecar server is already running"
        }
    }
}

// MARK: - Minimal HTTP/1.1 Wire Framing

struct SidecarHTTPRequest: Sendable, Equatable {
    var method: String
    var rawTarget: String
    var path: String
    var headers: [String: String]
    var body: Data
}

struct SidecarHTTPResponse: Sendable {
    var statusCode: Int
    var reasonPhrase: String
    var headers: [(String, String)]
    var body: Data

    static func json<T: Encodable>(
        _ value: T,
        statusCode: Int = 200,
        reasonPhrase: String = "OK",
        extraHeaders: [(String, String)] = []
    ) -> SidecarHTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = (try? encoder.encode(value)) ?? Data("{\"error\":\"encoding_failed\"}".utf8)
        return SidecarHTTPResponse(
            statusCode: statusCode,
            reasonPhrase: reasonPhrase,
            headers: extraHeaders,
            body: data
        )
    }

    static func error(
        statusCode: Int,
        reasonPhrase: String,
        code: String,
        message: String,
        extraHeaders: [(String, String)] = []
    ) -> SidecarHTTPResponse {
        json(
            SidecarErrorResponse(error: code, message: message),
            statusCode: statusCode,
            reasonPhrase: reasonPhrase,
            extraHeaders: extraHeaders
        )
    }

    func serialize() -> Data {
        var headerLines = [
            "HTTP/1.1 \(statusCode) \(reasonPhrase)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "X-Content-Type-Options: nosniff",
            "X-Frame-Options: DENY",
            "Content-Security-Policy: default-src 'none'; frame-ancestors 'none'",
            "Connection: close"
        ]
        for (name, value) in headers {
            // Strip any CR/LF characters as defense-in-depth against response header injection.
            let safeName = name.filter { $0 != "\r" && $0 != "\n" }
            let safeValue = value.filter { $0 != "\r" && $0 != "\n" }
            if !safeName.isEmpty {
                headerLines.append("\(safeName): \(safeValue)")
            }
        }
        var data = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(body)
        return data
    }
}

private enum HTTPReadResult {
    case request(SidecarHTTPRequest)
    case empty
    case badRequest(String)
    case payloadTooLarge
    case requestTimeout
}

// MARK: - Sidecar Server

/// Loopback-only (`127.0.0.1`) authenticated HTTP sidecar daemon for Ditto Desktop (`ditto-app`).
///
/// Security invariants:
/// - Binds strictly to `127.0.0.1` via POSIX IPv4 loopback socket (zero external SPM deps).
/// - Requires `Authorization: Bearer <SIDECAR_TOKEN>` verified in constant time on every endpoint.
/// - Token is sourced exclusively from `SIDECAR_TOKEN` env var and never logged.
/// - Cleanly exits on `POST /v1/shutdown`, `SIGINT`/`SIGTERM`, stdin EOF (`SIDECAR_EXIT_ON_STDIN_EOF=1`),
///   or parent exit (`SIDECAR_PARENT_PID`).
actor SidecarServer {
    typealias SettingsProvider = @Sendable () -> AppSettings
    typealias PowerStateProvider = @Sendable () -> PowerState?
    typealias PostureProvider = @Sendable (HardwareAttestationService, String?) -> HostSecurityPosture
    typealias NowProvider = @Sendable () -> Date
    typealias ParentAliveChecker = @Sendable (pid_t) -> Bool

    private static let maxHeaderBytes = 16 * 1024
    private static let maxBodyBytes = 64 * 1024
    private static let maxHeaderCount = 64
    private static let maxChallengeLength = 512
    private static let clientSocketTimeoutSeconds = 5
    private static let maxRequestReadDurationSeconds: Double = 5.0
    static let maxConcurrentConnections = 32

    private static let singleValueSecurityHeaders: Set<String> = [
        "content-length",
        "host",
        "authorization",
        "origin",
        "content-type",
        "sec-fetch-site",
        "transfer-encoding",
        "expect"
    ]

    let configuration: SidecarConfiguration
    private let computeNode: ComputeNode
    private let settingsProvider: SettingsProvider
    private let powerStateProvider: PowerStateProvider
    private let postureProvider: PostureProvider
    private let nowProvider: NowProvider
    private let stdinFD: Int32
    private let parentAliveChecker: ParentAliveChecker
    private let usesCustomParentChecker: Bool

    private var listenFD: Int32 = -1
    private var wakeupReadFD: Int32 = -1
    private var wakeupWriteFD: Int32 = -1
    private var boundPort: UInt16 = 0
    private var startedAt: Date?
    private var isRunning = false
    private var isStopping = false
    private var isManuallyPaused = false
    private var stopContinuations: [CheckedContinuation<Void, Never>] = []
    private var parentWatchdogTask: Task<Void, Never>?
    private var stdinWatchdogClosed = false
    private let connectionLimiter = ConnectionLimiter(maxConcurrent: maxConcurrentConnections)
    private let acceptGroup = DispatchGroup()

    private let acceptQueue = DispatchQueue(
        label: "com.omniaura.mac-runner.sidecar.accept",
        qos: .userInitiated
    )
    private let clientQueue = DispatchQueue(
        label: "com.omniaura.mac-runner.sidecar.clients",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let stdinQueue = DispatchQueue(
        label: "com.omniaura.mac-runner.sidecar.stdin",
        qos: .utility
    )

    init(
        configuration: SidecarConfiguration,
        computeNode: ComputeNode? = nil,
        settingsProvider: @escaping SettingsProvider = {
            (try? ConfigService().loadConfig().settings) ?? .default
        },
        powerStateProvider: @escaping PowerStateProvider = {
            PowerSourceMonitor.readCurrentState()
        },
        postureProvider: @escaping PostureProvider = { attestationService, expectedTeamID in
            HostSecurityVerifier.collectPosture(
                attestationService: attestationService,
                enforceDenyAttach: false,
                vmLockdownCompliant: true,
                expectedTeamID: expectedTeamID
            )
        },
        nowProvider: @escaping NowProvider = Date.init,
        stdinFD: Int32 = STDIN_FILENO,
        parentAliveChecker: ParentAliveChecker? = nil
    ) {
        self.configuration = configuration
        self.computeNode = computeNode ?? ComputeNode(operatingMode: configuration.operatingMode)
        self.settingsProvider = settingsProvider
        self.powerStateProvider = powerStateProvider
        self.postureProvider = postureProvider
        self.nowProvider = nowProvider
        self.stdinFD = stdinFD
        if let parentAliveChecker {
            self.parentAliveChecker = parentAliveChecker
            self.usesCustomParentChecker = true
        } else {
            self.parentAliveChecker = SidecarWatchdog.isProcessAlive
            self.usesCustomParentChecker = false
        }
    }

    var currentPort: UInt16 {
        boundPort
    }

    var running: Bool {
        isRunning
    }

    // MARK: - Lifecycle

    /// Binds strictly to `127.0.0.1` and begins accepting authenticated requests.
    func start() async throws -> SidecarReadyPayload {
        if let tokenError = SidecarAuth.validateToken(configuration.token) {
            throw tokenError
        }
        guard !isRunning else {
            throw SidecarServerError.alreadyRunning
        }

        // Ignore SIGPIPE process-wide so abruptly closed local sockets cannot kill the daemon.
        signal(SIGPIPE, SIG_IGN)

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SidecarServerError.socketCreationFailed(errno)
        }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)

        var reuseAddr: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Strictly bind to IPv4 loopback 127.0.0.1 (INADDR_LOOPBACK).
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = configuration.port.bigEndian
        addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw SidecarServerError.bindFailed(port: configuration.port, errno: code)
        }

        guard Darwin.listen(fd, 64) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw SidecarServerError.listenFailed(code)
        }

        // Verify the kernel actually bound us to 127.0.0.1 and resolve ephemeral port.
        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &boundLen)
            }
        }
        guard nameResult == 0 else {
            let code = errno
            Darwin.close(fd)
            throw SidecarServerError.bindFailed(port: configuration.port, errno: code)
        }

        let boundHostOrderAddr = UInt32(bigEndian: boundAddr.sin_addr.s_addr)
        guard boundHostOrderAddr == INADDR_LOOPBACK else {
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddrCopy = boundAddr.sin_addr
            _ = inet_ntop(AF_INET, &sinAddrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN))
            let bytes = ipBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            let ipStr = String(decoding: bytes, as: UTF8.self)
            Darwin.close(fd)
            throw SidecarServerError.nonLoopbackBindDetected(ipStr)
        }

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw SidecarServerError.socketCreationFailed(code)
        }
        _ = Darwin.fcntl(pipeFDs[0], F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(pipeFDs[1], F_SETFD, FD_CLOEXEC)

        let actualPort = UInt16(bigEndian: boundAddr.sin_port)
        self.listenFD = fd
        self.wakeupReadFD = pipeFDs[0]
        self.wakeupWriteFD = pipeFDs[1]
        self.boundPort = actualPort
        self.startedAt = nowProvider()
        self.isRunning = true
        self.isStopping = false

        startAcceptLoop(listenFD: fd, wakeupReadFD: pipeFDs[0], boundPort: actualPort)
        startWatchdogs()

        return SidecarReadyPayload(
            status: "ready",
            host: SidecarConfiguration.loopbackHost,
            port: actualPort,
            pid: getpid(),
            version: configuration.version
        )
    }

    /// Suspends until `stop()` has been called and the listener has shut down.
    func waitUntilStopped() async {
        guard isRunning else { return }
        await withCheckedContinuation { continuation in
            if !isRunning {
                continuation.resume()
            } else {
                stopContinuations.append(continuation)
            }
        }
    }

    /// Gracefully stops the listener, watchdogs, and unblocks `waitUntilStopped()`.
    func stop() async {
        guard isRunning, !isStopping else {
            if !isRunning {
                resumeStopContinuations()
            }
            return
        }
        isStopping = true

        parentWatchdogTask?.cancel()
        parentWatchdogTask = nil

        if wakeupWriteFD >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wakeupWriteFD, &byte, 1)
            Darwin.close(wakeupWriteFD)
            wakeupWriteFD = -1
        }
        // Wait for the accept loop to exit and close listenFD/wakeupReadFD cleanly
        // (avoids closing a descriptor while another thread is polling on it).
        let group = acceptGroup
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                continuation.resume()
            }
        }
        listenFD = -1
        wakeupReadFD = -1

        isRunning = false
        resumeStopContinuations()
    }

    private func resumeStopContinuations() {
        let pending = stopContinuations
        stopContinuations.removeAll()
        for cont in pending {
            cont.resume()
        }
    }

    // MARK: - Accept Loop & Watchdogs

    private func startAcceptLoop(listenFD: Int32, wakeupReadFD: Int32, boundPort: UInt16) {
        let token = configuration.token
        let limiter = connectionLimiter
        let group = acceptGroup
        group.enter()
        acceptQueue.async { [weak self, clientQueue] in
            defer {
                _ = Darwin.shutdown(listenFD, SHUT_RDWR)
                Darwin.close(listenFD)
                Darwin.close(wakeupReadFD)
                group.leave()
            }
            while true {
                var fds: [pollfd] = [
                    pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                    pollfd(fd: wakeupReadFD, events: Int16(POLLIN), revents: 0)
                ]
                let ready = Darwin.poll(&fds, nfds_t(fds.count), -1)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                // Wakeup pipe signalled shutdown
                if (fds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    break
                }
                if (fds[0].revents & Int16(POLLERR | POLLNVAL | POLLHUP)) != 0 {
                    break
                }
                guard (fds[0].revents & Int16(POLLIN)) != 0 else {
                    continue
                }

                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(listenFD, sockPtr, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    break
                }
                _ = Darwin.fcntl(clientFD, F_SETFD, FD_CLOEXEC)

                // Enforce loopback peer check as defense-in-depth.
                let peerAddr = UInt32(bigEndian: clientAddr.sin_addr.s_addr)
                guard peerAddr == INADDR_LOOPBACK else {
                    Darwin.close(clientFD)
                    continue
                }

                guard let self else {
                    Darwin.close(clientFD)
                    break
                }

                // Cap concurrent connections to prevent FD / thread-pool exhaustion DoS.
                guard limiter.tryAcquire() else {
                    var noSigPipe: Int32 = 1
                    _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                    var tinyTimeout = timeval(tv_sec: 0, tv_usec: 200_000)
                    _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tinyTimeout, socklen_t(MemoryLayout<timeval>.size))
                    let busy = SidecarHTTPResponse.error(
                        statusCode: 503,
                        reasonPhrase: "Service Unavailable",
                        code: "too_many_connections",
                        message: "Too many concurrent connections"
                    )
                    Self.writeAll(busy.serialize(), to: clientFD)
                    Darwin.close(clientFD)
                    continue
                }

                clientQueue.async {
                    Self.serveConnection(
                        clientFD: clientFD,
                        server: self,
                        expectedToken: token,
                        boundPort: boundPort,
                        limiter: limiter
                    )
                }
            }
        }
    }

    private func startWatchdogs() {
        if configuration.exitOnStdinEOF && !stdinWatchdogClosed {
            let fd = stdinFD
            stdinQueue.async { [weak self] in
                var buffer = [UInt8](repeating: 0, count: 256)
                while true {
                    let n = Darwin.read(fd, &buffer, buffer.count)
                    if n > 0 {
                        // Drain any bytes written to stdin; stay alive until EOF.
                        continue
                    }
                    if n < 0 && errno == EINTR {
                        continue
                    }
                    // EOF (n == 0) or unrecoverable error -> cleanly shut down sidecar.
                    Task { [weak self] in
                        await self?.stop()
                    }
                    break
                }
            }
        }

        if let parentPID = configuration.parentPID {
            let checker = parentAliveChecker
            let customChecker = usesCustomParentChecker
            let pollInterval = max(50_000_000, configuration.parentPollIntervalNanoseconds)
            let initialPPID = getppid()
            // Capture the parent process's kernel start timestamp to defend against PID reuse.
            let capturedIdentity = customChecker ? nil : SidecarWatchdog.captureProcessIdentity(parentPID)
            parentWatchdogTask = Task { [weak self] in
                while !Task.isCancelled {
                    let reparentedToLaunchd = (initialPPID == parentPID && getppid() != parentPID)
                    let stillSameParent: Bool
                    if let capturedIdentity {
                        stillSameParent = SidecarWatchdog.isSameProcessAlive(capturedIdentity)
                    } else {
                        stillSameParent = checker(parentPID)
                    }
                    if reparentedToLaunchd || !stillSameParent {
                        await self?.stop()
                        return
                    }
                    try? await Task.sleep(nanoseconds: pollInterval)
                }
            }
        }
    }

    // MARK: - Connection Handling

    /// Validates that the `Host` header strictly matches loopback (`127.0.0.1:<port>` or
    /// `localhost:<port>`) to defeat DNS rebinding attacks from web browsers.
    nonisolated static func isAllowedHostHeader(_ hostHeader: String, boundPort: UInt16) -> Bool {
        let normalized = hostHeader.trimmingCharacters(in: .whitespaces).lowercased()
        if normalized == "127.0.0.1:\(boundPort)" || normalized == "localhost:\(boundPort)" {
            return true
        }
        if boundPort == 80 && (normalized == "127.0.0.1" || normalized == "localhost") {
            return true
        }
        return false
    }

    /// Validates that a `Content-Type` header specifies `application/json` (ignoring optional
    /// `; charset=utf-8` parameters).
    nonisolated static func isJSONContentType(_ contentType: String) -> Bool {
        let mediaType = contentType
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            .first?
            .trimmingCharacters(in: .whitespaces)
            .lowercased() ?? ""
        return mediaType == "application/json"
    }

    private nonisolated static func serveConnection(
        clientFD: Int32,
        server: SidecarServer,
        expectedToken: String,
        boundPort: UInt16,
        limiter: ConnectionLimiter
    ) {
        defer {
            Darwin.close(clientFD)
            limiter.release()
        }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: clientSocketTimeoutSeconds, tv_usec: 0)
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let readResult = readHTTPRequest(from: clientFD, maxDurationSeconds: maxRequestReadDurationSeconds)
        switch readResult {
        case .empty:
            return
        case .badRequest(let msg):
            let resp = SidecarHTTPResponse.error(
                statusCode: 400,
                reasonPhrase: "Bad Request",
                code: "bad_request",
                message: msg
            )
            writeAll(resp.serialize(), to: clientFD)
            return
        case .payloadTooLarge:
            let resp = SidecarHTTPResponse.error(
                statusCode: 413,
                reasonPhrase: "Payload Too Large",
                code: "payload_too_large",
                message: "Request exceeds maximum allowed size"
            )
            writeAll(resp.serialize(), to: clientFD)
            return
        case .requestTimeout:
            let resp = SidecarHTTPResponse.error(
                statusCode: 408,
                reasonPhrase: "Request Timeout",
                code: "request_timeout",
                message: "Request timed out"
            )
            writeAll(resp.serialize(), to: clientFD)
            return
        case .request(let request):
            // 1. Block browser CSRF: reject any request carrying an Origin header.
            if request.headers["origin"] != nil {
                let resp = SidecarHTTPResponse.error(
                    statusCode: 403,
                    reasonPhrase: "Forbidden",
                    code: "origin_not_allowed",
                    message: "Origin header is not permitted on local sidecar requests"
                )
                writeAll(resp.serialize(), to: clientFD)
                return
            }

            // Defense-in-depth: reject cross-site browser Fetch metadata headers.
            if let secFetchSite = request.headers["sec-fetch-site"]?.lowercased(),
               secFetchSite != "none" {
                let resp = SidecarHTTPResponse.error(
                    statusCode: 403,
                    reasonPhrase: "Forbidden",
                    code: "cross_site_forbidden",
                    message: "Browser cross-site requests are not permitted"
                )
                writeAll(resp.serialize(), to: clientFD)
                return
            }

            // 2. Block DNS rebinding: require Host strictly matching 127.0.0.1:<port> or localhost:<port>.
            guard let hostHeader = request.headers["host"], !hostHeader.isEmpty else {
                let resp = SidecarHTTPResponse.error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "missing_host",
                    message: "Host header is required"
                )
                writeAll(resp.serialize(), to: clientFD)
                return
            }
            guard isAllowedHostHeader(hostHeader, boundPort: boundPort) else {
                let resp = SidecarHTTPResponse.error(
                    statusCode: 403,
                    reasonPhrase: "Forbidden",
                    code: "invalid_host",
                    message: "Host header must match loopback address and port"
                )
                writeAll(resp.serialize(), to: clientFD)
                return
            }

            // 3. Authenticate every request before dispatching to any route.
            guard SidecarAuth.verifyBearerHeader(
                request.headers["authorization"],
                expectedToken: expectedToken
            ) else {
                let resp = SidecarHTTPResponse.error(
                    statusCode: 401,
                    reasonPhrase: "Unauthorized",
                    code: "unauthorized",
                    message: "Missing or invalid Bearer token",
                    extraHeaders: [("WWW-Authenticate", "Bearer")]
                )
                writeAll(resp.serialize(), to: clientFD)
                return
            }

            // 4. Enforce Content-Type: application/json on POST requests (whenever Content-Type is
            //    supplied or a non-empty body is present, blocking browser simple-POST CSRF types
            //    while staying compatible with bodyless POSTs from Node/URLSession).
            if request.method.uppercased() == "POST" {
                if let ct = request.headers["content-type"] {
                    if !isJSONContentType(ct) {
                        let resp = SidecarHTTPResponse.error(
                            statusCode: 415,
                            reasonPhrase: "Unsupported Media Type",
                            code: "unsupported_media_type",
                            message: "Content-Type must be application/json"
                        )
                        writeAll(resp.serialize(), to: clientFD)
                        return
                    }
                } else if !request.body.isEmpty {
                    let resp = SidecarHTTPResponse.error(
                        statusCode: 415,
                        reasonPhrase: "Unsupported Media Type",
                        code: "unsupported_media_type",
                        message: "Content-Type: application/json is required for POST requests with a body"
                    )
                    writeAll(resp.serialize(), to: clientFD)
                    return
                }
            }

            let semaphore = DispatchSemaphore(value: 0)
            let box = LockedBox<(SidecarHTTPResponse, Bool)?>(nil)
            Task {
                let outcome = await server.handleAuthorizedRequest(request)
                box.set(outcome)
                semaphore.signal()
            }
            semaphore.wait()

            if let (response, shouldShutdown) = box.get() {
                writeAll(response.serialize(), to: clientFD)
                if shouldShutdown {
                    Task {
                        await server.stop()
                    }
                }
            }
        }
    }

    // MARK: - Authenticated Router

    /// Routes an already-authenticated HTTP request and returns `(response, shouldShutdownAfterFlush)`.
    func handleAuthorizedRequest(_ request: SidecarHTTPRequest) async -> (SidecarHTTPResponse, Bool) {
        let method = request.method.uppercased()
        switch request.path {
        case "/v1/health":
            guard method == "GET" else {
                return (methodNotAllowed("GET"), false)
            }
            return (handleHealth(), false)

        case "/v1/status":
            guard method == "GET" else {
                return (methodNotAllowed("GET"), false)
            }
            return (await handleStatus(), false)

        case "/v1/attest":
            guard method == "POST" else {
                return (methodNotAllowed("POST"), false)
            }
            return (await handleAttest(body: request.body), false)

        case "/v1/pause":
            guard method == "POST" else {
                return (methodNotAllowed("POST"), false)
            }
            return (await handlePause(), false)

        case "/v1/resume":
            guard method == "POST" else {
                return (methodNotAllowed("POST"), false)
            }
            return (await handleResume(), false)

        case "/v1/shutdown":
            guard method == "POST" else {
                return (methodNotAllowed("POST"), false)
            }
            let payload = SidecarShutdownResponse(
                status: "shutting_down",
                pid: getpid(),
                timestamp: nowProvider()
            )
            return (.json(payload), true)

        default:
            return (
                .error(
                    statusCode: 404,
                    reasonPhrase: "Not Found",
                    code: "not_found",
                    message: "Unknown endpoint"
                ),
                false
            )
        }
    }

    private func methodNotAllowed(_ allowed: String) -> SidecarHTTPResponse {
        .error(
            statusCode: 405,
            reasonPhrase: "Method Not Allowed",
            code: "method_not_allowed",
            message: "Allowed method: \(allowed)",
            extraHeaders: [("Allow", allowed)]
        )
    }

    // MARK: - Endpoint Handlers

    private func handleHealth() -> SidecarHTTPResponse {
        let now = nowProvider()
        let uptime = max(0, startedAt.map { now.timeIntervalSince($0) } ?? 0)
        let response = SidecarHealthResponse(
            status: "ok",
            host: SidecarConfiguration.loopbackHost,
            port: boundPort,
            pid: getpid(),
            version: configuration.version,
            uptimeSeconds: (uptime * 1000).rounded() / 1000,
            paused: isManuallyPaused
        )
        return .json(response)
    }

    private func handleStatus() async -> SidecarHTTPResponse {
        let now = nowProvider()
        let settings = settingsProvider()
        let powerState = powerStateProvider()
        let snapshot = HostProtectionSnapshot(
            isManuallyPaused: isManuallyPaused,
            settings: settings,
            powerState: powerState,
            now: now
        )
        await computeNode.leaseManager.updateProtectionSnapshot(snapshot)

        let slots = await computeNode.vmManager.slotSummary()
        let activeLeases = await computeNode.leaseManager.activeLeases()
        var blocked = snapshot.activeProtectionReasons()
        if slots.availableSlots <= 0 {
            blocked.append(.noAvailableVMSlots)
        }

        let capabilities = HardwareProbeService.collectCapabilities(
            activeVMSlots: slots.activeSlots,
            operatingMode: configuration.operatingMode
        )
        let posture = postureProvider(computeNode.attestationService, configuration.expectedTeamID)
        let nodeId = (try? computeNode.attestationService.nodeID()) ?? "unknown"

        let lowBatteryPaused = AutoPausePolicy.isBatteryLow(settings: settings, power: powerState)
        let batteryStatus = SidecarBatteryStatus(
            present: powerState != nil,
            isOnBattery: powerState?.isOnBattery ?? false,
            batteryLevel: powerState?.batteryLevel,
            pauseOnBatteryEnabled: settings.pauseOnBattery,
            batteryPauseThreshold: settings.batteryPauseThreshold,
            lowBatteryPaused: lowBatteryPaused
        )

        let quietHours = settings.quietHours
        let quietHoursStatus = SidecarQuietHoursStatus(
            configured: quietHours != nil,
            enabled: quietHours?.enabled ?? false,
            start: quietHours?.start,
            end: quietHours?.end,
            activeNow: quietHours?.isActive(at: now) ?? false
        )

        let response = SidecarStatusResponse(
            schemaVersion: SidecarStatusResponse.currentSchemaVersion,
            timestamp: now,
            version: configuration.version,
            pid: getpid(),
            nodeId: nodeId,
            operatingMode: configuration.operatingMode,
            paused: isManuallyPaused,
            admittingLeases: blocked.isEmpty,
            blockedReasons: blocked,
            battery: batteryStatus,
            quietHours: quietHoursStatus,
            vmSlots: SidecarVMSlotStatus(from: slots),
            activeLeases: activeLeases,
            capabilities: capabilities,
            hostSecurityPosture: posture
        )
        return .json(response)
    }

    private func handleAttest(body: Data) async -> SidecarHTTPResponse {
        let req: SidecarAttestRequest
        if body.isEmpty {
            req = SidecarAttestRequest()
        } else {
            do {
                req = try JSONDecoder().decode(SidecarAttestRequest.self, from: body)
            } catch {
                return .error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_json",
                    message: "Invalid JSON body for /v1/attest"
                )
            }
        }

        if let challenge = req.effectiveChallenge {
            if challenge.utf8.count > Self.maxChallengeLength ||
               challenge.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }) {
                return .error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_challenge",
                    message: "Challenge nonce must be at most \(Self.maxChallengeLength) bytes of printable characters"
                )
            }
        }

        if let reqTeamID = req.expectedTeamId {
            guard Self.isValidAppleTeamID(reqTeamID) else {
                return .error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_team_id",
                    message: "expectedTeamId must be a 10-character alphanumeric Apple Team ID"
                )
            }
            if let pinnedTeamID = configuration.expectedTeamID, pinnedTeamID != reqTeamID {
                return .error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "team_id_mismatch",
                    message: "expectedTeamId cannot override pinned server expectedTeamID"
                )
            }
        }

        var targetTier: SecurityTier?
        if let rawTier = req.tier {
            guard let parsed = SecurityTier(cliValue: rawTier) else {
                return .error(
                    statusCode: 400,
                    reasonPhrase: "Bad Request",
                    code: "invalid_tier",
                    message: "Invalid tier; expected 1, tier1, 2, tier2, 2-mdm, or tier2-mdm"
                )
            }
            targetTier = parsed
        }

        do {
            let slots = await computeNode.vmManager.slotSummary()
            let operatingMode = req.operatingMode ?? configuration.operatingMode
            let capabilities = HardwareProbeService.collectCapabilities(
                activeVMSlots: slots.activeSlots,
                operatingMode: operatingMode
            )
            let benchmark = (req.includeBenchmark == true) ? HardwareProbeService.runBenchmark() : nil
            let teamID = configuration.expectedTeamID ?? req.expectedTeamId
            let posture = postureProvider(computeNode.attestationService, teamID)
            let report = try computeNode.attestationService.attest(
                capabilities: capabilities,
                benchmark: benchmark,
                challengeNonce: req.effectiveChallenge,
                hostSecurityPosture: posture,
                securityTier: targetTier,
                timestamp: nowProvider()
            )
            return .json(report)
        } catch {
            return .error(
                statusCode: 500,
                reasonPhrase: "Internal Server Error",
                code: "attestation_failed",
                message: "Failed to generate attestation report"
            )
        }
    }

    private nonisolated static func isValidAppleTeamID(_ teamID: String) -> Bool {
        let bytes = Array(teamID.utf8)
        guard bytes.count == 10 else { return false }
        return bytes.allSatisfy { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) }
    }

    private func handlePause() async -> SidecarHTTPResponse {
        let now = nowProvider()
        isManuallyPaused = true
        let snapshot = HostProtectionSnapshot(
            isManuallyPaused: true,
            settings: settingsProvider(),
            powerState: powerStateProvider(),
            now: now
        )
        await computeNode.leaseManager.setManuallyPaused(true)
        let receipts = (try? await computeNode.leaseManager.enforceHostProtections(
            snapshot,
            terminateDrainingImmediately: false
        )) ?? []

        return .json(SidecarPauseResponse(
            status: "paused",
            paused: true,
            drainedLeaseCount: receipts.count,
            timestamp: now
        ))
    }

    private func handleResume() async -> SidecarHTTPResponse {
        let now = nowProvider()
        isManuallyPaused = false
        let snapshot = HostProtectionSnapshot(
            isManuallyPaused: false,
            settings: settingsProvider(),
            powerState: powerStateProvider(),
            now: now
        )
        await computeNode.leaseManager.setManuallyPaused(false)
        await computeNode.leaseManager.updateProtectionSnapshot(snapshot)

        return .json(SidecarPauseResponse(
            status: "running",
            paused: false,
            drainedLeaseCount: 0,
            timestamp: now
        ))
    }

    // MARK: - Raw POSIX Socket HTTP I/O

    /// Waits for `fd` to become readable within the remaining monotonic deadline, then reads.
    /// Prevents Slowloris trickle attacks that reset per-read `SO_RCVTIMEO` timers.
    private nonisolated static func readWithDeadline(
        fd: Int32,
        buffer: inout [UInt8],
        maxBytes: Int,
        deadline: TimeInterval
    ) -> (bytesRead: Int, timedOut: Bool, error: Int32) {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                return (0, true, ETIMEDOUT)
            }
            let timeoutMs = Int32(min(max(1, Int((remaining * 1000).rounded(.up))), Int(Int32.max)))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, timeoutMs)
            if ready == 0 {
                return (0, true, ETIMEDOUT)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                return (-1, false, errno)
            }
            let n = Darwin.read(fd, &buffer, maxBytes)
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return (0, true, ETIMEDOUT)
                }
                return (-1, false, errno)
            }
            return (n, false, 0)
        }
    }

    private nonisolated static func isValidHTTPToken(_ s: Substring) -> Bool {
        guard !s.isEmpty else { return false }
        for b in s.utf8 {
            let isAlphaNum = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
            let isTChar: Bool
            switch b {
            case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E, 0x5E, 0x5F, 0x60, 0x7C, 0x7E:
                isTChar = true
            default:
                isTChar = isAlphaNum
            }
            if !isTChar { return false }
        }
        return true
    }

    private nonisolated static func readHTTPRequest(
        from fd: Int32,
        maxDurationSeconds: Double = maxRequestReadDurationSeconds
    ) -> HTTPReadResult {
        let deadline = ProcessInfo.processInfo.systemUptime + maxDurationSeconds
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let delimiter = Data("\r\n\r\n".utf8)
        var headerEndRange: Range<Data.Index>?

        while headerEndRange == nil {
            let maxToRead = min(chunk.count, max(1, (maxHeaderBytes + 4) - buffer.count + 1))
            let (n, timedOut, _) = readWithDeadline(fd: fd, buffer: &chunk, maxBytes: maxToRead, deadline: deadline)
            if timedOut {
                return buffer.isEmpty ? .requestTimeout : .requestTimeout
            }
            if n < 0 {
                return buffer.isEmpty ? .empty : .badRequest("Socket read error")
            }
            if n == 0 {
                return buffer.isEmpty ? .empty : .badRequest("Unexpected EOF before end of HTTP headers")
            }
            buffer.append(chunk, count: n)
            headerEndRange = buffer.range(of: delimiter)
            if headerEndRange == nil && buffer.count > maxHeaderBytes {
                return .payloadTooLarge
            }
        }

        guard let headerEndRange else {
            return .badRequest("Malformed HTTP request")
        }

        let headerData = buffer[..<headerEndRange.lowerBound]
        if headerData.count > maxHeaderBytes {
            return .payloadTooLarge
        }
        // Reject NUL bytes anywhere in HTTP header section.
        if headerData.contains(0x00) {
            return .badRequest("Invalid NUL byte in HTTP headers")
        }
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .badRequest("HTTP headers must be valid UTF-8")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .badRequest("Missing HTTP request line")
        }
        // Reject bare CR or LF inside any line (request smuggling vector).
        for line in lines {
            if line.utf8.contains(where: { $0 == 0x0D || $0 == 0x0A || $0 == 0x00 }) {
                return .badRequest("Bare CR/LF not permitted in HTTP headers")
            }
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            return .badRequest("Malformed HTTP request line")
        }

        let methodSub = parts[0]
        let targetSub = parts[1]
        let versionSub = parts[2]

        guard !methodSub.isEmpty, methodSub.count <= 16,
              methodSub.utf8.allSatisfy({ $0 >= 0x41 && $0 <= 0x5A }) else {
            return .badRequest("Invalid HTTP method")
        }
        guard versionSub == "HTTP/1.1" || versionSub == "HTTP/1.0" else {
            return .badRequest("Unsupported HTTP version")
        }
        guard targetSub.hasPrefix("/"),
              !targetSub.utf8.contains(where: { $0 <= 0x20 || $0 == 0x7F }) else {
            return .badRequest("Invalid HTTP request target")
        }

        let method = String(methodSub)
        let rawTarget = String(targetSub)
        let path = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawTarget
        if path.split(separator: "/").contains("..") {
            return .badRequest("Path traversal not permitted")
        }

        let headerLines = lines.dropFirst()
        if headerLines.count > maxHeaderCount {
            return .badRequest("Too many HTTP headers")
        }

        var headers: [String: String] = [:]
        for line in headerLines {
            // Reject empty/obs-fold/colon-less lines inside headers.
            guard let colon = line.firstIndex(of: ":") else {
                return .badRequest("Malformed HTTP header line")
            }
            let rawName = line[..<colon]
            // RFC 7230 §3.2.4: no whitespace allowed between header field-name and colon.
            guard isValidHTTPToken(rawName) else {
                return .badRequest("Invalid HTTP header name")
            }
            let key = rawName.lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // Reject control characters in header values (except HTAB 0x09).
            if value.utf8.contains(where: { ($0 < 0x20 && $0 != 0x09) || $0 == 0x7F }) {
                return .badRequest("Invalid control character in HTTP header value")
            }
            if key == "transfer-encoding" {
                return .badRequest("Transfer-Encoding is not supported")
            }
            if key == "expect" {
                return .badRequest("Expect header is not supported")
            }
            if singleValueSecurityHeaders.contains(key), headers[key] != nil {
                return .badRequest("Duplicate '\(key)' header is not permitted")
            }
            headers[key] = value
        }

        let contentLength: Int
        if let rawLen = headers["content-length"] {
            guard !rawLen.isEmpty,
                  rawLen.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let parsed = Int(rawLen),
                  parsed >= 0 else {
                return .badRequest("Invalid Content-Length header")
            }
            guard parsed <= maxBodyBytes else {
                return .payloadTooLarge
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        var body = Data(buffer[headerEndRange.upperBound...])
        if body.count > contentLength {
            // Reject extra smuggled bytes past Content-Length on non-pipelined Connection: close.
            return .badRequest("Unexpected data beyond Content-Length")
        }
        while body.count < contentLength {
            let remaining = contentLength - body.count
            let toRead = min(chunk.count, remaining)
            let (n, timedOut, _) = readWithDeadline(fd: fd, buffer: &chunk, maxBytes: toRead, deadline: deadline)
            if timedOut {
                return .requestTimeout
            }
            if n < 0 {
                return .badRequest("Socket read error while reading request body")
            }
            if n == 0 {
                return .badRequest("Unexpected EOF while reading request body")
            }
            body.append(chunk, count: n)
        }

        return .request(SidecarHTTPRequest(
            method: method,
            rawTarget: rawTarget,
            path: path,
            headers: headers,
            body: body
        ))
    }

    private nonisolated static func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            let total = rawBuffer.count
            while totalWritten < total {
                let n = Darwin.write(fd, base.advanced(by: totalWritten), total - totalWritten)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if n == 0 {
                    return
                }
                totalWritten += n
            }
        }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class ConnectionLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let maxConcurrent: Int
    private var activeCount: Int = 0

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeCount < maxConcurrent else { return false }
        activeCount += 1
        return true
    }

    func release() {
        lock.lock()
        if activeCount > 0 {
            activeCount -= 1
        }
        lock.unlock()
    }
}
