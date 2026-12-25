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

    /// - Parameter keepsExistingProfile: Leaves a `.zprofile` alone, since it may have been customized.
    func setupHomeDirectory(for username: String, keepsExistingProfile: Bool = false) throws {
        guard Self.isValidUsername(username) else {
            throw IsolationError.homeSetupFailed("Invalid username '\(username)'")
        }
        let homePath = "/Users/\(username)"
        let tmpPath = "\(homePath)/.tmp"

        // Root only creates the home itself (its parent, /Users, is root-owned) and never recurses:
        // everything below it is writable by CI jobs, which can plant symlinks and hard links.
        try ProcessExecutor.runSudoOrThrow(
            arguments: ["-n", "/bin/mkdir", "-p", homePath],
            errorMessage: "Failed to create directory: \(homePath)"
        )
        try ProcessExecutor.runSudoOrThrow(
            arguments: ["-n", "/usr/sbin/chown", "-h", "\(username):staff", homePath],
            errorMessage: "Failed to set owner on: \(homePath)"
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

        // Populate the home as the service user, so nothing planted there is followed by root.
        let populate = Process()
        populate.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        populate.arguments = Self.sudoShellArguments(
            username: username,
            shell: "/bin/bash",
            command: Self.populateHomeCommand(homePath: homePath, keepsExistingProfile: keepsExistingProfile)
        )
        populate.environment = ProcessExecutor.minimalSystemEnvironment
        let inputPipe = Pipe()
        populate.standardInput = inputPipe
        populate.standardOutput = FileHandle.nullDevice
        populate.standardError = FileHandle.nullDevice
        try populate.run()
        try? inputPipe.fileHandleForWriting.write(contentsOf: Data(zprofileContent.utf8))
        try? inputPipe.fileHandleForWriting.close()
        populate.waitUntilExit()
        guard populate.terminationStatus == 0 else {
            throw IsolationError.homeSetupFailed(
                "'\(username)' could not write to \(homePath). Check that it owns the directory and its contents."
            )
        }
    }

    /// Shell command, run as the service user, that creates its runner and temp directories and
    /// replaces `.zprofile` with stdin. A directory it cannot write to, such as a root-owned one left
    /// by an interrupted setup of an earlier version, is moved aside instead of being re-owned by root.
    /// So is one it does not own, such as a `.tmp` that a job replaced with a link to `/tmp`.
    static func populateHomeCommand(homePath: String, keepsExistingProfile: Bool = false) -> String {
        let publish = "/bin/mv -f .zprofile.new .zprofile"
        return """
        set -e; umask 022; cd '\(homePath)'; \
        for dir in .mac-runner .mac-runner/runners .tmp; do \
        if [ -e "$dir" ] && { [ ! -w "$dir" ] || [ ! -O "$dir" ]; }; then /bin/mv "$dir" "$dir.unwritable.$(/bin/date +%s).$$"; fi; \
        done; \
        /bin/mkdir -p .mac-runner/runners .tmp; /bin/chmod 700 .tmp; \
        [ -w .mac-runner/runners ]; [ -w .tmp ]; \
        /bin/cat > .zprofile.new; \
        \(keepsExistingProfile ? "if [ -s .zprofile ]; then /bin/rm .zprofile.new; else \(publish); fi" : publish)
        """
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

    /// Sudoers rules letting `mainUsername` act as the unprivileged service user, and nothing else.
    ///
    /// Never add a root rule here. `*` in sudoers arguments also matches spaces and `/`, so a
    /// wildcard path argument lets the caller append any other path.
    static func sudoersEntry(mainUsername: String, serviceUsername: String) throws -> String {
        guard isValidUsername(mainUsername), isValidUsername(serviceUsername) else {
            throw IsolationError.sudoersInstallFailed("Invalid username for sudoers entry")
        }
        return """
        # Mac Runner: allow \(mainUsername) to manage runner processes as \(serviceUsername)
        \(mainUsername) ALL=(\(serviceUsername)) NOPASSWD: /bin/bash -l -c *
        \(mainUsername) ALL=(\(serviceUsername)) NOPASSWD: /bin/zsh -l -c *

        """
    }

    func installSudoersEntry(mainUsername: String, serviceUsername: String) throws {
        let entry = try Self.sudoersEntry(mainUsername: mainUsername, serviceUsername: serviceUsername)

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

    /// Whether `sudo -l` output still lists the passwordless root rules older versions installed.
    /// Those stay in place until `mac-runner setup` rewrites the file.
    static func listsLegacyRootRules(_ sudoListOutput: String) -> Bool {
        sudoListOutput.split(separator: "\n").contains { line in
            line.contains("(root)") && line.contains("NOPASSWD:") &&
                ["/usr/sbin/chown -R", "/bin/mkdir -p /Users/", "/bin/kill"].contains { line.contains($0) }
        }
    }

    static let legacySudoersWarning =
        "The installed sudoers entry is outdated. Run 'sudo mac-runner setup' to replace it."

    /// Under `sudo mac-runner`, a plain `sudo -l` would list root's rules, not the invoking user's.
    static func sudoListArguments(invokingUser: String?) -> [String] {
        ["-n", "-l"] + (invokingUser.map { ["-U", $0] } ?? [])
    }

    func hasLegacyRootSudoersRules() -> Bool {
        guard hasSudoersEntry(),
              let result = try? ProcessExecutor.run(
                  "/usr/bin/sudo",
                  arguments: Self.sudoListArguments(
                      invokingUser: ConfigService.invokingUser(
                          effectiveUserID: geteuid(),
                          environment: ProcessInfo.processInfo.environment
                      )
                  ),
                  timeout: 5
              ),
              result.succeeded else {
            // Not a false negative: sudo lists rules without a password when any rule is NOPASSWD,
            // as all legacy ones are (`listpw` in sudoers(5)).
            return false
        }
        return Self.listsLegacyRootRules(result.output)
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
