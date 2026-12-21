import Darwin
import Foundation

/// Outcome of attempting to enforce Darwin's `PT_DENY_ATTACH` anti-debugging guard.
enum DenyAttachResult: String, Codable, Sendable, Equatable {
    /// `ptrace(PT_DENY_ATTACH, 0, 0, 0)` succeeded; future debugger attachments will terminate the process.
    case enforced
    /// Skipped automatically because the process is executing under `xctest` / XCTest.
    case skippedInTestEnvironment = "skipped-in-test-environment"
    /// Skipped because the requested tier does not enforce anti-attach.
    case notRequired = "not-required"
    /// `ptrace` symbol could not be resolved or returned an error.
    case failed
}

/// Abstraction for runtime anti-tamper checks so `LeaseManager` and tests can deterministically
/// simulate debugger attachment (`P_TRACED`) without attaching a real debugger to `xctest`.
protocol AntiTamperChecking: Sendable {
    /// Returns `true` if a debugger (`P_TRACED`) is currently attached to the running process.
    func isDebuggerAttached() -> Bool

    /// Enforces `PT_DENY_ATTACH` if appropriate for the runtime environment.
    @discardableResult
    func enableDenyAttach(forceInTests: Bool) -> DenyAttachResult
}

/// Runtime anti-tamper guard using native Darwin kernel primitives:
/// - `PT_DENY_ATTACH` (`ptrace(31, 0, 0, 0)`) to prevent future debugger attachment in Tier 2 mode.
/// - `sysctl(CTL_KERN, KERN_PROC, KERN_PROC_PID)` inspecting `kinfo_proc.kp_proc.p_flag & P_TRACED`
///   to detect already-attached debuggers before lease admission and during active lease health checks.
struct AntiTamperGuard: AntiTamperChecking, Sendable {
    /// Darwin `PT_DENY_ATTACH` request constant (31 on macOS).
    static let ptDenyAttachRequest: CInt = 31

    private typealias PtraceFunction = @convention(c) (CInt, pid_t, UnsafeMutableRawPointer?, CInt) -> CInt

    init() {}

    /// Detects whether the current process is genuinely executing inside `xctest` / SwiftPM test runner.
    /// Deliberately ignores attacker-controllable environment variables (such as `XCTestBundlePath`)
    /// so a hostile host operator cannot bypass `PT_DENY_ATTACH` by exporting XCTest env vars.
    static func isRunningUnderTests(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processName: String = ProcessInfo.processInfo.processName
    ) -> Bool {
        _ = environment
        guard NSClassFromString("XCTestCase") != nil else {
            return false
        }
        let lower = processName.lowercased()
        return lower.contains("xctest") || lower.contains("swiftpm-testing-helper") || NSClassFromString("XCTestObservationCenter") != nil
    }

    /// Queries the Darwin kernel via `sysctl` (`CTL_KERN / KERN_PROC / KERN_PROC_PID`)
    /// to check whether `P_TRACED` is set on the current process (`getpid()`).
    func isDebuggerAttached() -> Bool {
        Self.checkPTraced(pid: getpid())
    }

    /// Queries `P_TRACED` for a specific PID using `sysctl`.
    static func checkPTraced(pid: pid_t) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride

        let result = mib.withUnsafeMutableBufferPointer { mibPtr -> Int32 in
            sysctl(mibPtr.baseAddress, UInt32(mibPtr.count), &info, &size, nil, 0)
        }
        guard result == 0, size >= MemoryLayout<kinfo_proc>.size else {
            // Fail-closed: if kernel process inspection fails unexpectedly on our own PID,
            // treat the environment as tampered rather than silently claiming clean.
            return true
        }
        return (info.kp_proc.p_flag & P_TRACED) != 0
    }

    /// Invokes `ptrace(PT_DENY_ATTACH, 0, 0, 0)` dynamically via `dlsym(RTLD_DEFAULT, "ptrace")`.
    /// Automatically skips under `xctest` unless `forceInTests` is explicitly set to `true`.
    @discardableResult
    func enableDenyAttach(forceInTests: Bool = false) -> DenyAttachResult {
        if !forceInTests && Self.isRunningUnderTests() {
            return .skippedInTestEnvironment
        }
        guard let handle = dlopen(nil, RTLD_NOW),
              let sym = dlsym(handle, "ptrace") else {
            return .failed
        }
        let ptraceFn = unsafeBitCast(sym, to: PtraceFunction.self)
        let rc = ptraceFn(Self.ptDenyAttachRequest, 0, nil, 0)
        return rc == 0 ? .enforced : .failed
    }
}

/// Controllable anti-tamper stub for unit tests (supports toggling debugger attachment mid-lease).
final class MockAntiTamperGuard: AntiTamperChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _debuggerAttached: Bool
    private var _denyAttachResult: DenyAttachResult
    private(set) var denyAttachCallCount: Int = 0

    init(debuggerAttached: Bool = false, denyAttachResult: DenyAttachResult = .enforced) {
        self._debuggerAttached = debuggerAttached
        self._denyAttachResult = denyAttachResult
    }

    func setDebuggerAttached(_ attached: Bool) {
        lock.lock()
        defer { lock.unlock() }
        _debuggerAttached = attached
    }

    func isDebuggerAttached() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _debuggerAttached
    }

    @discardableResult
    func enableDenyAttach(forceInTests: Bool = false) -> DenyAttachResult {
        lock.lock()
        defer { lock.unlock() }
        denyAttachCallCount += 1
        return _denyAttachResult
    }
}
