import Foundation

/// Utility for managing process trees on macOS.
///
/// Provides functions to recursively find descendant processes and terminate
/// entire process trees owned by the current user. Use
/// `ProcessUtils.killProcessTree(_:serviceUser:)` for a dedicated service user's processes.
enum ProcessTreeUtility {
    /// Recursively find all descendant PIDs of a given process.
    ///
    /// Uses `pgrep -P` to find direct children, then recursively traverses
    /// the entire tree. This is necessary because GitHub Actions runners
    /// spawn nested processes (run.sh → run-helper.sh → Runner.Listener).
    ///
    /// - Parameter pid: The parent process ID to search from
    /// - Returns: Array of all descendant PIDs (children, grandchildren, etc.)
    static func findDescendants(of pid: pid_t) -> [pid_t] {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-P", String(pid)]
        pgrep.environment = ProcessExecutor.minimalSystemEnvironment
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = FileHandle.nullDevice
        try? pgrep.run()
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        pgrep.waitUntilExit()

        let output = String(data: outputData, encoding: .utf8) ?? ""
        let children = output.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }

        // Recurse into each child to find the full tree
        return children + children.flatMap { findDescendants(of: $0) }
    }

    /// Kill an entire process tree using direct kill (for current user's processes).
    ///
    /// Finds all descendants and kills them in reverse order (deepest first)
    /// to ensure clean termination. Uses SIGTERM for graceful shutdown.
    ///
    /// - Parameter pid: The root process ID to kill
    static func killProcessTree(_ pid: pid_t) {
        let allPids = findDescendants(of: pid) + [pid]
        // Kill deepest children first to avoid orphaned processes
        for p in allPids.reversed() {
            kill(p, SIGTERM)
        }
    }
}
