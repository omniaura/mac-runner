import Darwin
import Foundation

enum IsolationError: LocalizedError {
    case userCreationFailed(String)
    case userDeletionFailed(String)
    case sudoersInstallFailed(String)
    case processLaunchFailed(String)
    case killFailed(String)
    case homeSetupFailed(String)
    case authenticationFailed(String)

    var errorDescription: String? {
        switch self {
        case .userCreationFailed(let msg): return "Failed to create user: \(msg)"
        case .userDeletionFailed(let msg): return "Failed to delete user: \(msg)"
        case .sudoersInstallFailed(let msg): return "Failed to install sudoers entry: \(msg)"
        case .processLaunchFailed(let msg): return "Failed to launch isolated process: \(msg)"
        case .killFailed(let msg): return "Failed to kill process: \(msg)"
        case .homeSetupFailed(let msg): return "Failed to set up home directory: \(msg)"
        case .authenticationFailed(let msg): return "Failed to authenticate administrator access: \(msg)"
        }
    }
}

class UserIsolationService {
    nonisolated(unsafe) static let shared = UserIsolationService()

    private let sudoersPath = "/etc/sudoers.d/mac-runner"

    /// Strictly validates macOS POSIX usernames to prevent path traversal, `rm -rf /Users/`
    /// disasters, or newline injection into `/etc/sudoers.d/mac-runner`.
    static func isValidUsername(_ username: String) -> Bool {
        guard !username.isEmpty,
              username.count <= 32,
              username != "root",
              username != ".",
              username != "..",
              !username.contains("..") else {
            return false
        }
        return username.range(of: #"^[A-Za-z_][A-Za-z0-9._-]{0,31}$"#, options: .regularExpression) != nil
    }

    // MARK: - User Management

    func userExists(_ username: String) -> Bool {
        guard Self.isValidUsername(username) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dscl")
        process.arguments = [".", "-read", "/Users/\(username)"]
        process.environment = ProcessExecutor.minimalSystemEnvironment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    func createUser(username: String) throws {
        guard Self.isValidUsername(username) else {
            throw IsolationError.userCreationFailed("Invalid username '\(username)'")
        }
        // Find an available UID in the 400-499 range (system user range)
        let uid = try findAvailableUID()

        let commands: [(String, [String])] = [
            ("Create user record", ["/usr/bin/dscl", ".", "-create", "/Users/\(username)"]),
            ("Set UID", ["/usr/bin/dscl", ".", "-create", "/Users/\(username)", "UniqueID", String(uid)]),
            ("Set GID (staff=20)", ["/usr/bin/dscl", ".", "-create", "/Users/\(username)", "PrimaryGroupID", "20"]),
            ("Set home directory", ["/usr/bin/dscl", ".", "-create", "/Users/\(username)", "NFSHomeDirectory", "/Users/\(username)"]),
            ("Set shell", ["/usr/bin/dscl", ".", "-create", "/Users/\(username)", "UserShell", "/bin/zsh"]),
            ("Set real name", ["/usr/bin/dscl", ".", "-create", "/Users/\(username)", "RealName", "Mac Runner Service"]),
            ("Hide user", ["/usr/bin/dscl", ".", "-create", "/Users/\(username)", "IsHidden", "1"]),
            ("Set password to *", ["/usr/bin/dscl", ".", "-create", "/Users/\(username)", "Password", "*"]),
        ]

        for (description, args) in commands {
            do {
                try runAuthenticatedSudoOrThrow(arguments: args, errorMessage: description)
            } catch {
                throw IsolationError.userCreationFailed("\(description) failed: \(error.localizedDescription)")
            }
        }
    }

    func deleteUser(username: String, removeHome: Bool) throws {
        guard Self.isValidUsername(username) else {
            throw IsolationError.userDeletionFailed("Invalid username '\(username)'")
        }
        // Remove user record
        let dscl = Process()
        dscl.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        dscl.arguments = ["-n", "/usr/bin/dscl", ".", "-delete", "/Users/\(username)"]
        dscl.environment = ProcessExecutor.minimalSystemEnvironment
        let pipe = Pipe()
        dscl.standardOutput = pipe
        dscl.standardError = pipe
        try dscl.run()
        let dsclOut = pipe.fileHandleForReading.readDataToEndOfFile()
        dscl.waitUntilExit()

        guard dscl.terminationStatus == 0 else {
            let output = String(data: dsclOut, encoding: .utf8) ?? ""
            throw IsolationError.userDeletionFailed(output)
        }

        // Remove home directory
        if removeHome {
            let rm = Process()
            rm.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            rm.arguments = ["-n", "/bin/rm", "-rf", "/Users/\(username)"]
            rm.environment = ProcessExecutor.minimalSystemEnvironment
            rm.standardOutput = FileHandle.nullDevice
            rm.standardError = FileHandle.nullDevice
            try rm.run()
            rm.waitUntilExit()
        }
    }

    func setupHomeDirectory(for username: String) throws {
        guard Self.isValidUsername(username) else {
            throw IsolationError.homeSetupFailed("Invalid username '\(username)'")
        }
        let homePath = "/Users/\(username)"
        let runnersPath = "\(homePath)/.mac-runner/runners"
        let tmpPath = "\(homePath)/.tmp"

        // Create home, runners, and tmp directories
        for dir in [runnersPath, tmpPath] {
            try ProcessExecutor.runSudoOrThrow(
                arguments: ["-n", "/bin/mkdir", "-p", dir],
                errorMessage: "Failed to create directory: \(dir)"
            )
        }
        // Ensure TMPDIR is private
        try ProcessExecutor.runSudoOrThrow(
            arguments: ["-n", "/bin/chmod", "700", tmpPath],
            errorMessage: "Failed to set permissions on TMPDIR: \(tmpPath)"
        )

        // Write .zprofile with Homebrew PATH, resource limits, and TMPDIR
        let zprofileContent = """
        # Mac Runner service user profile
        export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

        # Set TMPDIR to a writable location for the service user.
        # macOS sets TMPDIR per-session via launchd (e.g. /var/folders/...),
        # but service users running via sudo don't get a launchd session,
        # so TMPDIR may be unset or point to a directory owned by another user.
        # Tools like Bun/Node use TMPDIR for worker thread IPC and will fail
        # with DataCloneError if it's not writable.
        export TMPDIR="\(tmpPath)"

        # Default file descriptor limit for CI workloads (can be overridden per runner)
        # Fall back to hard limit if the preferred value exceeds it
        ulimit -n \(ResourceLimits.defaultOpenFileLimit) 2>/dev/null || ulimit -n "$(ulimit -Hn)" 2>/dev/null || true
        """
        let zprofilePath = "\(homePath)/.zprofile"

        // Write via sudo tee
        let tee = Process()
        tee.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        tee.arguments = ["-n", "/usr/bin/tee", zprofilePath]
        tee.environment = ProcessExecutor.minimalSystemEnvironment
        let inputPipe = Pipe()
        tee.standardInput = inputPipe
        tee.standardOutput = FileHandle.nullDevice
        tee.standardError = FileHandle.nullDevice
        try tee.run()
        inputPipe.fileHandleForWriting.write(zprofileContent.data(using: .utf8)!)
        inputPipe.fileHandleForWriting.closeFile()
        tee.waitUntilExit()

        // chown the entire home to the service user
        _ = try ProcessExecutor.runSudo(
            arguments: ["-n", "/usr/sbin/chown", "-R", "\(username):staff", homePath],
            silent: true
        )
    }

    // MARK: - Process Management

    func launchAsUser(
        username: String,
        executable: String,
        currentDirectory: String,
        standardOutput: Any? = nil,
        standardError: Any? = nil,
        enableGUI: Bool = false,
        openFileLimit: Int
    ) throws -> Process {
        guard Self.isValidUsername(username) else {
            throw IsolationError.processLaunchFailed("Invalid service username '\(username)'")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.environment = ProcessExecutor.scrubbedEnvironment()

        // Use -n (non-interactive) and zsh -l to source .zprofile for PATH/TMPDIR
        let command = ResourceLimits.shellCommand(
            Self.launchCommand(directory: currentDirectory, executable: executable, enableGUI: enableGUI),
            openFileLimit: openFileLimit
        )

        process.arguments = Self.sudoShellArguments(username: username, shell: "/bin/zsh", command: command)

        if let stdout = standardOutput {
            process.standardOutput = stdout
        }
        if let stderr = standardError {
            process.standardError = stderr
        }

        try process.run()
        return process
    }

    /// Shell command that starts the runner in its directory, stripping GUI
    /// access from its environment when `enableGUI` is false.
    static func launchCommand(directory: String, executable: String, enableGUI: Bool) -> String {
        let escapedDir = directory.replacingOccurrences(of: "'", with: "'\\''")
        let escapedExec = executable.replacingOccurrences(of: "'", with: "'\\''")
        // `env` must wrap the executable itself, not `cd`, or the variables never reach the runner.
        let headlessEnv = enableGUI
            ? ""
            : "env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE -u XDG_RUNTIME_DIR CI=true HEADLESS=true "
        return "cd '\(escapedDir)' && \(headlessEnv)'\(escapedExec)'"
    }

    /// sudo arguments for running `command` in a login shell as the service user.
    ///
    /// `-H` makes sudo set HOME to the service user's home. macOS's default
    /// sudoers keeps the caller's HOME, which would otherwise make jobs write
    /// to (and the login shell source profiles from) the host user's home.
    static func sudoShellArguments(username: String, shell: String, command: String) -> [String] {
        ["-n", "-H", "-u", username, shell, "-l", "-c", command]
    }

    func killProcessTree(pid: pid_t, username: String) {
        ProcessUtils.killProcessTree(pid, serviceUser: username)
    }

    // MARK: - Sudoers

    func installSudoersEntry(mainUsername: String, serviceUsername: String) throws {
        guard Self.isValidUsername(mainUsername), Self.isValidUsername(serviceUsername) else {
            throw IsolationError.sudoersInstallFailed("Invalid username for sudoers entry")
        }

        // Allow the main user to run sudo -u _macrunner for zsh/bash and kill without password
        // Restrict shell to specific arguments patterns needed for runner management
        let entry = """
        # Mac Runner: allow \(mainUsername) to manage runner processes as \(serviceUsername)
        \(mainUsername) ALL=(\(serviceUsername)) NOPASSWD: /bin/bash -l -c *
        \(mainUsername) ALL=(\(serviceUsername)) NOPASSWD: /bin/zsh -l -c *
        \(mainUsername) ALL=(root) NOPASSWD: /bin/kill
        \(mainUsername) ALL=(root) NOPASSWD: /bin/mkdir -p /Users/\(serviceUsername)/*
        \(mainUsername) ALL=(root) NOPASSWD: /usr/sbin/chown -R \(serviceUsername)\\:staff /Users/\(serviceUsername)/*
        """

        // Create an isolated 0o700 temporary directory and write the sudoers file atomically
        // with O_CREAT|O_EXCL|O_NOFOLLOW at mode 0o440 to prevent TOCTOU/symlink privilege escalation.
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-sudoers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let tempPath = stagingDir.appendingPathComponent("mac-runner").path
        let fd = Darwin.open(tempPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o440)
        guard fd >= 0 else {
            throw IsolationError.sudoersInstallFailed("Failed to create staged sudoers file (errno \(errno))")
        }
        let entryData = Data(entry.utf8)
        let writeOK: Bool = entryData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                written += n
            }
            return true
        }
        _ = Darwin.fsync(fd)
        Darwin.close(fd)
        guard writeOK else {
            throw IsolationError.sudoersInstallFailed("Failed writing staged sudoers file")
        }

        // Validate with visudo
        let visudo = Process()
        visudo.executableURL = URL(fileURLWithPath: "/usr/sbin/visudo")
        visudo.arguments = ["-cf", tempPath]
        visudo.environment = ProcessExecutor.minimalSystemEnvironment
        let visudoPipe = Pipe()
        visudo.standardOutput = visudoPipe
        visudo.standardError = visudoPipe
        try visudo.run()
        let visudoData = visudoPipe.fileHandleForReading.readDataToEndOfFile()
        visudo.waitUntilExit()

        guard visudo.terminationStatus == 0 else {
            let output = String(data: visudoData, encoding: .utf8) ?? ""
            throw IsolationError.sudoersInstallFailed("Validation failed: \(output)")
        }

        // Move to /etc/sudoers.d/ via sudo
        let mv = Process()
        mv.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        mv.arguments = ["-n", "/bin/mv", tempPath, sudoersPath]
        mv.environment = ProcessExecutor.minimalSystemEnvironment
        let mvPipe = Pipe()
        mv.standardOutput = mvPipe
        mv.standardError = mvPipe
        try mv.run()
        let mvData = mvPipe.fileHandleForReading.readDataToEndOfFile()
        mv.waitUntilExit()

        guard mv.terminationStatus == 0 else {
            let output = String(data: mvData, encoding: .utf8) ?? ""
            throw IsolationError.sudoersInstallFailed("Failed to install: \(output)")
        }
    }

    func removeSudoersEntry() throws {
        guard FileManager.default.fileExists(atPath: sudoersPath) else { return }

        let rm = Process()
        rm.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        rm.arguments = ["-n", "/bin/rm", sudoersPath]
        rm.environment = ProcessExecutor.minimalSystemEnvironment
        rm.standardOutput = FileHandle.nullDevice
        rm.standardError = FileHandle.nullDevice
        try rm.run()
        rm.waitUntilExit()
    }

    func hasSudoersEntry() -> Bool {
        FileManager.default.fileExists(atPath: sudoersPath)
    }

    func authenticateAdministratorAccess() throws {
        let process = Self.makeAdministratorAuthenticationProcess()

        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw IsolationError.authenticationFailed("sudo authentication was cancelled or failed")
        }
    }

    static func makeAdministratorAuthenticationProcess(
        standardInput: Any? = FileHandle.standardInput,
        standardOutput: Any? = FileHandle.standardOutput,
        standardError: Any? = FileHandle.standardError
    ) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-v"]
        process.standardInput = standardInput
        process.standardOutput = standardOutput
        process.standardError = standardError
        return process
    }

    private func runAuthenticatedSudoOrThrow(arguments: [String], errorMessage: String) throws {
        let result = try ProcessExecutor.runSudo(arguments: ["-n"] + arguments)
        guard result.succeeded else {
            throw ProcessExecutorError.executionFailed("\(errorMessage): \(result.output)")
        }
    }

    // MARK: - Helpers

    private func findAvailableUID() throws -> Int {
        // Scan 400-499 range for an unused UID
        for uid in 400...499 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/dscl")
            process.arguments = [".", "-search", "/Users", "UniqueID", String(uid)]
            process.environment = ProcessExecutor.minimalSystemEnvironment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            try process.run()
            let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let output = String(data: outputData, encoding: .utf8) ?? ""
            if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return uid
            }
        }
        throw IsolationError.userCreationFailed("No available UID in 400-499 range")
    }
}
