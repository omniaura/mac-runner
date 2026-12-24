import Darwin
import Foundation

/// Finds and kills every process started by one sandboxed `exec`.
///
/// Killing the process group would not be enough, because a tenant can leave it with `setsid()`. A
/// Seatbelt profile, however, is inherited by all descendants and can never be dropped. Each exec's
/// profile therefore allows looking up one unique, nonexistent Mach service, and a process belongs
/// to that exec exactly when its sandbox allows that name.
struct TenantProcessMarker: Sendable, Equatable {
    private let name = "com.ditto.mac-runner.exec.\(UUID().uuidString)"

    /// SBPL rule to append to the exec's profile.
    var profileRule: String { "(allow mach-lookup (global-name \"\(name)\"))\n" }

    /// Without `sandbox_check`, leftover processes could not be found, so callers must refuse to exec.
    static var isSupported: Bool { sandboxCheck != nil }

    /// Kills all marked processes, rescanning until none are left because a process may fork while
    /// it is being scanned.
    /// - Returns: `false` if some may still be running when `timeout` passes.
    func killAll(timeout: TimeInterval) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            if let processes = Self.currentUserProcesses() {
                let survivors = processes.filter(isMarked)
                if survivors.isEmpty { return true }
                for pid in survivors { _ = Darwin.kill(pid, SIGKILL) }
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func isMarked(_ pid: pid_t) -> Bool {
        // An unsandboxed process is allowed every name, so also require that an unrelated one is denied.
        Self.canLookUp(name, pid: pid) == true && Self.canLookUp(name + ".unmarked", pid: pid) == false
    }

    /// `nil` when the kernel could not list them, which must not look like "none are left".
    private static func currentUserProcesses() -> [pid_t]? {
        let uid = UInt32(geteuid())
        let estimate = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard estimate > 0 else { return nil }
        let stride = MemoryLayout<pid_t>.stride
        var pids = [pid_t](repeating: 0, count: Int(estimate) / stride + 64)
        while true {
            let used = Int(proc_listpids(UInt32(PROC_UID_ONLY), uid, &pids, Int32(pids.count * stride))) / stride
            guard used > 0 else { return nil }
            if used < pids.count {
                return pids.prefix(used).filter { $0 > 1 && $0 != getpid() && !isZombie($0) }
            }
            // A full buffer may be truncated, because processes can start between the two calls.
            pids = [pid_t](repeating: 0, count: pids.count * 2)
        }
    }

    private static func isZombie(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return true }
        return info.pbi_status == UInt32(SZOMB)
    }

    // `sandbox_check` is variadic. On arm64 Apple platforms variadic arguments go on the stack, so
    // the declared signature pads out the remaining argument registers to push `name` there.
    #if arch(arm64)
    private typealias SandboxCheck = @convention(c) (
        pid_t, UnsafePointer<CChar>, Int32, Int, Int, Int, Int, Int, UnsafePointer<CChar>
    ) -> Int32
    #else
    private typealias SandboxCheck = @convention(c) (
        pid_t, UnsafePointer<CChar>, Int32, UnsafePointer<CChar>
    ) -> Int32
    #endif

    private static let sandboxCheck: SandboxCheck? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_check")
        .map { unsafeBitCast($0, to: SandboxCheck.self) }

    /// `nil` when the kernel could not answer, for example because the process just exited.
    private static func canLookUp(_ name: String, pid: pid_t) -> Bool? {
        guard let sandboxCheck else { return nil }
        // SANDBOX_FILTER_GLOBAL_NAME | SANDBOX_CHECK_NO_REPORT
        let filter: Int32 = 2 | 0x4000_0000
        #if arch(arm64)
        let result = sandboxCheck(pid, "mach-lookup", filter, 0, 0, 0, 0, 0, name)
        #else
        let result = sandboxCheck(pid, "mach-lookup", filter, name)
        #endif
        switch result {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }
}
